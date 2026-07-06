/// tokens.move -- Trippples Token System
///
/// EMM, KAY, TEE token minting from SUPRA, DVRF-controlled minting
/// periods, triple burning for SUPRA redemption, private vault locking.
///
/// Tokens are Supra Fungible Assets (FA), created via
/// primary_fungible_store::create_primary_store_enabled_fungible_asset.
/// SUPRA (SupraCoin) remains coin:: as it is a framework type.
///
/// Reference: tokens.spec.move, TRIPPPLES_SCOPE v1.2
module deadmkt::tokens {

    use std::signer;
    use std::option::{Self, Option};
    use std::string;
    use std::vector;
    use std::error;
    use std::bcs;
    use std::hash;

    use supra_framework::timestamp;
    use supra_framework::block;
    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::object;
    use supra_framework::fungible_asset::{Self, FungibleAsset, MintRef, BurnRef, Metadata};
    use supra_framework::primary_fungible_store;
    use supra_framework::event;

    use supra_addr::supra_vrf;
    use supra_addr::deposit::{Self, SupraVRFPermit};

    use deadmkt::pool_config;
    use deadmkt::escrow;
    use deadmkt::nft;

    // ================================================================
    // Friends -- enables exits::burn_trustee_nft to sweep escrow on burn
    // ================================================================

    friend deadmkt::exits;

    // ================================================================
    // Constants
    // ================================================================

    // Global mint state enum
    const STATE_AWAITING_TRIGGER: u8 = 0;
    const STATE_DVRF_PENDING: u8 = 1;
    const STATE_OPEN: u8 = 2;
    const STATE_BLOCKED: u8 = 3;

    // Token symbol enum
    const SYMBOL_EMM: u8 = 0;
    const SYMBOL_KAY: u8 = 1;
    const SYMBOL_TEE: u8 = 2;

    // Exchange rate: 10 tokens per 1 SUPRA
    // 1 SUPRA = 100_000_000 quants (8 decimals)
    // 1 token = 100_000 base units (5 decimals)
    // 10 tokens = 1_000_000 base units = 100_000_000 SUPRA quants
    // So 1 token base unit = 100 SUPRA quants
    const SUPRA_PER_TOKEN_UNIT: u64 = 100;

    // Timing constants (fixed -- not environment-dependent)
    const SECONDS_PER_DAY: u64 = 86400;
    const ROTATION_SLOTS: u64 = 8;

    // Timing defaults (configurable via MintConfig -- see update_mint_config)
    // Production values. Use update_mint_config for testnet tuning.
    const DEFAULT_FIRST_MINT_HOLD_SECS: u64 = 691200;   // 8 days
    const DEFAULT_DVRF_TIMEOUT_BLOCKS: u64 = 100;
    const DEFAULT_BLOCK_BASE_DURATION_SECS: u64 = 518400; // 6 days
    const DEFAULT_ROTATION_HOUR_STEP: u64 = 10800;        // 3 hours

    // Resource account seeds
    const TREASURY_SEED: vector<u8> = b"deadmkt_treasury";
    const PENDING_ESCROW_SEED: vector<u8> = b"deadmkt_pending_mint_escrow";
    const LOCK_VAULT_SEED: vector<u8> = b"deadmkt_lock_vault";

    // FA object seeds
    const EMM_SEED: vector<u8> = b"deadmkt_emm";
    const KAY_SEED: vector<u8> = b"deadmkt_kay";
    const TEE_SEED: vector<u8> = b"deadmkt_tee";

    // ================================================================
    // Error codes
    // ================================================================

    const E_TOTAL_NOT_DIVISIBLE_BY_10: u64 = 1;
    const E_BASE_RATIO_LIMIT_EXCEEDED: u64 = 2;
    const E_DELTA_RATIO_LIMIT_EXCEEDED: u64 = 3;
    const E_ZERO_AMOUNT: u64 = 4;
    const E_NOT_REGISTERED: u64 = 5;
    const E_HAS_PENDING_MINT: u64 = 6;
    const E_IS_DVRF_TRIGGER: u64 = 7;
    const E_DVRF_PENDING: u64 = 8;
    const E_MINTING_BLOCKED: u64 = 9;
    const E_NO_MINT_STATE: u64 = 10;
    const E_NO_PENDING_MINT: u64 = 11;
    const E_HOLD_PERIOD_ACTIVE: u64 = 12;
    const E_NOT_DVRF_PENDING: u64 = 13;
    const E_NOT_TRIGGER_MINTER: u64 = 14;
    const E_TIMEOUT_NOT_REACHED: u64 = 15;
    const E_INSUFFICIENT_PENDING_ESCROW: u64 = 16;
    const E_INSUFFICIENT_TREASURY: u64 = 17;
    const E_INSUFFICIENT_BALANCE: u64 = 18;
    const E_INVALID_SYMBOL: u64 = 19;
    const E_LOCK_TOO_SHORT: u64 = 20;
    const E_LOCK_TOO_LONG: u64 = 21;
    const E_NO_VAULT: u64 = 22;
    const E_INVALID_LOCK_INDEX: u64 = 23;
    const E_LOCK_ALREADY_CLAIMED: u64 = 24;
    const E_LOCK_PERIOD_ACTIVE: u64 = 25;
    const E_INVALID_LOCK_DURATION: u64 = 26;
    const E_HAS_ACTIVE_LOCKS: u64 = 27;
    const E_NOT_ADMIN: u64 = 28;
    const E_ALREADY_INITIALIZED: u64 = 29;
    const E_DVRF_NOT_INITIALIZED: u64 = 30;
    const E_AMOUNT_BELOW_TRADE_MIN: u64 = 31;
    const E_DUST_TOO_LARGE: u64 = 32;
    const E_SELF_DONATE: u64 = 33;
    const E_SUPRA_OVERFLOW: u64 = 34;  // H5/F6: exit-path conversion exceeds u64 SUPRA
    const E_LOCK_CAP_EXCEEDED: u64 = 35;   // H6: max_lock_duration above the hard cap
    const E_HOLD_EXCEEDS_UNREGISTERED_GRACE: u64 = 36; // H6: first_mint_hold > UNREGISTERED_GRACE

    // F6/H7 lemma f: u64 ceiling for exit-path u128 intermediates.
    const U64_MAX_U128: u128 = 18446744073709551615;

    /// H6: hard cap on max_lock_duration_secs -- an EXIT-GUARANTEE parameter
    /// (H4/F4): it bounds the worst-case self-imposed exit delay and janitor
    /// latency, because the burn path WAITS OUT unexpired locks rather than
    /// breaking them. PLACEHOLDER 180 days pending user calibration at AOE6.
    const MAX_LOCK_DURATION_CAP_SECS: u64 = 15_552_000;

    // ================================================================
    // Resources
    // ================================================================

    /// Treasury resource account -- holds SUPRA backing circulating supply.
    struct Treasury has key {
        signer_cap: SignerCapability,
        addr: address,
    }

    /// PendingMintEscrow resource account -- holds SUPRA for unclaimed mints.
    struct PendingMintEscrow has key {
        signer_cap: SignerCapability,
        addr: address,
    }

    /// LockVault resource account -- holds FA tokens locked by trustees.
    struct LockVault has key {
        signer_cap: SignerCapability,
        addr: address,
    }

    /// FA capabilities for the three tokens.
    struct TokenCaps has key {
        emm_mint_ref: MintRef,
        emm_burn_ref: BurnRef,
        emm_metadata_addr: address,
        kay_mint_ref: MintRef,
        kay_burn_ref: BurnRef,
        kay_metadata_addr: address,
        tee_mint_ref: MintRef,
        tee_burn_ref: BurnRef,
        tee_metadata_addr: address,
    }

    /// Global minting state machine.
    struct GlobalMintState has key {
        state: u8,
        current_period_end: u64,
        current_hold_duration: u64,
        block_end: u64,
        rotation_index: u64,
        pending_trigger_address: address,
        pending_trigger_supra: u64,
        pending_trigger_m: u64,
        pending_trigger_k: u64,
        pending_trigger_t: u64,
        pending_since: u64,
        total_minted_m: u64,
        total_minted_k: u64,
        total_minted_t: u64,
        circulating_m: u64,
        circulating_k: u64,
        circulating_t: u64,
    }

    /// Per-mint record. Stored inside NftMintState.pending_mint.
    struct PendingMint has store, drop, copy {
        m_amount: u64,
        k_amount: u64,
        t_amount: u64,
        supra_cost: u64,
        claimable_at: u64,
    }

    /// Per-trustee minting state.
    struct NftMintState has key {
        first_mint_completed: bool,
        pending_mint: Option<PendingMint>,
    }

    /// Admin-configurable lock duration bounds.
    struct LockConfig has key {
        min_lock_duration_secs: u64,
        max_lock_duration_secs: u64,
    }

    /// Admin-configurable minting timing parameters.
    /// Deployed with production defaults, adjusted for testnet via update_mint_config.
    struct MintConfig has key {
        first_mint_hold_secs: u64,
        dvrf_timeout_blocks: u64,
        block_base_duration_secs: u64,
        rotation_hour_step: u64,
        dvrf_enabled: bool,
    }

    /// Individual lock record.
    struct TokenLock has store, drop, copy {
        symbol: u8,
        amount: u64,
        minimum_unlock_at: u64,
        claimed: bool,
    }

    /// Per-trustee vault holding locked tokens.
    struct TokenVault has key {
        locks: vector<TokenLock>,
    }

    // ================================================================
    // dVRF V3 -- Permit-based capability for Supra dVRF requests
    // ================================================================

    /// Module identifier for the dVRF permit (used as type parameter).
    struct DeadMKTDvrf has store {}

    /// Stores the dVRF permit capability. Created once via init_dvrf().
    struct DvrfPermitCap has key {
        permit: SupraVRFPermit<DeadMKTDvrf>,
    }

    // ================================================================
    // Events
    // ================================================================

    #[event]
    struct MintRequested has drop, store {
        trustee_address: address,
        m_amount: u64,
        k_amount: u64,
        t_amount: u64,
        supra_cost: u64,
        hold_duration: u64,
        claimable_at: u64,
        is_first_mint: bool,
        timestamp: u64,
    }

    #[event]
    struct DvrfTriggered has drop, store {
        trigger_address: address,
        supra_committed: u64,
        m_amount: u64,
        k_amount: u64,
        t_amount: u64,
        timestamp: u64,
    }

    #[event]
    struct DvrfPeriodSet has drop, store {
        roll_result: u64,
        hold_duration_secs: u64,
        period_end: u64,
        triggered_by: address,
        timestamp: u64,
    }

    #[event]
    struct MintBlocked has drop, store {
        roll_result: u64,
        block_end: u64,
        rotation_index: u64,
        surplus_hours: u64,
        timestamp: u64,
    }

    #[event]
    struct MintRefunded has drop, store {
        refund_address: address,
        supra_amount: u64,
        // 0 = roll_7, 1 = dvrf_timeout_by_trigger, 2 = dvrf_expired_permissionless,
        // 3 = resolve_inactive (H4: personal pending mint refunded to the trustee)
        reason: u8,
        timestamp: u64,
    }

    // MintRefunded reason values (see field comment above).
    const REFUND_REASON_ROLL_7: u8 = 0;
    const REFUND_REASON_DVRF_TIMEOUT_BY_TRIGGER: u8 = 1;
    const REFUND_REASON_DVRF_EXPIRED_PERMISSIONLESS: u8 = 2;
    const REFUND_REASON_RESOLVE_INACTIVE: u8 = 3;

    #[event]
    struct MintClaimed has drop, store {
        trustee_address: address,
        m_amount: u64,
        k_amount: u64,
        t_amount: u64,
        timestamp: u64,
    }

    // C-NO-PT-WD (2026-05-19): four-way burn reason tag. Lets consumers
    // (indexer, dashboard, AI trader) distinguish gas top-ups from
    // profit takeouts from exits without address-comparison heuristics.
    // Document the mapping wherever this event is consumed.
    const BURN_REASON_FROM_ESCROW: u8 = 0;      // gas top-up; SUPRA returns to escrow
    const BURN_REASON_PROFIT_TAKEOUT: u8 = 1;   // profit takeout; SUPRA to the recipient (payout)
    const BURN_REASON_RUSHED_WITHDRAWAL: u8 = 2; // emergency exit; SUPRA to the recipient (payout)
    const BURN_REASON_CLAIM_ALL: u8 = 3;        // end-of-life exit; SUPRA to the recipient (payout)
    // 4 RETIRED at H5 (was BURN_REASON_BURN_EXIT): the terminal burn's
    // full-remainder conversion emits ExitConversionExecuted (per-token
    // amounts) instead of MktBurned. Value reserved -- do not reuse.

    #[event]
    struct MktBurned has drop, store {
        burner_address: address,
        recipient_address: address,  // who receives the SUPRA (trustee, or the payout recipient)
        amount_each: u64,
        supra_returned: u64,
        timestamp: u64,
        // 0=from_escrow, 1=profit_takeout, 2=rushed_withdrawal,
        // 3=claim_all, 4=burn_exit. See BURN_REASON_* consts.
        reason: u8,
    }

    #[event]
    /// H5: emitted by the terminal burn's full-remainder conversion (one
    /// per burn with a nonzero remainder). Replaces MktBurned reason=4 --
    /// per-token amounts are first-class because the remainder may be
    /// imbalanced.
    struct ExitConversionExecuted has drop, store {
        nft_id: u64,
        trustee: address,
        recipient: address,          // payout (trustee path) or trustee (fallback)
        emm_burned: u64,
        kay_burned: u64,
        tee_burned: u64,
        supra_paid: u64,
        timestamp: u64,
    }

    #[event]
    struct MintBlockLifted has drop, store {
        rotation_index: u64,
        timestamp: u64,
    }

    #[event]
    struct TokenLocked has drop, store {
        trustee_address: address,
        symbol: u8,
        amount: u64,
        unlock_at: u64,
        timestamp: u64,
    }

    #[event]
    struct TokenUnlocked has drop, store {
        trustee_address: address,
        symbol: u8,
        amount: u64,
        timestamp: u64,
    }

    #[event]
    struct DustDonated has drop, store {
        from_address: address,
        to_nft_id: u64,
        token_metadata: address,
        amount: u64,
        timestamp: u64,
    }

    #[event]
    struct MintConfigUpdated has drop, store {
        updated_by: address,
        first_mint_hold_secs: u64,
        dvrf_timeout_blocks: u64,
        block_base_duration_secs: u64,
        rotation_hour_step: u64,
        dvrf_enabled: bool,
        timestamp: u64,
    }

    // ================================================================
    // init_module
    // ================================================================

    fun init_module(deployer: &signer) {
        // Create Treasury resource account (holds SUPRA)
        let (treasury_signer, treasury_cap) =
            account::create_resource_account(deployer, TREASURY_SEED);
        let treasury_addr = signer::address_of(&treasury_signer);
        coin::register<SupraCoin>(&treasury_signer);
        move_to(deployer, Treasury {
            signer_cap: treasury_cap,
            addr: treasury_addr,
        });

        // Create PendingMintEscrow resource account (holds SUPRA)
        let (escrow_signer, escrow_cap) =
            account::create_resource_account(deployer, PENDING_ESCROW_SEED);
        let escrow_addr = signer::address_of(&escrow_signer);
        coin::register<SupraCoin>(&escrow_signer);
        move_to(deployer, PendingMintEscrow {
            signer_cap: escrow_cap,
            addr: escrow_addr,
        });

        // Create LockVault resource account (holds locked FA tokens)
        let (vault_signer, vault_cap) =
            account::create_resource_account(deployer, LOCK_VAULT_SEED);
        let vault_addr = signer::address_of(&vault_signer);
        move_to(deployer, LockVault {
            signer_cap: vault_cap,
            addr: vault_addr,
        });

        // Create EMM fungible asset
        let emm_constructor = object::create_named_object(deployer, EMM_SEED);
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &emm_constructor,
            option::none(),
            string::utf8(b"EMM"),
            string::utf8(b"EMM"),
            5,
            string::utf8(b""),
            string::utf8(b""),
        );
        let emm_mint_ref = fungible_asset::generate_mint_ref(&emm_constructor);
        let emm_burn_ref = fungible_asset::generate_burn_ref(&emm_constructor);
        let emm_metadata_addr = object::address_from_constructor_ref(&emm_constructor);

        // Create KAY fungible asset
        let kay_constructor = object::create_named_object(deployer, KAY_SEED);
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &kay_constructor,
            option::none(),
            string::utf8(b"KAY"),
            string::utf8(b"KAY"),
            5,
            string::utf8(b""),
            string::utf8(b""),
        );
        let kay_mint_ref = fungible_asset::generate_mint_ref(&kay_constructor);
        let kay_burn_ref = fungible_asset::generate_burn_ref(&kay_constructor);
        let kay_metadata_addr = object::address_from_constructor_ref(&kay_constructor);

        // Create TEE fungible asset
        let tee_constructor = object::create_named_object(deployer, TEE_SEED);
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &tee_constructor,
            option::none(),
            string::utf8(b"TEE"),
            string::utf8(b"TEE"),
            5,
            string::utf8(b""),
            string::utf8(b""),
        );
        let tee_mint_ref = fungible_asset::generate_mint_ref(&tee_constructor);
        let tee_burn_ref = fungible_asset::generate_burn_ref(&tee_constructor);
        let tee_metadata_addr = object::address_from_constructor_ref(&tee_constructor);

        move_to(deployer, TokenCaps {
            emm_mint_ref, emm_burn_ref, emm_metadata_addr,
            kay_mint_ref, kay_burn_ref, kay_metadata_addr,
            tee_mint_ref, tee_burn_ref, tee_metadata_addr,
        });

        // GlobalMintState
        move_to(deployer, GlobalMintState {
            state: STATE_AWAITING_TRIGGER,
            current_period_end: 0,
            current_hold_duration: 0,
            block_end: 0,
            rotation_index: 0,
            pending_trigger_address: @0x0,
            pending_trigger_supra: 0,
            pending_trigger_m: 0,
            pending_trigger_k: 0,
            pending_trigger_t: 0,
            pending_since: 0,
            total_minted_m: 0,
            total_minted_k: 0,
            total_minted_t: 0,
            circulating_m: 0,
            circulating_k: 0,
            circulating_t: 0,
        });

        // LockConfig defaults. H6: floors fire at BOTH init and update.
        assert!(2592000 <= MAX_LOCK_DURATION_CAP_SECS,
            error::invalid_argument(E_LOCK_CAP_EXCEEDED));
        move_to(deployer, LockConfig {
            min_lock_duration_secs: 3600,      // 1 hour
            max_lock_duration_secs: 2592000,   // 30 days
        });

        // MintConfig -- production defaults. H6: the cross-module relational
        // floor (first_mint_hold <= UNREGISTERED_GRACE) validated at init too.
        assert!(DEFAULT_FIRST_MINT_HOLD_SECS <= nft::get_unregistered_grace_secs(),
            error::invalid_argument(E_HOLD_EXCEEDS_UNREGISTERED_GRACE));
        move_to(deployer, MintConfig {
            first_mint_hold_secs: DEFAULT_FIRST_MINT_HOLD_SECS,
            dvrf_timeout_blocks: DEFAULT_DVRF_TIMEOUT_BLOCKS,
            block_base_duration_secs: DEFAULT_BLOCK_BASE_DURATION_SECS,
            rotation_hour_step: DEFAULT_ROTATION_HOUR_STEP,
            dvrf_enabled: false,
        });

        // ESC-1: hand escrow the canonical EMM/KAY/TEE metadata addresses so its
        // deposit allow-list keeps known_tokens restricted to the protocol tokens.
        escrow::register_protocol_tokens(emm_metadata_addr, kay_metadata_addr, tee_metadata_addr);
    }

    // ================================================================
    // init_dvrf -- one-time setup for dVRF V3 permit
    //
    // Call after deploy + wallet whitelisting:
    //   1. deposit::whitelist_client_address(admin, max_txn_fee)
    //   2. Deploy contract
    //   3. init_dvrf(admin)
    //   4. deposit::deposit_fund_v2(admin, @deadmkt, amount)
    //   5. update_mint_config(..., dvrf_enabled: true)
    //
    // NB: the framework helper is still named `deposit::init_vrf_module`
    // -- it's an upstream Supra API we can't rename. Our entry function
    // calls it but exposes the dVRF-consistent name to operators.
    // ================================================================

    public entry fun init_dvrf(
        admin: &signer,
    ) {
        let admin_addr = signer::address_of(admin);
        assert!(admin_addr == pool_config::get_admin(),
            error::permission_denied(E_NOT_ADMIN));
        assert!(!exists<DvrfPermitCap>(@deadmkt),
            error::already_exists(E_ALREADY_INITIALIZED));

        let permit = deposit::init_vrf_module<DeadMKTDvrf>(admin);
        move_to(admin, DvrfPermitCap { permit });
    }

    // ================================================================
    // Internal helpers
    // ================================================================

    fun validate_amounts(m: u64, k: u64, t: u64) {
        assert!(m > 0 && k > 0 && t > 0, error::invalid_argument(E_ZERO_AMOUNT));

        let total = m + k + t;
        // Total must represent a whole number of 10-token groups.
        // 10 tokens = 1_000_000 base units (5 decimals).
        assert!(total % 1000000 == 0, error::invalid_argument(E_TOTAL_NOT_DIVISIBLE_BY_10));

        let (min_val, mid_val, max_val) = sort_three(m, k, t);

        assert!(
            2 * (min_val + mid_val) >= 3 * max_val,
            error::invalid_argument(E_BASE_RATIO_LIMIT_EXCEEDED)
        );

        let spread = mid_val + max_val - 2 * min_val;
        assert!(
            3 * spread <= min_val,
            error::invalid_argument(E_DELTA_RATIO_LIMIT_EXCEEDED)
        );

        // Each token amount must meet the global trade minimum.
        // Prevents minting dust that can't be traded or burned.
        let min_trade = pool_config::get_min_trade_quantity();
        if (min_trade > 0) {
            assert!(min_val >= min_trade,
                error::invalid_argument(E_AMOUNT_BELOW_TRADE_MIN));
        };
    }

    fun sort_three(a: u64, b: u64, c: u64): (u64, u64, u64) {
        let min_val = a;
        let mid_val = b;
        let max_val = c;
        if (min_val > mid_val) { let tmp = min_val; min_val = mid_val; mid_val = tmp; };
        if (mid_val > max_val) { let tmp = mid_val; mid_val = max_val; max_val = tmp; };
        if (min_val > mid_val) { let tmp = min_val; min_val = mid_val; mid_val = tmp; };
        (min_val, mid_val, max_val)
    }

    fun resolve_expired_state(gs: &mut GlobalMintState) {
        let now = timestamp::now_seconds();
        if (gs.state == STATE_OPEN && now > gs.current_period_end) {
            gs.state = STATE_AWAITING_TRIGGER;
        };
        if (gs.state == STATE_BLOCKED && now > gs.block_end) {
            event::emit(MintBlockLifted {
                rotation_index: gs.rotation_index,
                timestamp: now,
            });
            gs.state = STATE_AWAITING_TRIGGER;
        };
    }

    /// Returns the FA balance for the given symbol at the given address.
    fun fa_balance(addr: address, symbol: u8): u64 acquires TokenCaps {
        let caps = borrow_global<TokenCaps>(@deadmkt);
        let meta_addr = if (symbol == SYMBOL_EMM) { caps.emm_metadata_addr }
            else if (symbol == SYMBOL_KAY) { caps.kay_metadata_addr }
            else { caps.tee_metadata_addr };
        let meta_obj = object::address_to_object<Metadata>(meta_addr);
        primary_fungible_store::balance(addr, meta_obj)
    }

    /// Mints FA tokens to the given address.
    fun fa_mint_to(addr: address, symbol: u8, amount: u64) acquires TokenCaps {
        let caps = borrow_global<TokenCaps>(@deadmkt);
        if (symbol == SYMBOL_EMM) {
            let fa = fungible_asset::mint(&caps.emm_mint_ref, amount);
            primary_fungible_store::deposit(addr, fa);
        } else if (symbol == SYMBOL_KAY) {
            let fa = fungible_asset::mint(&caps.kay_mint_ref, amount);
            primary_fungible_store::deposit(addr, fa);
        } else {
            let fa = fungible_asset::mint(&caps.tee_mint_ref, amount);
            primary_fungible_store::deposit(addr, fa);
        };
    }

    /// Burns a FungibleAsset directly using the appropriate burn ref.
    fun fa_burn(fa: FungibleAsset, symbol: u8) acquires TokenCaps {
        let caps = borrow_global<TokenCaps>(@deadmkt);
        if (symbol == SYMBOL_EMM) {
            fungible_asset::burn(&caps.emm_burn_ref, fa);
        } else if (symbol == SYMBOL_KAY) {
            fungible_asset::burn(&caps.kay_burn_ref, fa);
        } else {
            fungible_asset::burn(&caps.tee_burn_ref, fa);
        };
    }

    /// Burns FA tokens from the given signer's primary store.
    fun fa_burn_from(caller: &signer, symbol: u8, amount: u64) acquires TokenCaps {
        let caps = borrow_global<TokenCaps>(@deadmkt);
        if (symbol == SYMBOL_EMM) {
            let meta_obj = object::address_to_object<Metadata>(caps.emm_metadata_addr);
            let fa = primary_fungible_store::withdraw(caller, meta_obj, amount);
            fungible_asset::burn(&caps.emm_burn_ref, fa);
        } else if (symbol == SYMBOL_KAY) {
            let meta_obj = object::address_to_object<Metadata>(caps.kay_metadata_addr);
            let fa = primary_fungible_store::withdraw(caller, meta_obj, amount);
            fungible_asset::burn(&caps.kay_burn_ref, fa);
        } else {
            let meta_obj = object::address_to_object<Metadata>(caps.tee_metadata_addr);
            let fa = primary_fungible_store::withdraw(caller, meta_obj, amount);
            fungible_asset::burn(&caps.tee_burn_ref, fa);
        };
    }

    // ================================================================
    // request_mint
    // ================================================================

    public entry fun request_mint(
        caller: &signer,
        m_amount: u64,
        k_amount: u64,
        t_amount: u64,
    ) acquires GlobalMintState, NftMintState, PendingMintEscrow, MintConfig, DvrfPermitCap, Treasury, TokenCaps {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        assert!(escrow::is_registered(caller_addr),
            error::permission_denied(E_NOT_REGISTERED));

        // If caller has an existing pending mint, auto-claim it if the hold
        // period has expired. This prevents the "double hold" problem where
        // a missed claim window forces a full new hold period.
        // If hold is still active, abort -- you must wait.
        if (exists<NftMintState>(caller_addr)) {
            // Copy pending out in its own scope to release the immutable borrow
            // before inline_claim takes a mutable borrow.
            let maybe_pending = {
                let nft_state = borrow_global<NftMintState>(caller_addr);
                if (option::is_some(&nft_state.pending_mint)) {
                    option::some(*option::borrow(&nft_state.pending_mint))
                } else {
                    option::none()
                }
            };
            if (option::is_some(&maybe_pending)) {
                let pending = option::extract(&mut maybe_pending);
                assert!(now >= pending.claimable_at,
                    error::invalid_state(E_HAS_PENDING_MINT));
                inline_claim(caller, caller_addr, pending);
            };
        };

        validate_amounts(m_amount, k_amount, t_amount);

        let total = m_amount + k_amount + t_amount;
        let supra_cost = total * SUPRA_PER_TOKEN_UNIT;

        let is_first_mint = !exists<NftMintState>(caller_addr) ||
            !borrow_global<NftMintState>(caller_addr).first_mint_completed;

        let gs = borrow_global_mut<GlobalMintState>(@deadmkt);

        if (is_first_mint) {
            let mint_config = borrow_global<MintConfig>(@deadmkt);
            let hold_duration = mint_config.first_mint_hold_secs;
            let claimable_at = now + hold_duration;

            let pending_escrow = borrow_global<PendingMintEscrow>(@deadmkt);
            coin::transfer<SupraCoin>(caller, pending_escrow.addr, supra_cost);

            let pending = PendingMint {
                m_amount, k_amount, t_amount, supra_cost, claimable_at,
            };

            if (!exists<NftMintState>(caller_addr)) {
                move_to(caller, NftMintState {
                    first_mint_completed: false,
                    pending_mint: option::some(pending),
                });
            } else {
                let nft_state = borrow_global_mut<NftMintState>(caller_addr);
                nft_state.pending_mint = option::some(pending);
            };

            event::emit(MintRequested {
                trustee_address: caller_addr,
                m_amount, k_amount, t_amount, supra_cost,
                hold_duration, claimable_at,
                is_first_mint: true, timestamp: now,
            });
        } else {
            assert!(!(gs.state == STATE_DVRF_PENDING &&
                gs.pending_trigger_address == caller_addr),
                error::invalid_state(E_IS_DVRF_TRIGGER));

            resolve_expired_state(gs);

            if (gs.state == STATE_AWAITING_TRIGGER) {
                let pending_escrow = borrow_global<PendingMintEscrow>(@deadmkt);
                coin::transfer<SupraCoin>(caller, pending_escrow.addr, supra_cost);

                gs.state = STATE_DVRF_PENDING;
                gs.pending_trigger_address = caller_addr;
                gs.pending_trigger_supra = supra_cost;
                gs.pending_trigger_m = m_amount;
                gs.pending_trigger_k = k_amount;
                gs.pending_trigger_t = t_amount;
                gs.pending_since = block::get_current_block_height();

                // dVRF V3: if enabled, request random number via permit.
                // If not enabled, state stays DVRF_PENDING for admin_trigger_roll.
                let mint_config = borrow_global<MintConfig>(@deadmkt);
                if (mint_config.dvrf_enabled) {
                    assert!(exists<DvrfPermitCap>(@deadmkt),
                        error::not_found(E_DVRF_NOT_INITIALIZED));
                    let permit = &borrow_global<DvrfPermitCap>(@deadmkt).permit;
                    supra_vrf::rng_request_v2<DeadMKTDvrf>(
                        permit,
                        string::utf8(b"dvrf_callback"),
                        1,                    // 1 random number
                        gs.rotation_index,    // client seed
                        1,                    // 1 block confirmation
                    );
                };
                // If !dvrf_enabled, admin resolves with admin_trigger_roll.
                // State stays DVRF_PENDING until resolved.

                // F8-FIX: emitted AFTER the permit assert + external dVRF
                // call -- aborts roll back events, so emitting before a
                // fallible call is dead observability on the failure path.
                event::emit(DvrfTriggered {
                    trigger_address: caller_addr,
                    supra_committed: supra_cost,
                    m_amount, k_amount, t_amount,
                    timestamp: now,
                });
            } else if (gs.state == STATE_OPEN) {
                let hold_duration = gs.current_hold_duration;
                let claimable_at = now + hold_duration;

                let pending_escrow = borrow_global<PendingMintEscrow>(@deadmkt);
                coin::transfer<SupraCoin>(caller, pending_escrow.addr, supra_cost);

                let nft_state = borrow_global_mut<NftMintState>(caller_addr);
                nft_state.pending_mint = option::some(PendingMint {
                    m_amount, k_amount, t_amount, supra_cost, claimable_at,
                });

                event::emit(MintRequested {
                    trustee_address: caller_addr,
                    m_amount, k_amount, t_amount, supra_cost,
                    hold_duration, claimable_at,
                    is_first_mint: false, timestamp: now,
                });
            } else if (gs.state == STATE_DVRF_PENDING) {
                abort error::invalid_state(E_DVRF_PENDING)
            } else {
                abort error::invalid_state(E_MINTING_BLOCKED)
            };
        };
    }

    // ================================================================
    // process_roll (internal)
    // ================================================================

    fun process_roll(
        roll: u64,
    ) acquires GlobalMintState, NftMintState, PendingMintEscrow, MintConfig {
        let gs = borrow_global_mut<GlobalMintState>(@deadmkt);

        if (gs.state != STATE_DVRF_PENDING) {
            return
        };

        let now = timestamp::now_seconds();
        let trigger_addr = gs.pending_trigger_address;
        let trigger_supra = gs.pending_trigger_supra;
        let trigger_m = gs.pending_trigger_m;
        let trigger_k = gs.pending_trigger_k;
        let trigger_t = gs.pending_trigger_t;

        gs.pending_trigger_address = @0x0;
        gs.pending_trigger_supra = 0;
        gs.pending_trigger_m = 0;
        gs.pending_trigger_k = 0;
        gs.pending_trigger_t = 0;

        if (roll >= 1 && roll <= 6) {
            let hold_duration = roll * SECONDS_PER_DAY;
            let period_end = now + hold_duration;
            let claimable_at = now + hold_duration;

            gs.state = STATE_OPEN;
            gs.current_hold_duration = hold_duration;
            gs.current_period_end = period_end;

            let pending = PendingMint {
                m_amount: trigger_m,
                k_amount: trigger_k,
                t_amount: trigger_t,
                supra_cost: trigger_supra,
                claimable_at,
            };

            if (!exists<NftMintState>(trigger_addr)) {
                abort error::invalid_state(E_NO_MINT_STATE)
            };

            let nft_state = borrow_global_mut<NftMintState>(trigger_addr);
            nft_state.pending_mint = option::some(pending);

            event::emit(DvrfPeriodSet {
                roll_result: roll,
                hold_duration_secs: hold_duration,
                period_end,
                triggered_by: trigger_addr,
                timestamp: now,
            });

            event::emit(MintRequested {
                trustee_address: trigger_addr,
                m_amount: trigger_m,
                k_amount: trigger_k,
                t_amount: trigger_t,
                supra_cost: trigger_supra,
                hold_duration, claimable_at,
                is_first_mint: false, timestamp: now,
            });
        } else {
            // Roll 7: block + refund
            let pending_escrow = borrow_global<PendingMintEscrow>(@deadmkt);
            assert!(
                coin::balance<SupraCoin>(pending_escrow.addr) >= trigger_supra,
                error::invalid_state(E_INSUFFICIENT_PENDING_ESCROW)
            );
            let escrow_signer =
                account::create_signer_with_capability(&pending_escrow.signer_cap);
            coin::transfer<SupraCoin>(&escrow_signer, trigger_addr, trigger_supra);

            let old_rotation = gs.rotation_index;
            let surplus_hours = (old_rotation % ROTATION_SLOTS) + 1;
            let mint_config = borrow_global<MintConfig>(@deadmkt);
            let block_duration =
                mint_config.block_base_duration_secs + surplus_hours * mint_config.rotation_hour_step;
            let block_end = now + block_duration;

            gs.state = STATE_BLOCKED;
            gs.block_end = block_end;
            gs.rotation_index = old_rotation + 1;

            event::emit(MintBlocked {
                roll_result: roll,
                block_end,
                rotation_index: old_rotation + 1,
                surplus_hours,
                timestamp: now,
            });

            event::emit(MintRefunded {
                refund_address: trigger_addr,
                supra_amount: trigger_supra,
                reason: 0,
                timestamp: now,
            });
        };
    }

    // ================================================================
    // dvrf_callback
    //
    // Entry point for Supra dVRF V3 to call asynchronously.
    // Signature matches Supra's expected callback format exactly.
    //
    // Supra's infrastructure calls this after generating a verified
    // random number. verify_callback proves the number is legitimate
    // and from the dVRF network -- prevents fake callbacks.
    // ================================================================

    public entry fun dvrf_callback(
        nonce: u64,
        message: vector<u8>,
        signature: vector<u8>,
        caller_address: address,
        rng_count: u8,
        client_seed: u64,
    ) acquires GlobalMintState, NftMintState, PendingMintEscrow, MintConfig {
        // Verify the callback is legitimate and extract random numbers
        let random_numbers: vector<u256> = supra_vrf::verify_callback(
            nonce, message, signature, caller_address, rng_count, client_seed
        );
        let raw = *vector::borrow(&random_numbers, 0);
        let roll = (((raw % 7) + 1) as u64);

        process_roll(roll);
    }

    // ================================================================
    // admin_trigger_roll
    //
    // Testnet fallback: admin manually resolves DVRF_PENDING state
    // with a hash-based pseudo-random roll. Used before DVRF whitelisting.
    //
    // Roll is derived from: hash(block_height, rotation_index, timestamp)
    // This is NOT cryptographically secure -- testnet only.
    //
    // After DVRF whitelisting, set dvrf_enabled = true via
    // update_mint_config and this function becomes unnecessary.
    // ================================================================

    public entry fun admin_trigger_roll(
        admin: &signer,
    ) acquires GlobalMintState, NftMintState, PendingMintEscrow, MintConfig {
        let admin_addr = signer::address_of(admin);
        assert!(admin_addr == pool_config::get_admin(),
            error::permission_denied(E_NOT_ADMIN));

        let gs = borrow_global<GlobalMintState>(@deadmkt);
        assert!(gs.state == STATE_DVRF_PENDING,
            error::invalid_state(E_NOT_DVRF_PENDING));

        // Hash-based pseudo-random: hash(block_height + rotation_index + timestamp)
        let block_h = block::get_current_block_height();
        let rot = gs.rotation_index;
        let now = timestamp::now_seconds();

        let seed_bytes = bcs::to_bytes(&block_h);
        let rot_bytes = bcs::to_bytes(&rot);
        let time_bytes = bcs::to_bytes(&now);
        vector::append(&mut seed_bytes, rot_bytes);
        vector::append(&mut seed_bytes, time_bytes);

        let hash_result = hash::sha3_256(seed_bytes);
        let first_byte = (*vector::borrow(&hash_result, 0) as u64);
        let roll = (first_byte % 7) + 1;

        process_roll(roll);
    }

    // ================================================================
    // cancel_pending_mint
    // ================================================================

    public entry fun cancel_pending_mint(
        caller: &signer,
    ) acquires GlobalMintState, PendingMintEscrow, MintConfig {
        let caller_addr = signer::address_of(caller);
        {
            let gs = borrow_global<GlobalMintState>(@deadmkt);
            assert!(gs.state == STATE_DVRF_PENDING,
                error::invalid_state(E_NOT_DVRF_PENDING));
            assert!(gs.pending_trigger_address == caller_addr,
                error::permission_denied(E_NOT_TRIGGER_MINTER));
        };
        unwind_dvrf_trigger(REFUND_REASON_DVRF_TIMEOUT_BY_TRIGGER);
    }

    /// Shared dVRF-trigger unwind: timeout check, refund the committed SUPRA
    /// to the trigger trustee (never the caller), reset global state to
    /// AWAITING_TRIGGER. Used by cancel_pending_mint, cancel_expired_dvrf and
    /// the H4 resolve path. Returns (trigger_addr, refunded_amount).
    fun unwind_dvrf_trigger(reason: u8): (address, u64)
        acquires GlobalMintState, PendingMintEscrow, MintConfig
    {
        let gs = borrow_global_mut<GlobalMintState>(@deadmkt);
        assert!(gs.state == STATE_DVRF_PENDING,
            error::invalid_state(E_NOT_DVRF_PENDING));

        // Never break an in-flight dVRF request -- the timeout proves the
        // callback failed. All callers inherit this bound.
        let mint_config = borrow_global<MintConfig>(@deadmkt);
        assert!(block::get_current_block_height() >= gs.pending_since + mint_config.dvrf_timeout_blocks,
            error::invalid_state(E_TIMEOUT_NOT_REACHED));

        let trigger_addr = gs.pending_trigger_address;
        let trigger_supra = gs.pending_trigger_supra;
        let now = timestamp::now_seconds();

        let pending_escrow = borrow_global<PendingMintEscrow>(@deadmkt);
        assert!(
            coin::balance<SupraCoin>(pending_escrow.addr) >= trigger_supra,
            error::invalid_state(E_INSUFFICIENT_PENDING_ESCROW)
        );
        let escrow_signer =
            account::create_signer_with_capability(&pending_escrow.signer_cap);
        coin::transfer<SupraCoin>(&escrow_signer, trigger_addr, trigger_supra);

        gs.state = STATE_AWAITING_TRIGGER;
        gs.pending_trigger_address = @0x0;
        gs.pending_trigger_supra = 0;
        gs.pending_trigger_m = 0;
        gs.pending_trigger_k = 0;
        gs.pending_trigger_t = 0;

        event::emit(MintRefunded {
            refund_address: trigger_addr,
            supra_amount: trigger_supra,
            reason,
            timestamp: now,
        });

        (trigger_addr, trigger_supra)
    }

    // ================================================================
    // cancel_expired_dvrf
    //
    // Permissionless cleanup: anyone can call this to unblock the
    // minting system when a DVRF callback has not arrived in time.
    //
    // Why permissionless:
    //   When global state is DVRF_PENDING, ALL second+ mints are
    //   blocked for every user on the network. If the trigger trustee
    //   is offline or out of gas, nobody can cancel and the entire
    //   minting system is frozen. This function lets any participant
    //   (or an automated monitor) clean up the stuck state.
    //
    // Safety:
    //   - Only callable when state == DVRF_PENDING (no-op otherwise)
    //   - Only callable after dvrf_timeout_blocks have passed
    //   - SUPRA is refunded to the original trigger trustee, not the caller
    //   - No trust required: the timeout proves the dVRF failed
    //
    // The caller pays gas. The trigger trustee gets their SUPRA back.
    // Global state resets to AWAITING_TRIGGER so minting resumes.
    // ================================================================

    public entry fun cancel_expired_dvrf(
        _caller: &signer,
    ) acquires GlobalMintState, PendingMintEscrow, MintConfig {
        unwind_dvrf_trigger(REFUND_REASON_DVRF_EXPIRED_PERMISSIONLESS);
    }

    // ================================================================
    // H4: resolve helpers -- friend fns for exits::resolve_inactive
    //
    // Permissionless dead-trustee cleanup under the anti-theft rule: every
    // refund is forced to the trustee address, never the caller. The exits
    // orchestrator gates all of these on is_abandoned(nft_id).
    // ================================================================

    /// Clear an abandoned trustee's personal PendingMint and refund its
    /// SUPRA backing from PendingMintEscrow to the TRUSTEE wallet (the
    /// claim-style resolution needs the trustee's signer for escrow::deposit,
    /// so refund is the only total path for the dead). Returns the amount.
    public(friend) fun refund_pending_mint_for_resolve(trustee_addr: address): u64
        acquires NftMintState, PendingMintEscrow
    {
        assert!(exists<NftMintState>(trustee_addr),
            error::not_found(E_NO_MINT_STATE));
        let nft_state = borrow_global_mut<NftMintState>(trustee_addr);
        assert!(option::is_some(&nft_state.pending_mint),
            error::not_found(E_NO_PENDING_MINT));
        let pending = option::extract(&mut nft_state.pending_mint);

        let pending_escrow = borrow_global<PendingMintEscrow>(@deadmkt);
        assert!(
            coin::balance<SupraCoin>(pending_escrow.addr) >= pending.supra_cost,
            error::invalid_state(E_INSUFFICIENT_PENDING_ESCROW)
        );
        let escrow_signer =
            account::create_signer_with_capability(&pending_escrow.signer_cap);
        coin::transfer<SupraCoin>(&escrow_signer, trustee_addr, pending.supra_cost);

        event::emit(MintRefunded {
            refund_address: trustee_addr,
            supra_amount: pending.supra_cost,
            reason: REFUND_REASON_RESOLVE_INACTIVE,
            timestamp: timestamp::now_seconds(),
        });

        pending.supra_cost
    }

    /// Clear the global dVRF trigger held by an abandoned trustee. Same
    /// timeout bound + trustee-refund semantics as cancel_expired_dvrf;
    /// additionally asserts the trigger IS the address being resolved.
    /// Returns the refunded amount.
    public(friend) fun cancel_dvrf_trigger_for_resolve(trustee_addr: address): u64
        acquires GlobalMintState, PendingMintEscrow, MintConfig
    {
        {
            let gs = borrow_global<GlobalMintState>(@deadmkt);
            assert!(gs.state == STATE_DVRF_PENDING,
                error::invalid_state(E_NOT_DVRF_PENDING));
            assert!(gs.pending_trigger_address == trustee_addr,
                error::permission_denied(E_NOT_TRIGGER_MINTER));
        };
        let (_, amount) = unwind_dvrf_trigger(REFUND_REASON_DVRF_EXPIRED_PERMISSIONLESS);
        amount
    }

    /// Unlock every EXPIRED-but-unclaimed lock of an abandoned trustee back
    /// into their escrow (the dead-trustee half of unlock_to_escrow, no
    /// signer). UNEXPIRED locks are deliberately left alone -- the F4
    /// wait-out: a lock is a public market supply signal and is never broken,
    /// not even for the dead. Returns the total token units unlocked.
    public(friend) fun unlock_expired_for_resolve(trustee_addr: address): u64
        acquires TokenVault, TokenCaps, LockVault
    {
        assert!(exists<TokenVault>(trustee_addr), error::not_found(E_NO_VAULT));
        let now = timestamp::now_seconds();
        let total_unlocked = 0;

        let token_vault = borrow_global_mut<TokenVault>(trustee_addr);
        let len = vector::length(&token_vault.locks);
        let i = 0;
        while (i < len) {
            let lock = vector::borrow_mut(&mut token_vault.locks, i);
            // Same expiry comparator as unlock_to_escrow (claimable AT the
            // boundary instant) -- the two paths must agree on "expired".
            if (!lock.claimed && now >= lock.minimum_unlock_at) {
                let symbol = lock.symbol;
                let amount = lock.amount;
                lock.claimed = true;

                let caps = borrow_global<TokenCaps>(@deadmkt);
                let lock_vault = borrow_global<LockVault>(@deadmkt);
                let meta_addr = if (symbol == SYMBOL_EMM) { caps.emm_metadata_addr }
                    else if (symbol == SYMBOL_KAY) { caps.kay_metadata_addr }
                    else { caps.tee_metadata_addr };
                let meta_obj = object::address_to_object<Metadata>(meta_addr);
                let vault_signer = account::create_signer_with_capability(&lock_vault.signer_cap);
                let fa = primary_fungible_store::withdraw(&vault_signer, meta_obj, amount);

                escrow::credit_escrow(trustee_addr, meta_addr, fa);

                event::emit(TokenUnlocked {
                    trustee_address: trustee_addr,
                    symbol, amount,
                    timestamp: now,
                });

                total_unlocked = total_unlocked + amount;
            };
            i = i + 1;
        };

        total_unlocked
    }

    /// H4: destroy the per-member mint-state resource at terminal burn.
    /// Removes the resource that would otherwise enable burned-address dVRF
    /// interactions (process_roll aborts E_NO_MINT_STATE on the destroyed
    /// address). Side effect ACCEPTED (F7 relief valve): a re-mint at the
    /// same address reads as a first mint again and skips dVRF.
    public(friend) fun destroy_mint_state_for_exit(trustee_addr: address)
        acquires NftMintState
    {
        if (exists<NftMintState>(trustee_addr)) {
            let NftMintState { first_mint_completed: _, pending_mint } =
                move_from<NftMintState>(trustee_addr);
            // The burn gate (assert_no_pending_state) runs before this.
            assert!(option::is_none(&pending_mint),
                error::invalid_state(E_HAS_PENDING_MINT));
        };
    }

    // ================================================================
    // claim_mint
    // ================================================================

    public entry fun claim_mint(
        caller: &signer,
    ) acquires NftMintState, PendingMintEscrow, Treasury, GlobalMintState, TokenCaps {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        assert!(exists<NftMintState>(caller_addr),
            error::not_found(E_NO_MINT_STATE));

        let pending = {
            let nft_state = borrow_global<NftMintState>(caller_addr);
            assert!(option::is_some(&nft_state.pending_mint),
                error::not_found(E_NO_PENDING_MINT));
            *option::borrow(&nft_state.pending_mint)
        };

        assert!(now >= pending.claimable_at,
            error::invalid_state(E_HOLD_PERIOD_ACTIVE));

        inline_claim(caller, caller_addr, pending);
    }

    // ================================================================
    // inline_claim (internal helper)
    // ================================================================

    /// Shared claim logic used by both claim_mint and auto-claim in request_mint.
    /// Transfers SUPRA to treasury, mints tokens to escrow, clears pending state.
    fun inline_claim(
        caller: &signer,
        caller_addr: address,
        pending: PendingMint,
    ) acquires PendingMintEscrow, Treasury, GlobalMintState, TokenCaps, NftMintState {
        // Move SUPRA: PendingMintEscrow -> Treasury
        let pending_escrow = borrow_global<PendingMintEscrow>(@deadmkt);
        assert!(
            coin::balance<SupraCoin>(pending_escrow.addr) >= pending.supra_cost,
            error::invalid_state(E_INSUFFICIENT_PENDING_ESCROW)
        );
        let escrow_signer =
            account::create_signer_with_capability(&pending_escrow.signer_cap);
        let treasury = borrow_global<Treasury>(@deadmkt);
        coin::transfer<SupraCoin>(&escrow_signer, treasury.addr, pending.supra_cost);

        // C1: Mint FA tokens to caller's primary store, then deposit into escrow.
        // Tokens exist in the wallet only within this transaction -- never
        // observable externally. The deposit() call also sets last_activity_at
        // on-chain, reactivating inactive NFTs.
        let caps = borrow_global<TokenCaps>(@deadmkt);
        let emm_meta = caps.emm_metadata_addr;
        let kay_meta = caps.kay_metadata_addr;
        let tee_meta = caps.tee_metadata_addr;

        fa_mint_to(caller_addr, SYMBOL_EMM, pending.m_amount);
        escrow::deposit(caller, emm_meta, pending.m_amount);

        fa_mint_to(caller_addr, SYMBOL_KAY, pending.k_amount);
        escrow::deposit(caller, kay_meta, pending.k_amount);

        fa_mint_to(caller_addr, SYMBOL_TEE, pending.t_amount);
        escrow::deposit(caller, tee_meta, pending.t_amount);

        // Update global counters
        let gs = borrow_global_mut<GlobalMintState>(@deadmkt);
        gs.total_minted_m = gs.total_minted_m + pending.m_amount;
        gs.total_minted_k = gs.total_minted_k + pending.k_amount;
        gs.total_minted_t = gs.total_minted_t + pending.t_amount;
        gs.circulating_m = gs.circulating_m + pending.m_amount;
        gs.circulating_k = gs.circulating_k + pending.k_amount;
        gs.circulating_t = gs.circulating_t + pending.t_amount;

        // Clear pending, mark first mint done
        let nft_state = borrow_global_mut<NftMintState>(caller_addr);
        nft_state.pending_mint = option::none();
        nft_state.first_mint_completed = true;

        event::emit(MintClaimed {
            trustee_address: caller_addr,
            m_amount: pending.m_amount,
            k_amount: pending.k_amount,
            t_amount: pending.t_amount,
            timestamp: timestamp::now_seconds(),
        });
    }

    // burn_mkt: Removed in DMKT9 -- use burn_from_escrow instead

    // ================================================================
    // C2: burn_from_escrow -- escrow-to-SUPRA without wallet hop
    // ================================================================

    /// Burn equal triples from escrow, return SUPRA to trustee.
    /// Tokens are debited from escrow and burned directly -- never touch wallet.
    /// Use this for gas recovery or position reduction.
    public entry fun burn_from_escrow(
        caller: &signer,
        burn_amount: u64,
    ) acquires Treasury, GlobalMintState, TokenCaps {
        let caller_addr = signer::address_of(caller);
        assert!(escrow::is_registered(caller_addr),
            error::permission_denied(E_NOT_REGISTERED));

        let supra_return = burn_triples_from_escrow(caller_addr, burn_amount);

        // Return SUPRA to trustee (for gas)
        let treasury = borrow_global<Treasury>(@deadmkt);
        assert!(
            coin::balance<SupraCoin>(treasury.addr) >= supra_return,
            error::invalid_state(E_INSUFFICIENT_TREASURY)
        );
        let treasury_signer =
            account::create_signer_with_capability(&treasury.signer_cap);
        coin::transfer<SupraCoin>(&treasury_signer, caller_addr, supra_return);

        event::emit(MktBurned {
            burner_address: caller_addr,
            recipient_address: caller_addr,
            amount_each: burn_amount,
            supra_returned: supra_return,
            timestamp: timestamp::now_seconds(),
            reason: BURN_REASON_FROM_ESCROW,
        });
    }

    /// Burn equal triples from escrow, return SUPRA to `recipient`.
    /// The trustee initiates the burn and chooses the recipient (the node
    /// supplies its configured payout address). Use this for profit takeout.
    public entry fun burn_for_profit(
        caller: &signer,
        burn_amount: u64,
        recipient: address,
    ) acquires Treasury, GlobalMintState, TokenCaps {
        let caller_addr = signer::address_of(caller);
        assert!(escrow::is_registered(caller_addr),
            error::permission_denied(E_NOT_REGISTERED));

        let supra_return = burn_triples_from_escrow(caller_addr, burn_amount);

        // Return SUPRA to the recipient (profit payout)
        let treasury = borrow_global<Treasury>(@deadmkt);
        assert!(
            coin::balance<SupraCoin>(treasury.addr) >= supra_return,
            error::invalid_state(E_INSUFFICIENT_TREASURY)
        );
        let treasury_signer =
            account::create_signer_with_capability(&treasury.signer_cap);
        coin::transfer<SupraCoin>(&treasury_signer, recipient, supra_return);

        event::emit(MktBurned {
            burner_address: caller_addr,
            recipient_address: recipient,
            amount_each: burn_amount,
            supra_returned: supra_return,
            timestamp: timestamp::now_seconds(),
            reason: BURN_REASON_PROFIT_TAKEOUT,
        });
    }

    /// Shared burn logic: debit equal triples from escrow, burn them,
    /// update circulating supply. Returns the SUPRA amount to distribute.
    fun burn_triples_from_escrow(
        trustee_addr: address,
        burn_amount: u64,
    ): u64 acquires TokenCaps, GlobalMintState {
        assert!(burn_amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        // Debit and burn each token directly from escrow
        let emm_meta = get_metadata_address(SYMBOL_EMM);
        let kay_meta = get_metadata_address(SYMBOL_KAY);
        let tee_meta = get_metadata_address(SYMBOL_TEE);

        let emm_fa = escrow::debit_escrow(trustee_addr, emm_meta, burn_amount);
        let kay_fa = escrow::debit_escrow(trustee_addr, kay_meta, burn_amount);
        let tee_fa = escrow::debit_escrow(trustee_addr, tee_meta, burn_amount);

        fa_burn(emm_fa, SYMBOL_EMM);
        fa_burn(kay_fa, SYMBOL_KAY);
        fa_burn(tee_fa, SYMBOL_TEE);

        // Update circulating supply
        let gs = borrow_global_mut<GlobalMintState>(@deadmkt);
        gs.circulating_m = gs.circulating_m - burn_amount;
        gs.circulating_k = gs.circulating_k - burn_amount;
        gs.circulating_t = gs.circulating_t - burn_amount;

        // Return SUPRA value -- u128 intermediates (F6 exit-path sweep;
        // H7 lemma f), asserted back into u64.
        let supra_128 = (burn_amount as u128) * 3 * (SUPRA_PER_TOKEN_UNIT as u128);
        assert!(supra_128 <= U64_MAX_U128, error::invalid_state(E_SUPRA_OVERFLOW));
        (supra_128 as u64)
    }

    // ================================================================
    // C3: claim_all_as_supra -- trustee exit as SUPRA
    // ================================================================

    /// Trustee claims all escrowed tokens as SUPRA to `recipient` (payout).
    /// Burns max equal triples from escrow. Any imbalanced remainder stays
    /// in escrow (not wallet). Tokens never pass through any wallet.
    public entry fun claim_all_as_supra(
        caller: &signer,
        nft_id: u64,
        recipient: address,
    ) acquires Treasury, GlobalMintState, TokenCaps {
        let caller_addr = signer::address_of(caller);

        // Authorize and get max burnable triple amount
        // (verifies caller is the trustee; handles holding period, grace, R52)
        let (trustee_addr, burn_amount) =
            escrow::authorize_claim_all(caller_addr, nft_id);

        if (burn_amount > 0) {
            let supra_return = burn_triples_from_escrow(trustee_addr, burn_amount);

            // Return SUPRA to the recipient (payout)
            let treasury = borrow_global<Treasury>(@deadmkt);
            assert!(
                coin::balance<SupraCoin>(treasury.addr) >= supra_return,
                error::invalid_state(E_INSUFFICIENT_TREASURY)
            );
            let treasury_signer =
                account::create_signer_with_capability(&treasury.signer_cap);
            coin::transfer<SupraCoin>(&treasury_signer, recipient, supra_return);

            event::emit(MktBurned {
                burner_address: caller_addr,
                recipient_address: recipient,
                amount_each: burn_amount,
                supra_returned: supra_return,
                timestamp: timestamp::now_seconds(),
                reason: BURN_REASON_CLAIM_ALL,
            });
        };
    }

    // ================================================================
    // H5: convert_full_remainder_for_exit -- terminal conversion for
    // exits::burn_trustee_nft (replaces the min-triple burn_to_supra_for_exit)
    // ================================================================

    /// Convert the ENTIRE escrow remainder per-token at the fixed peg
    /// (SUPRA_PER_TOKEN_UNIT), pay the SUPRA to `recipient`, leave every
    /// balance at zero. No-signer; called ONLY by the burn orchestrator.
    ///
    /// EXPLICIT CARVE-OUT from C-NO-PT-WD: this is an internal one-shot exit
    /// conversion inside the terminal burn, NOT a user-facing per-token
    /// withdrawal path -- C-NO-PT-WD stays in force everywhere else (the
    /// authorize_* paths keep the equal-triple rule). Solvency is
    /// per-token-unit by identity: every unit was minted against exactly
    /// SUPRA_PER_TOKEN_UNIT of backing and converts at the same constant
    /// (I2); circulating counters decrement exactly here (I5); all
    /// multiplies in u128 (F6; H7 lemma f).
    ///
    /// Returns the SUPRA paid (0 if no escrow or empty escrow).
    public(friend) fun convert_full_remainder_for_exit(
        nft_id: u64,
        recipient: address,
    ): u64 acquires Treasury, GlobalMintState, TokenCaps {
        let trustee_addr = nft::get_trustee_address(nft_id);

        let emm_meta = get_metadata_address(SYMBOL_EMM);
        let kay_meta = get_metadata_address(SYMBOL_KAY);
        let tee_meta = get_metadata_address(SYMBOL_TEE);

        let emm_bal = escrow::get_balance(nft_id, emm_meta);
        let kay_bal = escrow::get_balance(nft_id, kay_meta);
        let tee_bal = escrow::get_balance(nft_id, tee_meta);

        if (emm_bal > 0) {
            fa_burn(escrow::debit_escrow(trustee_addr, emm_meta, emm_bal), SYMBOL_EMM);
        };
        if (kay_bal > 0) {
            fa_burn(escrow::debit_escrow(trustee_addr, kay_meta, kay_bal), SYMBOL_KAY);
        };
        if (tee_bal > 0) {
            fa_burn(escrow::debit_escrow(trustee_addr, tee_meta, tee_bal), SYMBOL_TEE);
        };

        // Sum + peg conversion entirely in u128 (lemma f: no exit-path
        // arithmetic overflows at maximum representable balances).
        let total_128 = (emm_bal as u128) + (kay_bal as u128) + (tee_bal as u128);
        if (total_128 == 0) {
            return 0
        };

        // I5: circulating decrements exactly match the burned amounts.
        let gs = borrow_global_mut<GlobalMintState>(@deadmkt);
        gs.circulating_m = gs.circulating_m - emm_bal;
        gs.circulating_k = gs.circulating_k - kay_bal;
        gs.circulating_t = gs.circulating_t - tee_bal;

        let supra_128 = total_128 * (SUPRA_PER_TOKEN_UNIT as u128);
        assert!(supra_128 <= U64_MAX_U128, error::invalid_state(E_SUPRA_OVERFLOW));
        let supra_return = (supra_128 as u64);

        let treasury = borrow_global<Treasury>(@deadmkt);
        assert!(
            coin::balance<SupraCoin>(treasury.addr) >= supra_return,
            error::invalid_state(E_INSUFFICIENT_TREASURY)
        );
        let treasury_signer =
            account::create_signer_with_capability(&treasury.signer_cap);
        coin::transfer<SupraCoin>(&treasury_signer, recipient, supra_return);

        event::emit(ExitConversionExecuted {
            nft_id,
            trustee: trustee_addr,
            recipient,
            emm_burned: emm_bal,
            kay_burned: kay_bal,
            tee_burned: tee_bal,
            supra_paid: supra_return,
            timestamp: timestamp::now_seconds(),
        });

        supra_return
    }

    /// H5: destroy the (fully-claimed) TokenVault at terminal burn. The burn
    /// gate + expired-lock drain guarantee no unclaimed entry remains;
    /// asserted structurally here -- either misreading of "active"
    /// resurrects a ghost (a ghost VAULT under "active=unexpired", the F4
    /// livelock under "active=any entry").
    public(friend) fun destroy_token_vault_for_exit(trustee_addr: address)
        acquires TokenVault
    {
        if (!exists<TokenVault>(trustee_addr)) {
            return
        };
        let TokenVault { locks } = move_from<TokenVault>(trustee_addr);
        let i = 0;
        let len = vector::length(&locks);
        while (i < len) {
            assert!(vector::borrow(&locks, i).claimed,
                error::invalid_state(E_HAS_ACTIVE_LOCKS));
            i = i + 1;
        };
        // vector<TokenLock> has drop -- claimed husks are discarded.
    }

    // ================================================================
    // rushed_withdrawal_as_supra -- trustee emergency exit as SUPRA
    // ================================================================

    /// Trustee rushed withdrawal as SUPRA to `recipient` (payout).
    /// Burns max equal triples from escrow.
    /// Requires prior request_rushed_withdrawal and grace period expiry.
    /// Tokens never pass through any wallet.
    public entry fun rushed_withdrawal_as_supra(
        caller: &signer,
        nft_id: u64,
        recipient: address,
    ) acquires Treasury, GlobalMintState, TokenCaps {
        let caller_addr = signer::address_of(caller);

        // Authorize and get max burnable triple amount
        // (verifies caller is the trustee; handles grace, R52 freeze, pending)
        let (trustee_addr, burn_amount) =
            escrow::authorize_rushed_withdrawal(caller_addr, nft_id);

        if (burn_amount > 0) {
            let supra_return = burn_triples_from_escrow(trustee_addr, burn_amount);

            // Return SUPRA to the recipient (payout)
            let treasury = borrow_global<Treasury>(@deadmkt);
            assert!(
                coin::balance<SupraCoin>(treasury.addr) >= supra_return,
                error::invalid_state(E_INSUFFICIENT_TREASURY)
            );
            let treasury_signer =
                account::create_signer_with_capability(&treasury.signer_cap);
            coin::transfer<SupraCoin>(&treasury_signer, recipient, supra_return);

            event::emit(MktBurned {
                burner_address: caller_addr,
                recipient_address: recipient,
                amount_each: burn_amount,
                supra_returned: supra_return,
                timestamp: timestamp::now_seconds(),
                reason: BURN_REASON_RUSHED_WITHDRAWAL,
            });
        };
    }

    // ================================================================
    // lock_tokens
    // ================================================================

    /// Lock tokens directly from escrow into the vault.
    /// Tokens never pass through the wallet.
    public entry fun lock_from_escrow(
        caller: &signer,
        symbol: u8,
        amount: u64,
        min_duration_secs: u64,
    ) acquires LockConfig, TokenVault, TokenCaps, LockVault {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        assert!(escrow::is_registered(caller_addr),
            error::permission_denied(E_NOT_REGISTERED));
        assert!(symbol <= 2, error::invalid_argument(E_INVALID_SYMBOL));
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        let lock_config = borrow_global<LockConfig>(@deadmkt);
        assert!(min_duration_secs >= lock_config.min_lock_duration_secs,
            error::invalid_argument(E_LOCK_TOO_SHORT));
        assert!(min_duration_secs <= lock_config.max_lock_duration_secs,
            error::invalid_argument(E_LOCK_TOO_LONG));

        // Withdraw FA from escrow directly (no wallet hop)
        let meta_addr = get_metadata_address(symbol);
        let fa = escrow::debit_escrow(caller_addr, meta_addr, amount);

        // Deposit FA into lock vault
        let lock_vault = borrow_global<LockVault>(@deadmkt);
        primary_fungible_store::deposit(lock_vault.addr, fa);

        let unlock_at = now + min_duration_secs;

        if (!exists<TokenVault>(caller_addr)) {
            move_to(caller, TokenVault {
                locks: vector::empty(),
            });
        };

        let token_vault = borrow_global_mut<TokenVault>(caller_addr);
        vector::push_back(&mut token_vault.locks, TokenLock {
            symbol,
            amount,
            minimum_unlock_at: unlock_at,
            claimed: false,
        });

        event::emit(TokenLocked {
            trustee_address: caller_addr,
            symbol, amount, unlock_at,
            timestamp: now,
        });
    }

    // ================================================================
    // unlock_to_escrow
    // ================================================================

    /// Unlock tokens from vault directly back into escrow.
    /// Tokens never pass through the wallet.
    public entry fun unlock_to_escrow(
        caller: &signer,
        lock_index: u64,
    ) acquires TokenVault, TokenCaps, LockVault {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        assert!(exists<TokenVault>(caller_addr),
            error::not_found(E_NO_VAULT));

        let token_vault = borrow_global_mut<TokenVault>(caller_addr);
        let len = vector::length(&token_vault.locks);
        assert!(lock_index < len,
            error::out_of_range(E_INVALID_LOCK_INDEX));

        let lock = vector::borrow_mut(&mut token_vault.locks, lock_index);
        assert!(!lock.claimed, error::invalid_state(E_LOCK_ALREADY_CLAIMED));
        assert!(now >= lock.minimum_unlock_at,
            error::invalid_state(E_LOCK_PERIOD_ACTIVE));

        let symbol = lock.symbol;
        let amount = lock.amount;
        lock.claimed = true;

        // Withdraw FA from lock vault
        let caps = borrow_global<TokenCaps>(@deadmkt);
        let lock_vault = borrow_global<LockVault>(@deadmkt);
        let meta_addr = if (symbol == SYMBOL_EMM) { caps.emm_metadata_addr }
            else if (symbol == SYMBOL_KAY) { caps.kay_metadata_addr }
            else { caps.tee_metadata_addr };
        let meta_obj = object::address_to_object<Metadata>(meta_addr);
        let vault_signer = account::create_signer_with_capability(&lock_vault.signer_cap);
        let fa = primary_fungible_store::withdraw(&vault_signer, meta_obj, amount);

        // Deposit directly into escrow (not wallet)
        escrow::credit_escrow(caller_addr, meta_addr, fa);

        event::emit(TokenUnlocked {
            trustee_address: caller_addr,
            symbol, amount,
            timestamp: now,
        });
    }

    // ================================================================
    // donate_dust -- gift sub-minimum tokens to another NFT's escrow
    // ================================================================

    /// Donate a sub-minimum token amount from caller's escrow to another
    /// NFT's escrow. Amount must be < min_trade_quantity (can only move
    /// untradeable dust). A hat tip to good counterparties.
    public entry fun donate_dust(
        caller: &signer,
        recipient_nft_id: u64,
        symbol: u8,
        amount: u64,
    ) acquires TokenCaps {
        let caller_addr = signer::address_of(caller);

        assert!(escrow::is_registered(caller_addr),
            error::permission_denied(E_NOT_REGISTERED));
        assert!(symbol <= 2, error::invalid_argument(E_INVALID_SYMBOL));
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        // Must be below trade minimum (can only donate dust)
        let min_trade = pool_config::get_min_trade_quantity();
        assert!(min_trade > 0 && amount < min_trade,
            error::invalid_argument(E_DUST_TOO_LARGE));

        // Recipient must be registered. (Liveness is NOT required: a dust
        // donation is a zero-sum credit into the recipient's own escrow and
        // refreshes their last_activity, same as any settlement credit.)
        let recipient_addr = nft::get_trustee_address(recipient_nft_id);
        assert!(escrow::is_registered(recipient_addr),
            error::not_found(E_NOT_REGISTERED));

        // Can't donate to yourself
        assert!(caller_addr != recipient_addr,
            error::invalid_argument(E_SELF_DONATE));

        // Debit from sender's escrow
        let meta_addr = get_metadata_address(symbol);
        let fa = escrow::debit_escrow(caller_addr, meta_addr, amount);

        // Credit to recipient's escrow
        escrow::credit_escrow(recipient_addr, meta_addr, fa);

        event::emit(DustDonated {
            from_address: caller_addr,
            to_nft_id: recipient_nft_id,
            token_metadata: meta_addr,
            amount,
            timestamp: timestamp::now_seconds(),
        });
    }

    // ================================================================
    // update_lock_config (admin only)
    // ================================================================

    public entry fun update_lock_config(
        admin: &signer,
        min_lock_duration_secs: u64,
        max_lock_duration_secs: u64,
    ) acquires LockConfig {
        let admin_addr = signer::address_of(admin);
        assert!(admin_addr == pool_config::get_admin(),
            error::permission_denied(E_NOT_ADMIN));
        assert!(min_lock_duration_secs >= 1,
            error::invalid_argument(E_INVALID_LOCK_DURATION));
        assert!(max_lock_duration_secs >= min_lock_duration_secs,
            error::invalid_argument(E_INVALID_LOCK_DURATION));
        // H6: Exit-guarantee cap -- burns wait out live locks, so the max
        // lock duration bounds the worst-case exit delay. Frozen at keyburn.
        assert!(max_lock_duration_secs <= MAX_LOCK_DURATION_CAP_SECS,
            error::invalid_argument(E_LOCK_CAP_EXCEEDED));

        let config = borrow_global_mut<LockConfig>(@deadmkt);
        config.min_lock_duration_secs = min_lock_duration_secs;
        config.max_lock_duration_secs = max_lock_duration_secs;
    }

    // ================================================================
    // update_mint_config (admin only)
    //
    // Adjusts minting timing parameters. Deploy with production defaults,
    // then call this for testnet tuning (e.g. first_mint_hold = 0).
    // ================================================================

    public entry fun update_mint_config(
        admin: &signer,
        first_mint_hold_secs: u64,
        dvrf_timeout_blocks: u64,
        block_base_duration_secs: u64,
        rotation_hour_step: u64,
        dvrf_enabled: bool,
    ) acquires MintConfig {
        let admin_addr = signer::address_of(admin);
        assert!(admin_addr == pool_config::get_admin(),
            error::permission_denied(E_NOT_ADMIN));
        assert!(dvrf_timeout_blocks >= 1,
            error::invalid_argument(E_INVALID_LOCK_DURATION));
        assert!(block_base_duration_secs >= 1,
            error::invalid_argument(E_INVALID_LOCK_DURATION));
        assert!(rotation_hour_step >= 1,
            error::invalid_argument(E_INVALID_LOCK_DURATION));
        // H6: cross-module relational floor -- a living trustee can always
        // claim their first mint before becoming judgeable (H4's
        // pre-registration is_abandoned arm keys on created_at +
        // UNREGISTERED_GRACE). This update path is the only place that can
        // violate the relation; init_module asserts it for the defaults.
        assert!(first_mint_hold_secs <= nft::get_unregistered_grace_secs(),
            error::invalid_argument(E_HOLD_EXCEEDS_UNREGISTERED_GRACE));

        let config = borrow_global_mut<MintConfig>(@deadmkt);
        config.first_mint_hold_secs = first_mint_hold_secs;
        config.dvrf_timeout_blocks = dvrf_timeout_blocks;
        config.block_base_duration_secs = block_base_duration_secs;
        config.rotation_hour_step = rotation_hour_step;
        config.dvrf_enabled = dvrf_enabled;

        event::emit(MintConfigUpdated {
            updated_by: admin_addr,
            first_mint_hold_secs,
            dvrf_timeout_blocks,
            block_base_duration_secs,
            rotation_hour_step,
            dvrf_enabled,
            timestamp: timestamp::now_seconds(),
        });
    }

    // ================================================================
    // safe_deregister
    //
    // Wrapper around escrow::deregister_trader that enforces token-level
    // deregistration guards. Prevents stranded capital in
    // PendingMintEscrow or TokenVault.
    //
    // Node operators should call this instead of escrow::deregister_trader
    // directly. Direct calls to escrow skip these checks -- any loss
    // of pending mints or locked tokens falls on the caller.
    //
    // Guards (Gap H from state analysis):
    //   1. No unclaimed PendingMint
    //   2. Not the active DVRF trigger minter
    //   3. No active (unclaimed) token locks
    // ================================================================

    public entry fun safe_deregister(
        caller: &signer,
        nft_id: u64,
    ) acquires NftMintState, GlobalMintState, TokenVault {
        let trustee_addr = nft::get_trustee_address(nft_id);

        // H4: the shared pending-state trio (same gate as burn_trustee_nft).
        assert_no_pending_state(trustee_addr);

        // All clear -- delegate to escrow
        escrow::deregister_trader(caller, nft_id);
    }

    // ================================================================
    // H4: shared pending-state predicate
    //
    // ONE definition of "this member has unfinished token-layer state" --
    // pending mint, global dVRF trigger, or unclaimed locks (the exact
    // safe_deregister trio). Consumed by BOTH safe_deregister and
    // exits::burn_trustee_nft so the two paths cannot drift.
    // H7 lemma (b): after exits::resolve_inactive, has_pending_state is
    // false (modulo UNEXPIRED locks, which resolve waits out by design).
    // ================================================================

    #[view]
    public fun has_pending_state(addr: address): bool
        acquires NftMintState, GlobalMintState, TokenVault
    {
        has_pending_mint(addr) || is_dvrf_trigger(addr) || has_active_locks(addr)
    }

    /// Assert-flavored variant preserving the three distinct error codes.
    /// Guard 1: no unclaimed pending mint (E_HAS_PENDING_MINT).
    /// Guard 2: not the dVRF trigger minter (E_IS_DVRF_TRIGGER).
    /// Guard 3: no unclaimed locks in vault (E_HAS_ACTIVE_LOCKS).
    public fun assert_no_pending_state(addr: address)
        acquires NftMintState, GlobalMintState, TokenVault
    {
        assert!(!has_pending_mint(addr),
            error::invalid_state(E_HAS_PENDING_MINT));
        assert!(!is_dvrf_trigger(addr),
            error::invalid_state(E_IS_DVRF_TRIGGER));
        assert!(!has_active_locks(addr),
            error::invalid_state(E_HAS_ACTIVE_LOCKS));
    }

    // ================================================================
    // View functions
    // ================================================================

    #[view]
    public fun get_treasury_balance(): u64 acquires Treasury {
        let treasury = borrow_global<Treasury>(@deadmkt);
        coin::balance<SupraCoin>(treasury.addr)
    }

    #[view]
    public fun get_pending_escrow_balance(): u64 acquires PendingMintEscrow {
        let pe = borrow_global<PendingMintEscrow>(@deadmkt);
        coin::balance<SupraCoin>(pe.addr)
    }

    #[view]
    public fun get_mint_state(): (u8, u64, u64, u64, u64) acquires GlobalMintState {
        let gs = borrow_global<GlobalMintState>(@deadmkt);
        (gs.state, gs.current_period_end, gs.current_hold_duration,
         gs.block_end, gs.rotation_index)
    }

    #[view]
    public fun get_mint_config(): (u64, u64, u64, u64, bool) acquires MintConfig {
        let mc = borrow_global<MintConfig>(@deadmkt);
        (mc.first_mint_hold_secs, mc.dvrf_timeout_blocks,
         mc.block_base_duration_secs, mc.rotation_hour_step, mc.dvrf_enabled)
    }

    #[view]
    public fun get_circulating_supply(): (u64, u64, u64) acquires GlobalMintState {
        let gs = borrow_global<GlobalMintState>(@deadmkt);
        (gs.circulating_m, gs.circulating_k, gs.circulating_t)
    }

    #[view]
    public fun get_total_minted(): (u64, u64, u64) acquires GlobalMintState {
        let gs = borrow_global<GlobalMintState>(@deadmkt);
        (gs.total_minted_m, gs.total_minted_k, gs.total_minted_t)
    }

    #[view]
    public fun is_minting_open(): bool acquires GlobalMintState {
        let gs = borrow_global<GlobalMintState>(@deadmkt);
        gs.state == STATE_OPEN && timestamp::now_seconds() <= gs.current_period_end
    }

    #[view]
    public fun get_nft_mint_state(addr: address): (bool, bool) acquires NftMintState {
        if (!exists<NftMintState>(addr)) {
            return (false, false)
        };
        let nft_state = borrow_global<NftMintState>(addr);
        (nft_state.first_mint_completed, option::is_some(&nft_state.pending_mint))
    }

    #[view]
    public fun get_pending_mint(addr: address): Option<PendingMint> acquires NftMintState {
        if (!exists<NftMintState>(addr)) {
            return option::none()
        };
        let nft_state = borrow_global<NftMintState>(addr);
        nft_state.pending_mint
    }

    #[view]
    public fun get_vault_locks(addr: address): vector<TokenLock> acquires TokenVault {
        if (!exists<TokenVault>(addr)) {
            return vector::empty()
        };
        let vault = borrow_global<TokenVault>(addr);
        vault.locks
    }

    #[view]
    public fun get_metadata_address(symbol: u8): address acquires TokenCaps {
        assert!(symbol <= 2, error::invalid_argument(E_INVALID_SYMBOL));
        let caps = borrow_global<TokenCaps>(@deadmkt);
        if (symbol == SYMBOL_EMM) { caps.emm_metadata_addr }
        else if (symbol == SYMBOL_KAY) { caps.kay_metadata_addr }
        else { caps.tee_metadata_addr }
    }

    #[view]
    /// Returns all three token metadata addresses in one call.
    /// Saves three separate RPC calls during node bootstrap.
    public fun get_all_metadata_addresses(): (address, address, address) acquires TokenCaps {
        let caps = borrow_global<TokenCaps>(@deadmkt);
        (caps.emm_metadata_addr, caps.kay_metadata_addr, caps.tee_metadata_addr)
    }

    #[view]
    // Returns the FA balance for a given symbol at a given address.
    public fun get_token_balance(addr: address, symbol: u8): u64 acquires TokenCaps {
        assert!(symbol <= 2, error::invalid_argument(E_INVALID_SYMBOL));
        fa_balance(addr, symbol)
    }

    /// Returns true if the address has an unclaimed pending mint.
    public fun has_pending_mint(addr: address): bool acquires NftMintState {
        if (!exists<NftMintState>(addr)) {
            return false
        };
        let nft_state = borrow_global<NftMintState>(addr);
        option::is_some(&nft_state.pending_mint)
    }

    /// Returns true if the address is the current DVRF trigger minter.
    public fun is_dvrf_trigger(addr: address): bool acquires GlobalMintState {
        let gs = borrow_global<GlobalMintState>(@deadmkt);
        gs.state == STATE_DVRF_PENDING && gs.pending_trigger_address == addr
    }

    /// Returns true if the address has any unclaimed locks.
    public fun has_active_locks(addr: address): bool acquires TokenVault {
        if (!exists<TokenVault>(addr)) {
            return false
        };
        let vault = borrow_global<TokenVault>(addr);
        let i = 0;
        let len = vector::length(&vault.locks);
        while (i < len) {
            let lock = vector::borrow(&vault.locks, i);
            if (!lock.claimed) {
                return true
            };
            i = i + 1;
        };
        false
    }

    /// H5: true if the address has any unclaimed lock that is still LIVE
    /// (unexpired). These are the only locks that block a burn -- the F4
    /// wait-out; expired entries are drained by the conversion.
    public fun has_unexpired_locks(addr: address): bool acquires TokenVault {
        if (!exists<TokenVault>(addr)) {
            return false
        };
        let now = timestamp::now_seconds();
        let vault = borrow_global<TokenVault>(addr);
        let i = 0;
        let len = vector::length(&vault.locks);
        while (i < len) {
            let lock = vector::borrow(&vault.locks, i);
            if (!lock.claimed && now < lock.minimum_unlock_at) {
                return true
            };
            i = i + 1;
        };
        false
    }

    /// H4: true if the address has any unclaimed lock whose expiry has
    /// passed (same comparator as unlock_to_escrow: claimable AT the
    /// boundary). These are the locks resolve_inactive may clear; unexpired
    /// locks are waited out.
    public fun has_expired_unclaimed_locks(addr: address): bool acquires TokenVault {
        if (!exists<TokenVault>(addr)) {
            return false
        };
        let now = timestamp::now_seconds();
        let vault = borrow_global<TokenVault>(addr);
        let i = 0;
        let len = vector::length(&vault.locks);
        while (i < len) {
            let lock = vector::borrow(&vault.locks, i);
            if (!lock.claimed && now >= lock.minimum_unlock_at) {
                return true
            };
            i = i + 1;
        };
        false
    }

    // ================================================================
    // Test-only functions
    // ================================================================

    #[test_only]
    public fun init_for_test(deployer: &signer) {
        init_module(deployer);
    }

    #[test_only]
    public fun simulate_dvrf_callback_for_test(
        roll: u64,
    ) acquires GlobalMintState, NftMintState, PendingMintEscrow, MintConfig {
        process_roll(roll);
    }

    // Test helper: poke a PendingMint into NftMintState at the trustee's
    // address without staging Treasury / PendingMintEscrow / dVRF state.
    // Used by exits_tests to exercise the pending-state gate on
    // burn_trustee_nft and the H4 resolve path.
    #[test_only]
    public fun set_pending_mint_for_test(
        trustee: &signer,
        m_amount: u64,
        k_amount: u64,
        t_amount: u64,
        supra_cost: u64,
        claimable_at: u64,
    ) acquires NftMintState {
        let addr = signer::address_of(trustee);
        let pm = PendingMint { m_amount, k_amount, t_amount, supra_cost, claimable_at };
        if (!exists<NftMintState>(addr)) {
            move_to(trustee, NftMintState {
                first_mint_completed: false,
                pending_mint: option::some(pm),
            });
        } else {
            let st = borrow_global_mut<NftMintState>(addr);
            st.pending_mint = option::some(pm);
        };
    }

    // Test helper: clear PendingMint from NftMintState. Mirror of the
    // above; used by tests that want to exercise the post-resolve path.
    #[test_only]
    public fun clear_pending_mint_for_test(addr: address) acquires NftMintState {
        if (exists<NftMintState>(addr)) {
            let st = borrow_global_mut<NftMintState>(addr);
            st.pending_mint = option::none();
        };
    }

    // Test helper: the PendingMintEscrow resource-account address, so H4
    // resolve tests can fund it to back a poked PendingMint.
    #[test_only]
    public fun get_pending_escrow_addr(): address acquires PendingMintEscrow {
        borrow_global<PendingMintEscrow>(@deadmkt).addr
    }

    // Test helper: stage the address as the global dVRF trigger (H4 tests:
    // burn-while-trigger aborts; resolve_inactive clears the trigger).
    // pending_since is set to the CURRENT block, so tests exercise the
    // timeout bound by advancing blocks (or lowering dvrf_timeout_blocks).
    #[test_only]
    public fun set_dvrf_trigger_for_test(addr: address, supra_committed: u64)
        acquires GlobalMintState
    {
        let gs = borrow_global_mut<GlobalMintState>(@deadmkt);
        gs.state = STATE_DVRF_PENDING;
        gs.pending_trigger_address = addr;
        gs.pending_trigger_supra = supra_committed;
        gs.pending_since = block::get_current_block_height();
    }

    // Test helper: does an NftMintState resource exist at addr (H4: asserts
    // destroy_mint_state_for_exit actually removed it).
    #[test_only]
    public fun mint_state_exists_for_test(addr: address): bool {
        exists<NftMintState>(addr)
    }

    // H5 test helper: does a TokenVault still exist at addr (lemma-e
    // assertions: after burn, no member-keyed resource).
    #[test_only]
    public fun token_vault_exists_for_test(addr: address): bool {
        exists<TokenVault>(addr)
    }
}
