/// DeadMKT Escrow -- Per-trustee token custody
///
/// Single resource account (EscrowVault) holds ALL FA tokens.
/// Per-trustee Escrow.balances are accounting ledgers -- no FA movement
/// on transfer_between (settlement path). This keeps settlement fast
/// and parallelizable.
///
/// Funds only flow to the beneficiary. Trustees deposit and trade.
/// Beneficiaries withdraw (rushed or holding period -> claim_all).
///
/// FRIENDS: deadmkt::settlement (calls transfer_between)
/// CALLS:   deadmkt::pool_config (record_heartbeat, remove_heartbeat)
///          deadmkt::nft (record_registration + record_deregistration -- friend)
/// READS:   deadmkt::nft (is_trustee, get_trustee_address, get_beneficiary)
///          pool_config (is_blocked, is_enforcement_active -- R50/R52)
///
/// IMPORT PATHS: Adjust per VERIFIED_IMPORTS.md after Build 1A.
module deadmkt::escrow {

    // ================================================================
    // Imports
    // ================================================================

    use std::signer;
    use std::vector;
    use std::error;
    use std::option::{Self, Option};

    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::timestamp;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::fungible_asset::{Self, Metadata, FungibleAsset};
    use supra_framework::primary_fungible_store;

    use aptos_std::table::{Self, Table};

    use deadmkt::nft;
    use deadmkt::pool_config;

    // ================================================================
    // Friends
    // ================================================================

    friend deadmkt::settlement;
    friend deadmkt::tokens;

    // ================================================================
    // Error codes
    // ================================================================

    const E_NOT_TRUSTEE: u64 = 1;
    const E_NFT_MISMATCH: u64 = 2;
    const E_ALREADY_REGISTERED: u64 = 3;
    const E_NOT_REGISTERED: u64 = 4;
    const E_NOT_BENEFICIARY: u64 = 5;
    const E_NOT_ACTIVE: u64 = 6;
    const E_ESCROW_NOT_EMPTY: u64 = 7;
    const E_PENDING_WITHDRAWAL: u64 = 8;
    const E_ZERO_AMOUNT: u64 = 9;
    const E_INSUFFICIENT_BALANCE: u64 = 10;
    const E_RUSHED_NOT_ENABLED: u64 = 11;
    const E_WITHDRAWAL_ALREADY_PENDING: u64 = 12;
    const E_HOLDING_PERIOD_ACTIVE: u64 = 13;
    const E_NO_PENDING_WITHDRAWAL: u64 = 14;
    const E_NO_HOLDING_PERIOD: u64 = 15;
    const E_ALREADY_EXPIRED: u64 = 16;
    const E_HOLDING_PERIOD_NOT_EXPIRED: u64 = 17;
    const E_INVALID_HOLDING_PERIOD: u64 = 18;
    const E_GRACE_NOT_MET: u64 = 19;
    const E_BLOCKED_GRACE_PERIOD: u64 = 20;     // R52: withdrawals frozen during enforcement grace
    const E_NFT_BLOCKED: u64 = 21;              // R50: NFT in BlockedRegistry -- register/deposit rejected
    const E_INSUFFICIENT_ESCROW: u64 = 22;      // heartbeat requires at least 1 token in escrow
    const E_INSUFFICIENT_TRIPLE_BALANCE: u64 = 23; // sweep: not enough of every token
    const E_ALREADY_ACTIVE: u64 = 24;           // reactivate: node is not inactive
    const E_HOLDING_EXPIRED: u64 = 25;          // reactivate: wind-down holding period ended -- must withdraw

    // ================================================================
    // Constants
    // ================================================================

    const ESCROW_VAULT_SEED: vector<u8> = b"deadmkt_escrow_vault";
    const SECONDS_PER_DAY: u64 = 86400;

    /// Holding period trigger values
    const TRIGGER_NONE: u8 = 0;
    const TRIGGER_MANUAL: u8 = 1;
    const TRIGGER_INACTIVITY: u8 = 2;

    /// Grace window beyond the inactivity expiry within which a trustee
    /// can still call reactivate() to restore the node. Past this window,
    /// the only recovery path is request_mint + claim_mint (dVRF hold).
    const REACTIVATE_GRACE_SECS: u64 = 2 * 86400; // 2 days

    // ================================================================
    // Resources -- module level (stored at @deadmkt)
    // ================================================================

    /// Single vault holding ALL escrowed FA tokens.
    /// No private key -- only module code moves funds.
    struct EscrowVault has key {
        signer_cap: SignerCapability,
        vault_address: address,
    }

    /// Tracks which token metadata addresses have been seen,
    /// so claim_all can iterate over all possible tokens.
    struct TokenRegistry has key {
        tokens: vector<address>,
    }

    // ================================================================
    // Resources -- per-trustee (stored at trustee's address)
    // ================================================================

    /// Per-trustee accounting ledger. Balances are bookkeeping --
    /// actual tokens live in EscrowVault resource account.
    struct Escrow has key {
        nft_id: u64,
        balances: Table<address, u64>,   // token_metadata_addr -> amount
        known_tokens: vector<address>,   // tracks which tokens this escrow has seen
        last_activity_at: u64,
    }

    /// Withdrawal configuration set at registration time.
    struct WithdrawalConfig has key {
        nft_id: u64,
        holding_period_days: u64,
        rushed_withdrawal_enabled: bool,
        holding_period_started: bool,
        holding_period_start_time: u64,
        holding_period_trigger: u8,
        pending_rushed: Option<RushedWithdrawal>,
    }

    /// Pending rushed withdrawal request.
    /// DMKT9: Simplified -- no token/amount fields. Amount is determined
    /// at execution time as min(all three token balances).
    struct RushedWithdrawal has store, drop, copy {
        executable_after_batch: u64,
        requested_at: u64,
    }

    // ================================================================
    // Events
    // ================================================================

    #[event]
    struct TraderRegistered has drop, store {
        nft_id: u64,
        trustee: address,
        holding_period_days: u64,
        rushed_withdrawal_enabled: bool,
        timestamp: u64,
    }

    #[event]
    struct TraderDeregistered has drop, store {
        nft_id: u64,
        trustee: address,
        beneficiary: address,
        timestamp: u64,
    }

    #[event]
    struct Reactivated has drop, store {
        nft_id: u64,
        trustee: address,
        timestamp: u64,
    }

    #[event]
    struct Deposited has drop, store {
        nft_id: u64,
        token: address,
        amount: u64,
        trustee: address,
        timestamp: u64,
    }


    #[event]
    /// DMKT9: No token/amount -- rushed withdrawal is now for all triples.
    struct WithdrawalRequested has drop, store {
        nft_id: u64,
        executable_after_batch: u64,
    }

    #[event]
    struct WithdrawalCancelled has drop, store {
        nft_id: u64,
    }

    #[event]
    /// DMKT9: Amount per token (equal triples), tokens_withdrawn lists addresses.
    struct WithdrawalExecuted has drop, store {
        nft_id: u64,
        amount_per_token: u64,
        tokens_withdrawn: vector<address>,
        beneficiary: address,
    }

    #[event]
    struct HoldingPeriodStarted has drop, store {
        nft_id: u64,
        expires_at: u64,
    }

    #[event]
    struct HoldingPeriodCancelled has drop, store {
        nft_id: u64,
    }

    struct ClaimEntry has store, drop, copy {
        token: address,
        amount: u64,
    }

    #[event]
    struct ClaimExecuted has drop, store {
        nft_id: u64,
        claims: vector<ClaimEntry>,
        beneficiary: address,
    }

    #[event]
    struct SettlementTransfer has drop, store {
        from_nft_id: u64,
        to_nft_id: u64,
        token: address,
        amount: u64,
        timestamp: u64,
    }

    #[event]
    struct ProfitSweep has drop, store {
        nft_id: u64,
        burn_amount_per_token: u64,
        tokens_swept: vector<address>,
        trustee: address,
        timestamp: u64,
    }

    // ================================================================
    // init_module
    // ================================================================

    fun init_module(deployer: &signer) {
        let (vault_signer, signer_cap) = account::create_resource_account(deployer, ESCROW_VAULT_SEED);
        let vault_address = signer::address_of(&vault_signer);

        move_to(deployer, EscrowVault {
            signer_cap,
            vault_address,
        });

        move_to(deployer, TokenRegistry {
            tokens: vector::empty(),
        });
    }

    // ================================================================
    // Internal helpers
    // ================================================================

    /// Resolve nft_id -> trustee address.
    fun get_trustee_addr(nft_id: u64): address {
        nft::get_trustee_address(nft_id)
    }

    /// Check if an escrow is active (not expired by holding period or inactivity).
    fun check_active(trustee_addr: address): bool acquires Escrow, WithdrawalConfig {
        if (!exists<Escrow>(trustee_addr) || !exists<WithdrawalConfig>(trustee_addr)) {
            return false
        };

        let config = borrow_global<WithdrawalConfig>(trustee_addr);
        let escrow = borrow_global<Escrow>(trustee_addr);
        let now = timestamp::now_seconds();
        let expiry_seconds = config.holding_period_days * SECONDS_PER_DAY;

        // Check 1: Manual holding period started AND expired -> inactive (non-recoverable)
        if (config.holding_period_started) {
            if (now >= config.holding_period_start_time + expiry_seconds) {
                return false
            };
        };

        // Check 2: Inactivity -> inactive (recoverable by any trustee action)
        if (now > escrow.last_activity_at + expiry_seconds) {
            return false
        };

        true
    }

    /// Register a token in the global registry if not already present.
    fun register_token(token_metadata: address) acquires TokenRegistry {
        let registry = borrow_global_mut<TokenRegistry>(@deadmkt);
        if (!vector::contains(&registry.tokens, &token_metadata)) {
            vector::push_back(&mut registry.tokens, token_metadata);
        };
    }

    /// Get or create a balance entry for a token in an escrow.
    fun ensure_balance_entry(escrow: &mut Escrow, token_metadata: address) {
        if (!table::contains(&escrow.balances, token_metadata)) {
            table::add(&mut escrow.balances, token_metadata, 0);
            if (!vector::contains(&escrow.known_tokens, &token_metadata)) {
                vector::push_back(&mut escrow.known_tokens, token_metadata);
            };
        };
    }

    // ================================================================
    // Entry: Registration
    // ================================================================

    /// Register a trustee for trading. Creates Escrow + WithdrawalConfig.
    /// Must own a TrusteeNFT with matching nft_id.
    public entry fun register_trader(
        trustee: &signer,
        nft_id: u64,
        holding_period_days: u64,
        rushed_withdrawal_enabled: bool,
    ) acquires Escrow {
        let trustee_addr = signer::address_of(trustee);
        let now = timestamp::now_seconds();

        // Validation
        assert!(nft::is_trustee(trustee_addr), error::permission_denied(E_NOT_TRUSTEE));
        assert!(
            nft::get_trustee_address(nft_id) == trustee_addr,
            error::invalid_argument(E_NFT_MISMATCH)
        );
        // R50: Blocked NFTs cannot re-register
        assert!(!pool_config::is_blocked(nft_id), error::permission_denied(E_NFT_BLOCKED));
        // WithdrawalConfig is the authority for "is registered"
        assert!(!exists<WithdrawalConfig>(trustee_addr), error::already_exists(E_ALREADY_REGISTERED));
        assert!(
            holding_period_days >= 1 && holding_period_days <= 367,
            error::invalid_argument(E_INVALID_HOLDING_PERIOD)
        );

        // Create or reset Escrow (may exist as ghost from prior deregistration)
        if (exists<Escrow>(trustee_addr)) {
            let escrow = borrow_global_mut<Escrow>(trustee_addr);
            escrow.nft_id = nft_id;
            escrow.last_activity_at = now;
            // balances and known_tokens kept -- all zero from deregister validation
        } else {
            move_to(trustee, Escrow {
                nft_id,
                balances: table::new(),
                known_tokens: vector::empty(),
                last_activity_at: now,
            });
        };

        // Create withdrawal config (always fresh -- destroyed on deregister)
        move_to(trustee, WithdrawalConfig {
            nft_id,
            holding_period_days,
            rushed_withdrawal_enabled,
            holding_period_started: false,
            holding_period_start_time: 0,
            holding_period_trigger: TRIGGER_NONE,
            pending_rushed: option::none(),
        });

        // NOTE: Does NOT call record_heartbeat or increment_live_nft_count.
        // Node is not counted in pool sizing until its first heartbeat
        // (which requires escrowed capital). See HEARTBEAT_SCOPE.md.

        // R58: Record active escrow in NFT registry (burn_pair guard)
        nft::record_registration(nft_id);

        event::emit(TraderRegistered {
            nft_id,
            trustee: trustee_addr,
            holding_period_days,
            rushed_withdrawal_enabled,
            timestamp: now,
        });
    }

    /// Deregister a trader. All balances must be zero. Called by beneficiary.
    /// Must be done BEFORE nft::burn_pair() to prevent fund lockup.
    public entry fun deregister_trader(
        beneficiary: &signer,
        nft_id: u64,
    ) acquires Escrow, WithdrawalConfig {
        let beneficiary_addr = signer::address_of(beneficiary);
        let now = timestamp::now_seconds();

        // Verify caller is beneficiary
        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);

        // Check escrow is empty
        let escrow = borrow_global<Escrow>(trustee_addr);
        let i = 0;
        let len = vector::length(&escrow.known_tokens);
        while (i < len) {
            let token = *vector::borrow(&escrow.known_tokens, i);
            if (table::contains(&escrow.balances, token)) {
                let bal = *table::borrow(&escrow.balances, token);
                assert!(bal == 0, error::invalid_state(E_ESCROW_NOT_EMPTY));
            };
            i = i + 1;
        };

        // Check no pending rushed withdrawal
        let config = borrow_global<WithdrawalConfig>(trustee_addr);
        assert!(
            option::is_none(&config.pending_rushed),
            error::invalid_state(E_PENDING_WITHDRAWAL)
        );

        // Supra's Table has no drop/destroy. Leave Escrow in place with zero
        // balances. WithdrawalConfig destruction marks deregistration.
        // is_registered() checks exists<WithdrawalConfig> as the authority.

        let WithdrawalConfig {
            nft_id: _,
            holding_period_days: _,
            rushed_withdrawal_enabled: _,
            holding_period_started: _,
            holding_period_start_time: _,
            holding_period_trigger: _,
            pending_rushed: _,
        } = move_from<WithdrawalConfig>(trustee_addr);

        // Remove heartbeat entry and decrement live count (if still in registry).
        // If already reaped by sweep, this is a no-op -- no double decrement.
        pool_config::remove_heartbeat(nft_id);

        // R51: Record deregistration timestamp for burn cooldown enforcement
        nft::record_deregistration(nft_id);

        event::emit(TraderDeregistered {
            nft_id,
            trustee: trustee_addr,
            beneficiary: beneficiary_addr,
            timestamp: now,
        });
    }

    // ================================================================
    // Entry: Deposit
    // ================================================================

    /// Deposit FA tokens into escrow. Actual tokens move to vault resource account.
    /// Escrow balance is updated as bookkeeping.
    public entry fun deposit(
        trustee: &signer,
        token_metadata: address,
        amount: u64,
    ) acquires EscrowVault, Escrow, TokenRegistry {
        let trustee_addr = signer::address_of(trustee);
        let now = timestamp::now_seconds();

        assert!(nft::is_trustee(trustee_addr), error::permission_denied(E_NOT_TRUSTEE));
        assert!(exists<WithdrawalConfig>(trustee_addr), error::not_found(E_NOT_REGISTERED));
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        // R50: Blocked NFTs cannot receive new deposits
        {
            let escrow_ref = borrow_global<Escrow>(trustee_addr);
            assert!(!pool_config::is_blocked(escrow_ref.nft_id), error::permission_denied(E_NFT_BLOCKED));
        };

        let vault = borrow_global<EscrowVault>(@deadmkt);
        let metadata_obj = object::address_to_object<Metadata>(token_metadata);

        // Transfer actual FA tokens: trustee -> vault
        primary_fungible_store::transfer(trustee, metadata_obj, vault.vault_address, amount);

        // Update ledger
        let escrow = borrow_global_mut<Escrow>(trustee_addr);
        ensure_balance_entry(escrow, token_metadata);
        let current = table::borrow_mut(&mut escrow.balances, token_metadata);
        *current = *current + amount;

        // Update activity (reactivates if was inactive due to inactivity timer)
        escrow.last_activity_at = now;

        // Register token globally
        register_token(token_metadata);

        let nft_id = escrow.nft_id;

        event::emit(Deposited {
            nft_id,
            token: token_metadata,
            amount,
            trustee: trustee_addr,
            timestamp: now,
        });
    }

    // ================================================================
    // Entry: Rushed withdrawal (beneficiary-initiated)
    // ================================================================

    /// Request a rushed withdrawal. Grace period (in batches) must pass
    /// before execute. Trustee can move funds during grace period.
    /// MUTUAL EXCLUSION: Cannot start if holding period is active.
    /// DMKT9: Request rushed withdrawal. No token/amount params -- just starts
    /// the grace clock. Amount is determined at execution time as min balance
    /// across all known tokens (equal triples).
    public entry fun request_rushed_withdrawal(
        beneficiary: &signer,
        nft_id: u64,
    ) acquires WithdrawalConfig {
        let beneficiary_addr = signer::address_of(beneficiary);
        let now = timestamp::now_seconds();

        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);
        let config = borrow_global_mut<WithdrawalConfig>(trustee_addr);

        assert!(config.rushed_withdrawal_enabled, error::invalid_state(E_RUSHED_NOT_ENABLED));
        assert!(
            option::is_none(&config.pending_rushed),
            error::already_exists(E_WITHDRAWAL_ALREADY_PENDING)
        );
        // Mutual exclusion with holding period
        assert!(!config.holding_period_started, error::invalid_state(E_HOLDING_PERIOD_ACTIVE));

        let current_batch = pool_config::get_current_batch_id();
        let grace = pool_config::get_rushed_grace_batches();
        let executable_after = current_batch + grace;

        config.pending_rushed = option::some(RushedWithdrawal {
            executable_after_batch: executable_after,
            requested_at: now,
        });

        event::emit(WithdrawalRequested {
            nft_id,
            executable_after_batch: executable_after,
        });
    }

    /// Execute a rushed withdrawal after grace period expires.
    /// Transfers min(requested, available) to beneficiary.
    /// DMKT9: Execute rushed withdrawal as equal triples.
    /// Withdraws min(all token balances) of each token to beneficiary wallet.
    /// Amount determined at execution time -- may differ from request time
    /// if trustee moved funds during grace period.
    public fun execute_rushed_withdrawal(
        beneficiary: &signer,
        nft_id: u64,
    ) acquires EscrowVault, Escrow, WithdrawalConfig {
        let beneficiary_addr = signer::address_of(beneficiary);

        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);
        let config = borrow_global_mut<WithdrawalConfig>(trustee_addr);

        assert!(
            option::is_some(&config.pending_rushed),
            error::not_found(E_NO_PENDING_WITHDRAWAL)
        );

        let rushed = *option::borrow(&config.pending_rushed);
        let current_batch = pool_config::get_current_batch_id();
        assert!(
            current_batch >= rushed.executable_after_batch,
            error::permission_denied(E_GRACE_NOT_MET)
        );

        // R52: Grace period freeze -- if blocked but enforcement not yet active,
        // cannot execute withdrawal (escrow stays funded for in-flight settlements)
        {
            let escrow_ref = borrow_global<Escrow>(trustee_addr);
            if (pool_config::is_blocked(escrow_ref.nft_id)) {
                assert!(
                    pool_config::is_enforcement_active(escrow_ref.nft_id),
                    error::permission_denied(E_BLOCKED_GRACE_PERIOD)
                );
            };
        };

        // Compute min balance across all known tokens (equal triples)
        let escrow = borrow_global_mut<Escrow>(trustee_addr);
        let len = vector::length(&escrow.known_tokens);
        let min_balance = 0xFFFFFFFFFFFFFFFF; // u64::MAX
        let i = 0;
        while (i < len) {
            let token_addr = *vector::borrow(&escrow.known_tokens, i);
            let bal = if (table::contains(&escrow.balances, token_addr)) {
                *table::borrow(&escrow.balances, token_addr)
            } else {
                0
            };
            if (bal < min_balance) { min_balance = bal; };
            i = i + 1;
        };
        // If no known tokens, min_balance stays at MAX -- set to 0
        if (len == 0) { min_balance = 0; };

        let actual_amount = min_balance;

        // Transfer equal amount of each token to beneficiary
        let tokens_withdrawn = vector::empty<address>();
        if (actual_amount > 0) {
            let vault = borrow_global<EscrowVault>(@deadmkt);
            let vault_signer = account::create_signer_with_capability(&vault.signer_cap);

            let i = 0;
            while (i < len) {
                let token_addr = *vector::borrow(&escrow.known_tokens, i);
                let balance = table::borrow_mut(&mut escrow.balances, token_addr);
                *balance = *balance - actual_amount;

                let metadata_obj = object::address_to_object<Metadata>(token_addr);
                primary_fungible_store::transfer(&vault_signer, metadata_obj, beneficiary_addr, actual_amount);
                vector::push_back(&mut tokens_withdrawn, token_addr);
                i = i + 1;
            };
        };

        // Clear pending -- does NOT update last_activity_at (beneficiary action)
        config.pending_rushed = option::none();

        event::emit(WithdrawalExecuted {
            nft_id,
            amount_per_token: actual_amount,
            tokens_withdrawn,
            beneficiary: beneficiary_addr,
        });
    }

    /// Cancel a pending rushed withdrawal.
    public entry fun cancel_rushed_withdrawal(
        beneficiary: &signer,
        nft_id: u64,
    ) acquires WithdrawalConfig {
        let beneficiary_addr = signer::address_of(beneficiary);

        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);
        let config = borrow_global_mut<WithdrawalConfig>(trustee_addr);

        assert!(
            option::is_some(&config.pending_rushed),
            error::not_found(E_NO_PENDING_WITHDRAWAL)
        );

        config.pending_rushed = option::none();

        event::emit(WithdrawalCancelled { nft_id });
    }

    // ================================================================
    // Entry: Holding period (beneficiary-initiated)
    // ================================================================

    /// Start a holding period. After expiry, beneficiary can claim_all.
    /// MUTUAL EXCLUSION: Cannot start if rushed withdrawal is pending.
    public entry fun start_holding_period(
        beneficiary: &signer,
        nft_id: u64,
    ) acquires WithdrawalConfig {
        let beneficiary_addr = signer::address_of(beneficiary);
        let now = timestamp::now_seconds();

        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);
        let config = borrow_global_mut<WithdrawalConfig>(trustee_addr);

        assert!(!config.holding_period_started, error::invalid_state(E_HOLDING_PERIOD_ACTIVE));
        // Mutual exclusion with rushed
        assert!(
            option::is_none(&config.pending_rushed),
            error::invalid_state(E_PENDING_WITHDRAWAL)
        );

        config.holding_period_started = true;
        config.holding_period_start_time = now;
        config.holding_period_trigger = TRIGGER_MANUAL;

        let expires_at = now + config.holding_period_days * SECONDS_PER_DAY;
        event::emit(HoldingPeriodStarted { nft_id, expires_at });
    }

    /// Cancel an active holding period. Must not already be expired.
    public entry fun cancel_holding_period(
        beneficiary: &signer,
        nft_id: u64,
    ) acquires WithdrawalConfig {
        let beneficiary_addr = signer::address_of(beneficiary);
        let now = timestamp::now_seconds();

        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);
        let config = borrow_global_mut<WithdrawalConfig>(trustee_addr);

        assert!(config.holding_period_started, error::invalid_state(E_NO_HOLDING_PERIOD));

        // Can't cancel after expiry
        let expires_at = config.holding_period_start_time + config.holding_period_days * SECONDS_PER_DAY;
        assert!(now < expires_at, error::invalid_state(E_ALREADY_EXPIRED));

        config.holding_period_started = false;
        config.holding_period_trigger = TRIGGER_NONE;

        event::emit(HoldingPeriodCancelled { nft_id });
    }

    // ================================================================
    // Entry: claim_all (beneficiary-initiated, holding period expired)
    // ================================================================

    /// Claim ALL tokens from escrow after holding period expires.
    /// Holding period can expire via:
    ///   a) Manual trigger: beneficiary called start_holding_period and it expired
    ///   b) Inactivity: trustee inactive for > holding_period_days
    ///
    /// All tokens transferred in one tx. Config resets ONCE at the end.
    /// (Previous per-token design had MONEY_PATH_AUDIT 5B bug -- config
    /// reset after first token blocked subsequent claims.)
    public fun claim_all(
        beneficiary: &signer,
        nft_id: u64,
    ) acquires EscrowVault, Escrow, WithdrawalConfig {
        let beneficiary_addr = signer::address_of(beneficiary);
        let now = timestamp::now_seconds();

        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);

        // R52: Grace period freeze -- if blocked but enforcement not yet active,
        // cannot claim (escrow stays funded for in-flight settlements)
        {
            let escrow_ref = borrow_global<Escrow>(trustee_addr);
            if (pool_config::is_blocked(escrow_ref.nft_id)) {
                assert!(
                    pool_config::is_enforcement_active(escrow_ref.nft_id),
                    error::permission_denied(E_BLOCKED_GRACE_PERIOD)
                );
            };
        };

        let config = borrow_global_mut<WithdrawalConfig>(trustee_addr);
        let escrow = borrow_global_mut<Escrow>(trustee_addr);
        let expiry_seconds = config.holding_period_days * SECONDS_PER_DAY;

        // Check if holding period has expired via either path
        let expired = false;

        // Path A: Manual holding period
        if (config.holding_period_started) {
            if (now >= config.holding_period_start_time + expiry_seconds) {
                expired = true;
            };
        };

        // Path B: Inactivity
        if (!expired) {
            if (now > escrow.last_activity_at + expiry_seconds) {
                expired = true;
            };
        };

        assert!(expired, error::permission_denied(E_HOLDING_PERIOD_NOT_EXPIRED));

        // Transfer ALL tokens with non-zero balance
        let vault = borrow_global<EscrowVault>(@deadmkt);
        let vault_signer = account::create_signer_with_capability(&vault.signer_cap);

        let claims = vector::empty<ClaimEntry>();
        let i = 0;
        let len = vector::length(&escrow.known_tokens);

        while (i < len) {
            let token_addr = *vector::borrow(&escrow.known_tokens, i);
            if (table::contains(&escrow.balances, token_addr)) {
                let balance = table::borrow_mut(&mut escrow.balances, token_addr);
                if (*balance > 0) {
                    let amount = *balance;
                    *balance = 0;

                    let metadata_obj = object::address_to_object<Metadata>(token_addr);
                    primary_fungible_store::transfer(&vault_signer, metadata_obj, beneficiary_addr, amount);

                    vector::push_back(&mut claims, ClaimEntry {
                        token: token_addr,
                        amount,
                    });
                };
            };
            i = i + 1;
        };

        // Reset config ONCE after all transfers (MONEY_PATH_AUDIT 5B fix)
        config.holding_period_started = false;
        config.holding_period_trigger = TRIGGER_NONE;
        config.pending_rushed = option::none();

        // Does NOT update last_activity_at (beneficiary action)

        event::emit(ClaimExecuted {
            nft_id,
            claims,
            beneficiary: beneficiary_addr,
        });
    }

    /// Authorize a beneficiary claim_all and return the max burnable triple amount.
    /// Does all authorization checks (holding period, grace period, R52 freeze).
    /// Does NOT transfer tokens -- caller uses debit_escrow for the actual withdrawal.
    /// Resets withdrawal config after authorization.
    public(friend) fun authorize_claim_all(
        beneficiary_addr: address,
        nft_id: u64,
    ): (address, u64) acquires Escrow, WithdrawalConfig {
        let now = timestamp::now_seconds();

        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);

        // R52: Grace period freeze
        {
            let escrow_ref = borrow_global<Escrow>(trustee_addr);
            if (pool_config::is_blocked(escrow_ref.nft_id)) {
                assert!(
                    pool_config::is_enforcement_active(escrow_ref.nft_id),
                    error::permission_denied(E_BLOCKED_GRACE_PERIOD)
                );
            };
        };

        let config = borrow_global_mut<WithdrawalConfig>(trustee_addr);
        let escrow = borrow_global<Escrow>(trustee_addr);
        let expiry_seconds = config.holding_period_days * SECONDS_PER_DAY;

        // Check holding period expired via either path
        let expired = false;
        if (config.holding_period_started) {
            if (now >= config.holding_period_start_time + expiry_seconds) {
                expired = true;
            };
        };
        if (!expired) {
            if (now > escrow.last_activity_at + expiry_seconds) {
                expired = true;
            };
        };
        assert!(expired, error::permission_denied(E_HOLDING_PERIOD_NOT_EXPIRED));

        // Compute min balance across all known tokens (max burnable triples)
        let len = vector::length(&escrow.known_tokens);
        let min_balance: u64 = 0xFFFFFFFFFFFFFFFF;
        let i = 0;
        while (i < len) {
            let token_addr = *vector::borrow(&escrow.known_tokens, i);
            let bal = if (table::contains(&escrow.balances, token_addr)) {
                *table::borrow(&escrow.balances, token_addr)
            } else { 0 };
            if (bal < min_balance) { min_balance = bal; };
            i = i + 1;
        };
        if (len == 0) { min_balance = 0; };

        // Reset config
        config.holding_period_started = false;
        config.holding_period_trigger = TRIGGER_NONE;
        config.pending_rushed = option::none();

        (trustee_addr, min_balance)
    }

    /// Authorize a rushed withdrawal and return the max burnable triple amount.
    /// Does all authorization checks (grace period, R52 freeze, pending state).
    /// Does NOT transfer tokens -- caller uses debit_escrow.
    /// Clears pending rushed withdrawal after authorization.
    public(friend) fun authorize_rushed_withdrawal(
        beneficiary_addr: address,
        nft_id: u64,
    ): (address, u64) acquires Escrow, WithdrawalConfig {
        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        let trustee_addr = get_trustee_addr(nft_id);
        let config = borrow_global_mut<WithdrawalConfig>(trustee_addr);

        assert!(
            option::is_some(&config.pending_rushed),
            error::not_found(E_NO_PENDING_WITHDRAWAL)
        );

        let rushed = *option::borrow(&config.pending_rushed);
        let current_batch = pool_config::get_current_batch_id();
        assert!(
            current_batch >= rushed.executable_after_batch,
            error::permission_denied(E_GRACE_NOT_MET)
        );

        // R52: Grace period freeze
        {
            let escrow_ref = borrow_global<Escrow>(trustee_addr);
            if (pool_config::is_blocked(escrow_ref.nft_id)) {
                assert!(
                    pool_config::is_enforcement_active(escrow_ref.nft_id),
                    error::permission_denied(E_BLOCKED_GRACE_PERIOD)
                );
            };
        };

        // Compute min balance (equal triples)
        let escrow = borrow_global<Escrow>(trustee_addr);
        let len = vector::length(&escrow.known_tokens);
        let min_balance: u64 = 0xFFFFFFFFFFFFFFFF;
        let i = 0;
        while (i < len) {
            let token_addr = *vector::borrow(&escrow.known_tokens, i);
            let bal = if (table::contains(&escrow.balances, token_addr)) {
                *table::borrow(&escrow.balances, token_addr)
            } else { 0 };
            if (bal < min_balance) { min_balance = bal; };
            i = i + 1;
        };
        if (len == 0) { min_balance = 0; };

        // Clear pending
        config.pending_rushed = option::none();

        (trustee_addr, min_balance)
    }

    // ================================================================
    // Friend: transfer_between (settlement path)
    // ================================================================

    /// Ledger-only transfer between two escrow accounts.
    /// NO FA token movement -- tokens stay in EscrowVault.
    /// This is why settlement is fast and parallelizable.
    ///
    /// Called by settlement::settle_match() after signature verification.
    public(friend) fun transfer_between(
        from_nft_id: u64,
        to_nft_id: u64,
        token_metadata: address,
        amount: u64,
    ) acquires Escrow {
        let now = timestamp::now_seconds();

        let from_addr = get_trustee_addr(from_nft_id);
        let to_addr = get_trustee_addr(to_nft_id);

        // Debit from_escrow
        let from_escrow = borrow_global_mut<Escrow>(from_addr);
        assert!(
            table::contains(&from_escrow.balances, token_metadata),
            error::not_found(E_INSUFFICIENT_BALANCE)
        );
        let from_balance = table::borrow_mut(&mut from_escrow.balances, token_metadata);
        assert!(*from_balance >= amount, error::invalid_state(E_INSUFFICIENT_BALANCE));
        *from_balance = *from_balance - amount;
        from_escrow.last_activity_at = now;

        // Credit to_escrow
        let to_escrow = borrow_global_mut<Escrow>(to_addr);
        ensure_balance_entry(to_escrow, token_metadata);
        let to_balance = table::borrow_mut(&mut to_escrow.balances, token_metadata);
        *to_balance = *to_balance + amount;
        to_escrow.last_activity_at = now;

        event::emit(SettlementTransfer {
            from_nft_id,
            to_nft_id,
            token: token_metadata,
            amount,
            timestamp: now,
        });
    }

    /// Debit a single token from a trustee's escrow and return the FA.
    /// Called by tokens module for lock_from_escrow and burn operations.
    /// The caller MUST consume the returned FungibleAsset (burn, lock, etc).
    public(friend) fun debit_escrow(
        trustee_addr: address,
        token_metadata: address,
        amount: u64,
    ): FungibleAsset acquires Escrow, EscrowVault {
        let now = timestamp::now_seconds();

        assert!(exists<Escrow>(trustee_addr), error::not_found(E_NOT_REGISTERED));
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        // Debit balance
        let escrow = borrow_global_mut<Escrow>(trustee_addr);
        assert!(
            table::contains(&escrow.balances, token_metadata),
            error::not_found(E_INSUFFICIENT_BALANCE)
        );
        let balance = table::borrow_mut(&mut escrow.balances, token_metadata);
        assert!(*balance >= amount, error::invalid_state(E_INSUFFICIENT_BALANCE));
        *balance = *balance - amount;
        escrow.last_activity_at = now;

        // Withdraw FA from vault
        let vault = borrow_global<EscrowVault>(@deadmkt);
        let vault_signer = account::create_signer_with_capability(&vault.signer_cap);
        let metadata_obj = object::address_to_object<Metadata>(token_metadata);
        primary_fungible_store::withdraw(&vault_signer, metadata_obj, amount)
    }

    /// Credit a trustee's escrow with a FungibleAsset.
    /// Called by tokens module for unlock_to_escrow.
    /// Deposits FA into EscrowVault and increments the balance ledger.
    public(friend) fun credit_escrow(
        trustee_addr: address,
        token_metadata: address,
        fa: FungibleAsset,
    ) acquires Escrow, EscrowVault {
        let now = timestamp::now_seconds();
        let amount = fungible_asset::amount(&fa);

        assert!(exists<Escrow>(trustee_addr), error::not_found(E_NOT_REGISTERED));

        // Deposit FA into vault
        let vault = borrow_global<EscrowVault>(@deadmkt);
        primary_fungible_store::deposit(vault.vault_address, fa);

        // Credit balance
        let escrow = borrow_global_mut<Escrow>(trustee_addr);
        ensure_balance_entry(escrow, token_metadata);
        let balance = table::borrow_mut(&mut escrow.balances, token_metadata);
        *balance = *balance + amount;
        escrow.last_activity_at = now;
    }

    // ================================================================
    // Heartbeat -- proves the node is alive and has capital at stake
    //
    // Must be called by the registered trustee.
    // Requires at least 1 token of any type in escrow.
    // Calls pool_config::record_heartbeat which:
    //   - If new entry: adds to active_nfts, increments live_nft_count
    //   - If existing: updates last_heartbeat_batch timestamp only
    //
    // This is the ONLY path that increments live_nft_count for a node.
    // See HEARTBEAT_SCOPE.md.
    // ================================================================

    public entry fun heartbeat(
        trustee: &signer,
    ) acquires Escrow {
        let trustee_addr = signer::address_of(trustee);

        // Must be registered (WithdrawalConfig exists = registered)
        assert!(
            exists<WithdrawalConfig>(trustee_addr),
            error::not_found(E_NOT_REGISTERED)
        );

        let escrow = borrow_global<Escrow>(trustee_addr);
        let nft_id = escrow.nft_id;

        // Must have at least 1 token of any type in escrow
        let has_balance = false;
        let i = 0;
        let len = vector::length(&escrow.known_tokens);
        while (i < len) {
            let token_addr = *vector::borrow(&escrow.known_tokens, i);
            let bal = *table::borrow(&escrow.balances, token_addr);
            if (bal > 0) {
                has_balance = true;
                break
            };
            i = i + 1;
        };
        assert!(has_balance, error::invalid_state(E_INSUFFICIENT_ESCROW));

        pool_config::record_heartbeat(nft_id);
    }

    /// Reactivate an inactive node that still holds escrow balance.
    ///
    /// When a node stops sending activity, check_active() flips to false
    /// after holding_period_days of silence and settlements reject with
    /// E_NOT_ACTIVE. heartbeat() does NOT update last_activity_at (only
    /// pool_config::record_heartbeat), so the only recovery without this
    /// function is request_mint + claim_mint -- which pays a dVRF hold
    /// period before trading resumes.
    ///
    /// reactivate() is the cheap recovery path. Constraints:
    ///   - Must be currently inactive (E_ALREADY_ACTIVE if still active)
    ///   - Must hold escrow balance (E_INSUFFICIENT_ESCROW if empty)
    ///   - Must be within REACTIVATE_GRACE_SECS of inactivity expiry
    ///     (E_GRACE_NOT_MET if past grace -- freeloader protection)
    ///   - Wind-down holding period must not have started + expired
    ///     (E_HOLDING_EXPIRED -- node is withdrawing, not recovering)
    public entry fun reactivate(
        trustee: &signer,
    ) acquires Escrow, WithdrawalConfig {
        let trustee_addr = signer::address_of(trustee);

        assert!(
            exists<WithdrawalConfig>(trustee_addr),
            error::not_found(E_NOT_REGISTERED)
        );

        assert!(
            !check_active(trustee_addr),
            error::invalid_state(E_ALREADY_ACTIVE)
        );

        let config = borrow_global<WithdrawalConfig>(trustee_addr);
        let now = timestamp::now_seconds();
        let expiry_seconds = config.holding_period_days * SECONDS_PER_DAY;

        // Wind-down path: once holding_period_started + expired, the node
        // is exiting. Reactivate does not apply -- withdraw instead.
        if (config.holding_period_started) {
            assert!(
                now < config.holding_period_start_time + expiry_seconds,
                error::invalid_state(E_HOLDING_EXPIRED)
            );
        };

        let escrow = borrow_global_mut<Escrow>(trustee_addr);
        let nft_id = escrow.nft_id;

        // Must be within grace window past inactivity expiry.
        assert!(
            now <= escrow.last_activity_at + expiry_seconds + REACTIVATE_GRACE_SECS,
            error::permission_denied(E_GRACE_NOT_MET)
        );

        // Must still hold at least 1 unit of any escrowed token.
        let has_balance = false;
        let i = 0;
        let len = vector::length(&escrow.known_tokens);
        while (i < len) {
            let token_addr = *vector::borrow(&escrow.known_tokens, i);
            let bal = *table::borrow(&escrow.balances, token_addr);
            if (bal > 0) {
                has_balance = true;
                break
            };
            i = i + 1;
        };
        assert!(has_balance, error::invalid_state(E_INSUFFICIENT_ESCROW));

        escrow.last_activity_at = now;

        event::emit(Reactivated {
            nft_id,
            trustee: trustee_addr,
            timestamp: now,
        });
    }

    // withdraw_triples_to_wallet: Removed in DMKT11.
    // All token paths now use debit_escrow (friend) -- tokens never leave escrow to wallet.
    // See: burn_from_escrow, lock_from_escrow, claim_all_as_supra, rushed_withdrawal_as_supra.

    // ================================================================
    // View functions
    // ================================================================

    // Get escrow balance for an nft_id and token.
    #[view]
    public fun get_balance(nft_id: u64, token_metadata: address): u64 acquires Escrow {
        let trustee_addr = get_trustee_addr(nft_id);
        if (!exists<Escrow>(trustee_addr)) return 0;
        let escrow = borrow_global<Escrow>(trustee_addr);
        if (!table::contains(&escrow.balances, token_metadata)) return 0;
        *table::borrow(&escrow.balances, token_metadata)
    }

    // Check if an escrow is active (not expired).
    #[view]
    public fun is_active(nft_id: u64): bool acquires Escrow, WithdrawalConfig {
        let trustee_addr = get_trustee_addr(nft_id);
        check_active(trustee_addr)
    }

    // Get last activity timestamp for an nft_id.
    #[view]
    public fun get_last_activity(nft_id: u64): u64 acquires Escrow {
        let trustee_addr = get_trustee_addr(nft_id);
        if (!exists<Escrow>(trustee_addr)) return 0;
        borrow_global<Escrow>(trustee_addr).last_activity_at
    }

    // Get withdrawal config for an nft_id.
    // Returns (nft_id, holding_period_days, rushed_enabled, holding_started, start_time, trigger).
    #[view]
    public fun get_withdrawal_config(nft_id: u64): (u64, u64, bool, bool, u64, u8) acquires WithdrawalConfig {
        let trustee_addr = get_trustee_addr(nft_id);
        let config = borrow_global<WithdrawalConfig>(trustee_addr);
        (
            config.nft_id,
            config.holding_period_days,
            config.rushed_withdrawal_enabled,
            config.holding_period_started,
            config.holding_period_start_time,
            config.holding_period_trigger,
        )
    }

    // Check if a rushed withdrawal is pending.
    #[view]
    public fun has_pending_rushed(nft_id: u64): bool acquires WithdrawalConfig {
        let trustee_addr = get_trustee_addr(nft_id);
        if (!exists<WithdrawalConfig>(trustee_addr)) return false;
        let config = borrow_global<WithdrawalConfig>(trustee_addr);
        option::is_some(&config.pending_rushed)
    }

    // Get the vault address (for external balance verification).
    #[view]
    public fun get_vault_address(): address acquires EscrowVault {
        borrow_global<EscrowVault>(@deadmkt).vault_address
    }

    // Check if an address has an Escrow resource (is registered).
    #[view]
    public fun is_registered(trustee_addr: address): bool {
        exists<WithdrawalConfig>(trustee_addr)
    }

    // R58: Check if Escrow resource exists at an address.
    // Used by nft::burn_pair() to prevent burning while funds are escrowed.
    // Simple exists check -- no friend access needed.
    #[view]
    public fun has_escrow(addr: address): bool {
        exists<Escrow>(addr)
    }

    // ================================================================
    // Test helpers
    // ================================================================

    #[test_only]
    public fun init_for_test(deployer: &signer) {
        init_module(deployer);
    }
}
