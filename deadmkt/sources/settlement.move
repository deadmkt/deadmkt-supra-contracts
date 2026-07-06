/// DeadMKT Settlement -- Signature verification + atomic swap execution
///
/// 9-step verification chain: staleness -> basic -> price crossing -> NFT
/// existence -> Ed25519 signatures -> cumulative fills -> idempotency ->
/// market lookup -> amount calculation -> atomic swap.
///
/// The critical interop point: Order struct BCS field order must match
/// the Rust node's signing code EXACTLY. This is the #1 integration risk.
///
/// FRIENDS: (none inbound)
/// CALLS:   escrow::transfer_between (friend)
///          nft::get_trustee_pubkey, nft::get_trustee_address
///          escrow::is_active
///          pool_config::get_current_batch_id, get_settlement_max_age
///
/// IMPORT PATHS: Adjust per VERIFIED_IMPORTS.md after Build 1A.
module deadmkt::settlement {

    // ================================================================
    // Imports
    // ================================================================

    use std::signer;
    use std::vector;
    use std::error;
    use std::bcs;

    use supra_framework::timestamp;
    use supra_framework::event;

    use aptos_std::table::{Self, Table};
    use aptos_std::ed25519;
    use std::hash;

    use deadmkt::nft;
    use deadmkt::escrow;
    use deadmkt::pool_config;

    // ================================================================
    // Error codes
    // ================================================================

    const E_BATCH_TOO_OLD: u64 = 0;
    const E_NOT_ADMIN: u64 = 1;
    const E_CONTRACT_PAUSED: u64 = 2;
    const E_INVALID_SIDE: u64 = 3;
    const E_INVALID_PRICE: u64 = 5;
    const E_INVALID_QUANTITY: u64 = 6;
    const E_BATCH_MISMATCH: u64 = 7;
    const E_SELF_TRADE: u64 = 8;
    const E_BUYER_PRICE_TOO_LOW: u64 = 9;
    const E_INVALID_BUYER_SIG: u64 = 11;
    const E_INVALID_SELLER_SIG: u64 = 12;
    const E_BUYER_INACTIVE: u64 = 13;
    const E_SELLER_INACTIVE: u64 = 14;
    const E_ALREADY_SETTLED: u64 = 15;
    const E_MARKET_NOT_FOUND: u64 = 16;
    const E_MARKET_NOT_ACTIVE: u64 = 17;
    const E_QUANTITY_TOO_SMALL: u64 = 18;
    const E_QUOTE_AMOUNT_ZERO: u64 = 20;
    const E_BUYER_OVERFILL: u64 = 21;
    const E_SELLER_OVERFILL: u64 = 22;
    const E_NFT_BURNED: u64 = 23;
    const E_QUOTE_AMOUNT_OVERFLOW: u64 = 24;
    const E_MARKET_EXISTS: u64 = 25;
    const E_INVALID_MIN_QUANTITY: u64 = 26;
    const E_MARKET_ALREADY_ACTIVE: u64 = 27;
    // R50: Commit violation enforcement
    const E_NFT_BLOCKED: u64 = 28;
    const E_LENGTH_MISMATCH: u64 = 29;
    const E_INSUFFICIENT_EVIDENCE: u64 = 30;
    const E_INVALID_HASH_LENGTH: u64 = 31;
    const E_INVALID_SIG_LENGTH: u64 = 32;
    const E_ALREADY_BLOCKED: u64 = 33;
    const E_DUPLICATE_HASH: u64 = 34;
    const E_INVALID_COMMIT_SIG: u64 = 35;
    const E_NOT_BLOCKED: u64 = 36;
    const E_REPORT_TOO_OLD: u64 = 37;  // H2: reported batch outside REPORT_WINDOW_BATCHES
    const E_ADMIN_BURNED: u64 = 38;    // H1: admin is the keyburn sentinel

    /// H1: keyburn sentinel (mirrors ops_treasury). The settlement admin has
    /// NO transfer machinery by design (verified 2026-07-06) -- burn_admin is
    /// the only way the field ever changes, so no resurrection path exists.
    const BURNED_ADMIN_SENTINEL: address = @0x0;

    /// Side constants
    const SIDE_SELL: u8 = 0;
    const SIDE_BUY: u8 = 1;

    /// Price precision: 8 decimal places (100_000_000)
    const PRICE_DECIMALS: u128 = 100000000;
    const U64_MAX: u128 = 18446744073709551615;  // overflow guard: largest u64 value

    // ================================================================
    // Resources -- module level (stored at @deadmkt)
    // ================================================================

    /// Settlement admin and global state.
    struct SettlementRegistry has key {
        admin: address,
        trade_count: u64,
        is_paused: bool,
        pause_after_batch: u64,
        enforcement_delay_batches: u64,     // R57: batches between block and enforcement (default 12)
    }

    /// Market pair configuration.
    struct MarketStore has key {
        markets: Table<vector<u8>, MarketPair>,
        symbol_list: vector<vector<u8>>,
    }

    /// Idempotency tracking -- prevents duplicate settlement of same match.
    struct SettledMatches has key {
        matches: Table<vector<u8>, bool>,
    }

    /// Cumulative fill tracking -- prevents overfill of a single order.
    struct OrderFills has key {
        fills: Table<vector<u8>, OrderFillState>,
    }

    /// Trade history.
    struct TradeStore has key {
        trades: Table<vector<u8>, TradeRecord>,
    }

    /// Market pair definition.
    struct MarketPair has store, copy, drop {
        symbol: vector<u8>,
        base_metadata: address,
        quote_metadata: address,
        min_quantity: u64,
        is_active: bool,
    }

    /// Tracks how much of an order has been filled.
    struct OrderFillState has store {
        original_quantity: u64,
        total_filled: u64,
    }

    /// Permanent record of a settled trade.
    struct TradeRecord has store, copy, drop {
        batch_id: u64,
        pool_id: u64,
        buyer_nft_id: u64,
        seller_nft_id: u64,
        symbol: vector<u8>,
        buyer_price: u64,                       // R63: buyer's signed limit price
        seller_price: u64,                      // R63: seller's signed limit price
        clearing_price: u64,
        base_amount: u64,
        quote_amount: u64,
        buyer_order_hash: vector<u8>,           // R63: links partial fills of same buyer order
        seller_order_hash: vector<u8>,          // R63: links partial fills of same seller order
        gas_payer: address,
        timestamp: u64,
    }

    // ================================================================
    // Order struct -- BCS reconstruction
    // CRITICAL: Field order MUST match the Rust node's signing code.
    // ================================================================

    /// Reconstructed on-chain from settle_match parameters.
    /// The Rust node signs bcs::to_bytes(&Order { ... }) with Ed25519.
    /// If field ordering differs -> every signature fails.
    struct Order has drop {
        nft_id: u64,
        symbol: vector<u8>,
        side: u8,
        price: u64,
        quantity: u64,
        batch_id: u64,
        nonce: vector<u8>,
    }

    // ================================================================
    // Events
    // ================================================================

    #[event]
    struct BatchTradeSettled has drop, store {
        batch_id: u64,
        pool_id: u64,
        trade_id: vector<u8>,
        buyer_nft_id: u64,
        seller_nft_id: u64,
        symbol: vector<u8>,
        buyer_price: u64,                       // R63: buyer's signed limit price
        seller_price: u64,                      // R63: seller's signed limit price
        clearing_price: u64,
        base_amount: u64,
        quote_amount: u64,
        buyer_order_hash: vector<u8>,           // R63: links partial fills of same buyer order
        seller_order_hash: vector<u8>,          // R63: links partial fills of same seller order
        gas_payer: address,
        timestamp: u64,
    }

    #[event]
    struct MarketPairAdded has drop, store {
        symbol: vector<u8>,
        base_metadata: address,
        quote_metadata: address,
        min_quantity: u64,
        timestamp: u64,
    }

    #[event]
    struct MarketDeactivated has drop, store {
        symbol: vector<u8>,
        timestamp: u64,
    }

    #[event]
    struct MarketReactivated has drop, store {
        symbol: vector<u8>,
        timestamp: u64,
    }

    // R50: Commit violation enforcement events
    #[event]
    struct NFTBlocked has drop, store {
        accused_nft_id: u64,
        reporter: address,
        batch_id: u64,
        pool_id: u64,
        commit_count: u64,
        enforcement_at_batch: u64,
        timestamp: u64,
    }

    #[event]
    struct NFTUnblocked has drop, store {
        nft_id: u64,
        unblocked_by: address,
        timestamp: u64,
    }

    #[event]
    /// H1 keyburn: the settlement admin was replaced with the sentinel.
    struct AdminKeyBurned has drop, store {
        previous_admin: address,
        timestamp: u64,
    }

    // ================================================================
    // init_module
    // ================================================================

    fun init_module(deployer: &signer) {
        let deployer_addr = signer::address_of(deployer);

        move_to(deployer, SettlementRegistry {
            admin: deployer_addr,
            trade_count: 0,
            is_paused: false,
            pause_after_batch: 0,
            enforcement_delay_batches: 12,  // R57: 12 batches grace (>= settlement_max_age of 10)
        });

        move_to(deployer, MarketStore {
            markets: table::new(),
            symbol_list: vector::empty(),
        });

        move_to(deployer, SettledMatches {
            matches: table::new(),
        });

        move_to(deployer, OrderFills {
            fills: table::new(),
        });

        move_to(deployer, TradeStore {
            trades: table::new(),
        });
    }

    // ================================================================
    // Core: settle_match
    // ================================================================

    /// Verify a matched trade and execute the atomic swap.
    ///
    /// 9-step verification chain -- all steps must pass or the tx aborts.
    /// Called by any node with gas. submitter pays gas but does not need
    /// to be a trustee or beneficiary.
    public entry fun settle_match(
        submitter: &signer,
        batch_id: u64,
        pool_id: u64,
        // Buyer order fields
        buyer_nft_id: u64,
        buyer_side: u8,
        buyer_price: u64,
        buyer_quantity: u64,
        buyer_batch_id: u64,
        buyer_nonce: vector<u8>,
        buyer_signature: vector<u8>,
        // Seller order fields
        seller_nft_id: u64,
        seller_side: u8,
        seller_price: u64,
        seller_quantity: u64,
        seller_batch_id: u64,
        seller_nonce: vector<u8>,
        seller_signature: vector<u8>,
        // Match fields
        symbol: vector<u8>,
        fill_quantity: u64,
    ) acquires SettlementRegistry, MarketStore, SettledMatches, OrderFills, TradeStore {
        let submitter_addr = signer::address_of(submitter);
        let now = timestamp::now_seconds();

        // ===========================================================
        // STEP 0: BATCH STALENESS (R54: underflow guard)
        // ===========================================================

        let max_age = pool_config::get_settlement_max_age();
        let current_batch = pool_config::get_current_batch_id();
        assert!(current_batch >= batch_id, error::invalid_state(E_BATCH_TOO_OLD));
        assert!(
            current_batch - batch_id <= max_age,
            error::invalid_state(E_BATCH_TOO_OLD)
        );

        // ===========================================================
        // STEP 1: BASIC VALIDATION
        // ===========================================================

        let registry = borrow_global_mut<SettlementRegistry>(@deadmkt);

        if (registry.is_paused) {
            assert!(
                batch_id <= registry.pause_after_batch,
                error::permission_denied(E_CONTRACT_PAUSED)
            );
        };

        assert!(buyer_side == SIDE_BUY, error::invalid_argument(E_INVALID_SIDE));
        assert!(seller_side == SIDE_SELL, error::invalid_argument(E_INVALID_SIDE));
        assert!(fill_quantity > 0, error::invalid_argument(E_INVALID_QUANTITY));
        assert!(buyer_batch_id == batch_id, error::invalid_argument(E_BATCH_MISMATCH));
        assert!(seller_batch_id == batch_id, error::invalid_argument(E_BATCH_MISMATCH));
        assert!(buyer_nft_id != seller_nft_id, error::invalid_argument(E_SELF_TRADE));

        // ===========================================================
        // STEP 2: PRICE CROSSING
        // ===========================================================

        assert!(buyer_price > 0, error::invalid_argument(E_INVALID_PRICE));
        assert!(seller_price > 0, error::invalid_argument(E_INVALID_PRICE));
        assert!(buyer_price >= seller_price, error::invalid_argument(E_BUYER_PRICE_TOO_LOW));

        // ===========================================================
        // STEP 3: NFT EXISTENCE + ACTIVITY
        // Check BEFORE signature verification so burned NFTs don't cause
        // unclean aborts when reading destroyed TrusteeNFT resources.
        // ===========================================================

        // These abort with E_NFT_NOT_FOUND if not in registry
        assert!(!nft::is_burned(buyer_nft_id), error::invalid_state(E_NFT_BURNED));
        assert!(!nft::is_burned(seller_nft_id), error::invalid_state(E_NFT_BURNED));

        // R50/R52/R57: Blocked NFT enforcement check
        // During grace period (current_batch < enforcement_at_batch): allow settlement
        // After grace: reject. Protects honest counterparties' in-flight trades.
        if (pool_config::is_blocked(buyer_nft_id)) {
            assert!(
                !pool_config::is_enforcement_active(buyer_nft_id),
                error::permission_denied(E_NFT_BLOCKED)
            );
        };
        if (pool_config::is_blocked(seller_nft_id)) {
            assert!(
                !pool_config::is_enforcement_active(seller_nft_id),
                error::permission_denied(E_NFT_BLOCKED)
            );
        };

        assert!(escrow::is_active(buyer_nft_id), error::invalid_state(E_BUYER_INACTIVE));
        assert!(escrow::is_active(seller_nft_id), error::invalid_state(E_SELLER_INACTIVE));

        // ===========================================================
        // STEP 4: SIGNATURE VERIFICATION
        // Reconstruct Order structs, BCS-encode, verify Ed25519.
        // ===========================================================

        // Buyer signature
        let buyer_order = Order {
            nft_id: buyer_nft_id,
            symbol: copy symbol,
            side: buyer_side,
            price: buyer_price,
            quantity: buyer_quantity,
            batch_id: buyer_batch_id,
            nonce: buyer_nonce,
        };
        let buyer_bytes = bcs::to_bytes(&buyer_order);

        let buyer_pubkey_bytes = nft::get_trustee_pubkey(buyer_nft_id);
        let buyer_pubkey = ed25519::new_unvalidated_public_key_from_bytes(buyer_pubkey_bytes);
        let buyer_sig = ed25519::new_signature_from_bytes(buyer_signature);
        assert!(
            ed25519::signature_verify_strict(&buyer_sig, &buyer_pubkey, buyer_bytes),
            error::invalid_argument(E_INVALID_BUYER_SIG)
        );

        // Seller signature
        let seller_order = Order {
            nft_id: seller_nft_id,
            symbol: copy symbol,
            side: seller_side,
            price: seller_price,
            quantity: seller_quantity,
            batch_id: seller_batch_id,
            nonce: seller_nonce,
        };
        let seller_bytes = bcs::to_bytes(&seller_order);

        let seller_pubkey_bytes = nft::get_trustee_pubkey(seller_nft_id);
        let seller_pubkey = ed25519::new_unvalidated_public_key_from_bytes(seller_pubkey_bytes);
        let seller_sig = ed25519::new_signature_from_bytes(seller_signature);
        assert!(
            ed25519::signature_verify_strict(&seller_sig, &seller_pubkey, seller_bytes),
            error::invalid_argument(E_INVALID_SELLER_SIG)
        );

        // ===========================================================
        // STEP 5: CUMULATIVE FILL TRACKING
        // Hash the order bytes, look up or create fill state, check overfill.
        // ===========================================================

        let buyer_order_hash = hash::sha2_256(copy buyer_bytes);
        let seller_order_hash = hash::sha2_256(copy seller_bytes);

        let fills = borrow_global_mut<OrderFills>(@deadmkt);

        // Buyer fills
        if (!table::contains(&fills.fills, buyer_order_hash)) {
            table::add(&mut fills.fills, copy buyer_order_hash, OrderFillState {
                original_quantity: buyer_quantity,
                total_filled: 0,
            });
        };
        let buyer_fill = table::borrow_mut(&mut fills.fills, buyer_order_hash);
        assert!(
            buyer_fill.total_filled + fill_quantity <= buyer_fill.original_quantity,
            error::invalid_state(E_BUYER_OVERFILL)
        );

        // Seller fills
        if (!table::contains(&fills.fills, seller_order_hash)) {
            table::add(&mut fills.fills, copy seller_order_hash, OrderFillState {
                original_quantity: seller_quantity,
                total_filled: 0,
            });
        };
        let seller_fill = table::borrow_mut(&mut fills.fills, seller_order_hash);
        assert!(
            seller_fill.total_filled + fill_quantity <= seller_fill.original_quantity,
            error::invalid_state(E_SELLER_OVERFILL)
        );

        // ===========================================================
        // STEP 6: IDEMPOTENCY
        // Compute match_hash = SHA256(batch_id || buyer_hash || seller_hash || fill_qty)
        // ===========================================================

        let match_input = bcs::to_bytes(&batch_id);
        vector::append(&mut match_input, copy buyer_order_hash);
        vector::append(&mut match_input, copy seller_order_hash);
        let fill_bytes = bcs::to_bytes(&fill_quantity);
        vector::append(&mut match_input, fill_bytes);
        let match_hash = hash::sha2_256(match_input);

        let settled = borrow_global_mut<SettledMatches>(@deadmkt);
        assert!(
            !table::contains(&settled.matches, match_hash),
            error::already_exists(E_ALREADY_SETTLED)
        );

        // ===========================================================
        // STEP 7: MARKET LOOKUP
        // ===========================================================

        let market_store = borrow_global<MarketStore>(@deadmkt);
        assert!(
            table::contains(&market_store.markets, symbol),
            error::not_found(E_MARKET_NOT_FOUND)
        );
        let market = table::borrow(&market_store.markets, symbol);
        assert!(market.is_active, error::invalid_state(E_MARKET_NOT_ACTIVE));
        // Enforce the higher of global min_trade_quantity and per-pair min_quantity.
        let global_min = pool_config::get_min_trade_quantity();
        let effective_min = if (global_min > market.min_quantity) { global_min } else { market.min_quantity };
        // SET-2 calibration note: effective_min floors the BASE quantity only.
        // The derived quote (fill_quantity * midpoint / 1e8, below) is NOT floored,
        // so a matcher-valid fill at a sub-1.0 midpoint price can round quote to 0
        // and abort E_QUOTE_AMOUNT_ZERO (clean abort, no partial swap, but wastes
        // the gas payer's tx). Calibrate per-pair min_quantity against the lowest
        // expected price so the smallest allowed fill still yields quote >= 1.
        assert!(fill_quantity >= effective_min, error::invalid_argument(E_QUANTITY_TOO_SMALL));

        let base_metadata = market.base_metadata;
        let quote_metadata = market.quote_metadata;

        // ===========================================================
        // EXECUTION: Amount calculation + atomic swap
        // ===========================================================

        // Settlement price = midpoint (computed in u128 to avoid overflow)
        let settlement_price_128 = ((buyer_price as u128) + (seller_price as u128)) / 2;
        let clearing_price = (settlement_price_128 as u64);

        // Base amount = fill_quantity
        let base_amount = fill_quantity;

        // Quote amount = fill_quantity * settlement_price / 10^8
        let quote_amount_128 = ((fill_quantity as u128) * settlement_price_128) / PRICE_DECIMALS;
        assert!(quote_amount_128 > 0, error::invalid_state(E_QUOTE_AMOUNT_ZERO));
        assert!(
            quote_amount_128 <= U64_MAX,
            error::invalid_state(E_QUOTE_AMOUNT_OVERFLOW)
        );
        let quote_amount = (quote_amount_128 as u64);

        // Atomic swap via escrow (friend calls -- ledger only, no FA movement)
        // Base tokens: seller -> buyer
        escrow::transfer_between(seller_nft_id, buyer_nft_id, base_metadata, base_amount);
        // Quote tokens: buyer -> seller
        escrow::transfer_between(buyer_nft_id, seller_nft_id, quote_metadata, quote_amount);

        // ===========================================================
        // RECORD KEEPING
        // ===========================================================

        // Mark match as settled
        table::add(&mut settled.matches, copy match_hash, true);

        // Update fill tracking
        let buyer_fill_final = table::borrow_mut(&mut fills.fills, buyer_order_hash);
        buyer_fill_final.total_filled = buyer_fill_final.total_filled + fill_quantity;

        let seller_fill_final = table::borrow_mut(&mut fills.fills, seller_order_hash);
        seller_fill_final.total_filled = seller_fill_final.total_filled + fill_quantity;

        // Increment trade count
        registry.trade_count = registry.trade_count + 1;

        // Store trade record
        let trade_store = borrow_global_mut<TradeStore>(@deadmkt);
        table::add(&mut trade_store.trades, copy match_hash, TradeRecord {
            batch_id,
            pool_id,
            buyer_nft_id,
            seller_nft_id,
            symbol: copy symbol,
            buyer_price,
            seller_price,
            clearing_price,
            base_amount,
            quote_amount,
            buyer_order_hash: copy buyer_order_hash,
            seller_order_hash: copy seller_order_hash,
            gas_payer: submitter_addr,
            timestamp: now,
        });

        // Emit event
        event::emit(BatchTradeSettled {
            batch_id,
            pool_id,
            trade_id: match_hash,
            buyer_nft_id,
            seller_nft_id,
            symbol,
            buyer_price,
            seller_price,
            clearing_price,
            base_amount,
            quote_amount,
            buyer_order_hash,
            seller_order_hash,
            gas_payer: submitter_addr,
            timestamp: now,
        });

        // Implicit heartbeat: settlement proves both nodes are alive and trading.
        // Refreshes heartbeat timestamp for both NFTs, preventing reaping of
        // active traders. Explicit heartbeat only needed during idle periods.
        pool_config::record_heartbeat(buyer_nft_id);
        pool_config::record_heartbeat(seller_nft_id);

        // H2: stamp the quiet clock for BOTH parties. Settlement is the ONLY
        // writer of this stamp -- a member starts their exit clock by ceasing
        // to sign (commitments past settlement_max_age can no longer be
        // settled against them), then waits REPORT_WINDOW_BATCHES quiet
        // batches before burn_trustee_nft passes.
        pool_config::record_settlement_stamp(buyer_nft_id);
        pool_config::record_settlement_stamp(seller_nft_id);
    }

    // ================================================================
    // Entry: Market pair management
    // ================================================================

    /// Add a new trading pair. Admin only.
    public entry fun add_market_pair(
        admin: &signer,
        symbol: vector<u8>,
        base_metadata: address,
        quote_metadata: address,
        min_quantity: u64,
    ) acquires SettlementRegistry, MarketStore {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global<SettlementRegistry>(@deadmkt);
        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(min_quantity >= 1, error::invalid_argument(E_INVALID_MIN_QUANTITY));

        let store = borrow_global_mut<MarketStore>(@deadmkt);
        assert!(
            !table::contains(&store.markets, symbol),
            error::already_exists(E_MARKET_EXISTS)
        );

        table::add(&mut store.markets, copy symbol, MarketPair {
            symbol: copy symbol,
            base_metadata,
            quote_metadata,
            min_quantity,
            is_active: true,
        });
        vector::push_back(&mut store.symbol_list, copy symbol);

        event::emit(MarketPairAdded {
            symbol,
            base_metadata,
            quote_metadata,
            min_quantity,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Update the minimum fill quantity for a market pair.
    /// Admin-only. Takes effect on the next settle_match call.
    public entry fun update_min_quantity(
        admin: &signer,
        symbol: vector<u8>,
        new_min_quantity: u64,
    ) acquires SettlementRegistry, MarketStore {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global<SettlementRegistry>(@deadmkt);
        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(new_min_quantity >= 1, error::invalid_argument(E_INVALID_MIN_QUANTITY));

        let store = borrow_global_mut<MarketStore>(@deadmkt);
        assert!(
            table::contains(&store.markets, symbol),
            error::not_found(E_MARKET_NOT_FOUND)
        );

        let market = table::borrow_mut(&mut store.markets, symbol);
        market.min_quantity = new_min_quantity;
    }

    /// Update the base and quote metadata addresses for a market pair.
    /// Admin-only. Use to fix misconfigured pairs without redeploying.
    public entry fun update_market_metadata(
        admin: &signer,
        symbol: vector<u8>,
        new_base_metadata: address,
        new_quote_metadata: address,
    ) acquires SettlementRegistry, MarketStore {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global<SettlementRegistry>(@deadmkt);
        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));

        let store = borrow_global_mut<MarketStore>(@deadmkt);
        assert!(
            table::contains(&store.markets, symbol),
            error::not_found(E_MARKET_NOT_FOUND)
        );

        let market = table::borrow_mut(&mut store.markets, symbol);
        market.base_metadata = new_base_metadata;
        market.quote_metadata = new_quote_metadata;
    }

    /// Deactivate a market pair. Takes effect immediately.
    public entry fun deactivate_market(
        admin: &signer,
        symbol: vector<u8>,
    ) acquires SettlementRegistry, MarketStore {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global<SettlementRegistry>(@deadmkt);
        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));

        let store = borrow_global_mut<MarketStore>(@deadmkt);
        assert!(
            table::contains(&store.markets, symbol),
            error::not_found(E_MARKET_NOT_FOUND)
        );
        let market = table::borrow_mut(&mut store.markets, symbol);
        assert!(market.is_active, error::invalid_state(E_MARKET_NOT_ACTIVE));
        market.is_active = false;

        event::emit(MarketDeactivated {
            symbol,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Reactivate a deactivated market pair.
    public entry fun reactivate_market(
        admin: &signer,
        symbol: vector<u8>,
    ) acquires SettlementRegistry, MarketStore {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global<SettlementRegistry>(@deadmkt);
        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));

        let store = borrow_global_mut<MarketStore>(@deadmkt);
        assert!(
            table::contains(&store.markets, symbol),
            error::not_found(E_MARKET_NOT_FOUND)
        );
        let market = table::borrow_mut(&mut store.markets, symbol);
        assert!(!market.is_active, error::invalid_state(E_MARKET_ALREADY_ACTIVE));
        market.is_active = true;

        event::emit(MarketReactivated {
            symbol,
            timestamp: timestamp::now_seconds(),
        });
    }

    // ================================================================
    // Entry: Pause / Unpause
    //
    // F8-FIX (2026-07-06): the old comment here claimed pool_config's
    // pause_all pauses settlement atomically. IT DOES NOT -- this pause
    // state and pool_config::PauseState are two INDEPENDENT flags with no
    // coupling in either direction; each must be set/cleared by its own
    // admin call. KEYBURN HAZARD if misread: burning the admin keys (H1)
    // while this flag is true would freeze trading FOREVER (unpause is
    // admin-gated and the admin is a sentinel). The AOE6 checklist
    // therefore verifies BOTH pause states are false before any burn.
    // ================================================================

    /// Pause settlement. Settlements for batches > pause_after_batch are rejected.
    public entry fun pause(
        admin: &signer,
    ) acquires SettlementRegistry {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global_mut<SettlementRegistry>(@deadmkt);
        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));

        registry.is_paused = true;
        registry.pause_after_batch = pool_config::get_current_batch_id();
    }

    /// Unpause settlement.
    public entry fun unpause(
        admin: &signer,
    ) acquires SettlementRegistry {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global_mut<SettlementRegistry>(@deadmkt);
        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));

        registry.is_paused = false;
    }

    // ================================================================
    // Entry: R50 commit violation enforcement
    // ================================================================

    /// Report a commit violation -- accused NFT sent more commits than allowed.
    /// Anyone can report. Evidence: commit hashes + signatures proving the accused
    /// signed more than commits_per_batch commits in a single batch/pool.
    ///
    /// 7-step verification chain. All steps must pass or tx aborts.
    public entry fun report_commit_violation(
        reporter: &signer,
        accused_nft_id: u64,
        batch_id: u64,
        pool_id: u64,
        commit_hashes: vector<vector<u8>>,
        commit_signatures: vector<vector<u8>>,
    ) acquires SettlementRegistry {
        let reporter_addr = signer::address_of(reporter);
        let now = timestamp::now_seconds();

        // STEP 1: LENGTH MATCH
        let hash_count = vector::length(&commit_hashes);
        let sig_count = vector::length(&commit_signatures);
        assert!(hash_count == sig_count, error::invalid_argument(E_LENGTH_MISMATCH));

        // STEP 2: THRESHOLD -- must exceed commits_per_batch
        let commits_per_batch = pool_config::get_commits_per_batch();
        assert!(hash_count > commits_per_batch, error::invalid_argument(E_INSUFFICIENT_EVIDENCE));

        // STEP 3: REPORT WINDOW (H2) -- the reported batch must be within
        // REPORT_WINDOW_BATCHES of the current batch. This bound and the
        // exits.move burn quiet gate read the ONE pool_config constant, which
        // is what makes the report/burn PARTITION hold (H7 lemma c): a report
        // is acceptable exactly while the accused could not yet have passed
        // the quiet gate. INCLUSIVE-ABORT pairing: at current == batch_id + K
        // the report is still ACCEPTED (and the burn still aborts); at K + 1
        // the report is rejected (and the burn proceeds).
        // (Pre-H2 this read settlement_max_age; that param remains the
        // settle_match staleness bound only -- see STEP 0 of settle_match.)
        let current_batch = pool_config::get_current_batch_id();
        let report_window = pool_config::get_report_window_batches();
        assert!(current_batch >= batch_id, error::invalid_state(E_REPORT_TOO_OLD));
        assert!(current_batch - batch_id <= report_window, error::invalid_state(E_REPORT_TOO_OLD));

        // STEP 4: FORMAT VALIDATION (R52)
        let i = 0;
        while (i < hash_count) {
            assert!(
                vector::length(vector::borrow(&commit_hashes, i)) == 32,
                error::invalid_argument(E_INVALID_HASH_LENGTH)
            );
            assert!(
                vector::length(vector::borrow(&commit_signatures, i)) == 64,
                error::invalid_argument(E_INVALID_SIG_LENGTH)
            );
            i = i + 1;
        };

        // STEP 5: NOT ALREADY BLOCKED (via pool_config BlockedRegistry)
        assert!(
            !pool_config::is_blocked(accused_nft_id),
            error::already_exists(E_ALREADY_BLOCKED)
        );

        // STEP 6: UNIQUENESS -- all hashes must be distinct
        let j = 0;
        while (j < hash_count) {
            let k = j + 1;
            while (k < hash_count) {
                assert!(
                    vector::borrow(&commit_hashes, j) != vector::borrow(&commit_hashes, k),
                    error::invalid_argument(E_DUPLICATE_HASH)
                );
                k = k + 1;
            };
            j = j + 1;
        };

        // STEP 7: SIGNATURE VERIFICATION
        let pubkey_bytes = nft::get_trustee_pubkey(accused_nft_id);
        let pubkey = ed25519::new_unvalidated_public_key_from_bytes(pubkey_bytes);

        let m = 0;
        while (m < hash_count) {
            let message = bcs::to_bytes(&batch_id);
            let pool_bytes = bcs::to_bytes(&pool_id);
            vector::append(&mut message, pool_bytes);
            vector::append(&mut message, *vector::borrow(&commit_hashes, m));

            let sig = ed25519::new_signature_from_bytes(*vector::borrow(&commit_signatures, m));
            assert!(
                ed25519::signature_verify_strict(&sig, &pubkey, message),
                error::invalid_argument(E_INVALID_COMMIT_SIG)
            );
            m = m + 1;
        };

        // EXECUTION: Block the NFT (via pool_config friend function)
        let registry = borrow_global<SettlementRegistry>(@deadmkt);
        let enforcement_at_batch = current_batch + registry.enforcement_delay_batches;

        pool_config::add_block_record(
            accused_nft_id,
            reporter_addr,
            batch_id,
            pool_id,
            current_batch,
            enforcement_at_batch,
            hash_count,
        );

        event::emit(NFTBlocked {
            accused_nft_id,
            reporter: reporter_addr,
            batch_id,
            pool_id,
            commit_count: hash_count,
            enforcement_at_batch,
            timestamp: now,
        });
    }

    /// Remove a block from an NFT. Admin only.
    /// Safety valve for false positives (should be impossible given
    /// cryptographic proof, but defense in depth).
    public entry fun unblock_nft(
        admin: &signer,
        nft_id: u64,
    ) acquires SettlementRegistry {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global<SettlementRegistry>(@deadmkt);
        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));

        assert!(
            pool_config::is_blocked(nft_id),
            error::not_found(E_NOT_BLOCKED)
        );

        pool_config::remove_block_record(nft_id);

        event::emit(NFTUnblocked {
            nft_id,
            unblocked_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// H1 keyburn: replace the settlement admin with the sentinel. One-way.
    /// After this every admin entry (markets, pause, unblock) aborts
    /// E_ADMIN_BURNED. No transfer machinery exists in this module, so no
    /// pending-transfer resurrection guard is needed.
    public entry fun burn_admin(admin: &signer) acquires SettlementRegistry {
        let admin_addr = signer::address_of(admin);
        let registry = borrow_global_mut<SettlementRegistry>(@deadmkt);

        assert!(registry.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == registry.admin, error::permission_denied(E_NOT_ADMIN));

        let previous = registry.admin;
        registry.admin = BURNED_ADMIN_SENTINEL;

        event::emit(AdminKeyBurned {
            previous_admin: previous,
            timestamp: timestamp::now_seconds(),
        });
    }

    #[view]
    /// H1b: true once the settlement admin is the keyburn sentinel.
    public fun is_admin_burned(): bool acquires SettlementRegistry {
        borrow_global<SettlementRegistry>(@deadmkt).admin == BURNED_ADMIN_SENTINEL
    }

    // ================================================================
    // View functions
    // ================================================================

    // Get a trade record by match_hash.
    #[view]
    public fun get_trade(trade_id: vector<u8>): TradeRecord acquires TradeStore {
        let store = borrow_global<TradeStore>(@deadmkt);
        *table::borrow(&store.trades, trade_id)
    }

    // Get total trade count.
    #[view]
    public fun get_total_trade_count(): u64 acquires SettlementRegistry {
        borrow_global<SettlementRegistry>(@deadmkt).trade_count
    }

    // Check if a match has been settled.
    #[view]
    public fun is_match_settled(match_hash: vector<u8>): bool acquires SettledMatches {
        let settled = borrow_global<SettledMatches>(@deadmkt);
        table::contains(&settled.matches, match_hash)
    }

    // Get a market pair config by symbol.
    #[view]
    public fun get_market_pair(symbol: vector<u8>): MarketPair acquires MarketStore {
        let store = borrow_global<MarketStore>(@deadmkt);
        *table::borrow(&store.markets, symbol)
    }

    // Get the min_quantity for a market pair.
    #[view]
    public fun get_min_quantity(symbol: vector<u8>): u64 acquires MarketStore {
        let store = borrow_global<MarketStore>(@deadmkt);
        table::borrow(&store.markets, symbol).min_quantity
    }

    // Get all registered market symbols.
    #[view]
    public fun get_all_market_symbols(): vector<vector<u8>> acquires MarketStore {
        borrow_global<MarketStore>(@deadmkt).symbol_list
    }

    // Get order fill state by order hash.
    #[view]
    public fun get_order_fills(order_hash: vector<u8>): (u64, u64) acquires OrderFills {
        let fills = borrow_global<OrderFills>(@deadmkt);
        if (!table::contains(&fills.fills, order_hash)) {
            return (0, 0)
        };
        let state = table::borrow(&fills.fills, order_hash);
        (state.original_quantity, state.total_filled)
    }

    // Check if settlement is paused.
    #[view]
    public fun is_paused(): bool acquires SettlementRegistry {
        borrow_global<SettlementRegistry>(@deadmkt).is_paused
    }

    // ================================================================
    // Test helpers
    // ================================================================

    #[test_only]
    public fun init_for_test(deployer: &signer) {
        init_module(deployer);
    }
}
