/// DeadMKT Escrow -- Per-trustee token custody
///
/// Single resource account (EscrowVault) holds ALL FA tokens.
/// Per-trustee Escrow.balances are accounting ledgers -- no FA movement
/// on transfer_between (settlement path). This keeps settlement fast
/// and parallelizable.
///
/// The trustee signs every fund-exit path (DMKT14: beneficiary removed).
/// Withdrawals (rushed or holding period -> claim_all) deliver SUPRA to a
/// `recipient` address chosen by the trustee at call time, in tokens.move.
///
/// FRIENDS: deadmkt::settlement (calls transfer_between)
/// CALLS:   deadmkt::pool_config (record_heartbeat, remove_heartbeat)
///          deadmkt::nft (record_deregistration -- friend)
/// READS:   deadmkt::nft (is_trustee, get_trustee_address)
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

    // H5: Escrow.balances is a TableWithLength (aliased to the old names so
    // every call site reads unchanged) PRECISELY so the terminal burn can
    // destroy the Escrow resource outright -- plain aptos_std::table::Table
    // has no public destroy, which is what forced the old "leave the ghost
    // Escrow in place" comment and the re-mint balance-inheritance bug.
    use aptos_std::table_with_length::{Self as table, TableWithLength as Table};

    use deadmkt::nft;
    use deadmkt::pool_config;

    // ================================================================
    // Friends
    // ================================================================

    friend deadmkt::settlement;
    friend deadmkt::tokens;
    friend deadmkt::exits;

    // ================================================================
    // Error codes
    // ================================================================

    const E_NOT_TRUSTEE: u64 = 1;
    const E_NFT_MISMATCH: u64 = 2;
    const E_ALREADY_REGISTERED: u64 = 3;
    const E_NOT_REGISTERED: u64 = 4;
    // 5 retired (was E_NOT_BENEFICIARY -- DMKT14 removed the beneficiary;
    // trustee-identity gates now use E_NOT_TRUSTEE)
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
    const E_NOT_PROTOCOL_TOKEN: u64 = 24;          // ESC-1: deposit token is not EMM/KAY/TEE
    // F8-FIX (2026-07-06): E_ALREADY_ACTIVE renumbered 24 -> 26 (it collided
    // with E_NOT_PROTOCOL_TOKEN, making the two aborts indistinguishable to
    // consumers decoding the code).
    const E_ALREADY_ACTIVE: u64 = 26;           // reactivate: node is not inactive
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

    /// ESC-1: the canonical EMM/KAY/TEE metadata addresses, registered once by
    /// tokens::init_module (the tokens -> escrow friend direction; escrow cannot
    /// import tokens -- module cycle). `deposit` rejects any token outside this
    /// set so `known_tokens` stays a subset of {EMM,KAY,TEE}, which keeps
    /// min_triple and the deregister empty-check correct. Empty until registered;
    /// deposit fails open in that window, which only exists pre-init / in
    /// token-less test setups (production always registers at deploy).
    struct ProtocolTokenSet has key {
        metadata: vector<address>,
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

    // C-NO-PT-WD (2026-05-19): WithdrawalExecuted event removed. The per-
    // token wallet exit path (execute_rushed_withdrawal) it accompanied is
    // gone. SUPRA-only exits emit MktBurned with reason=2 (rushed) or
    // reason=3 (claim_all) -- see tokens.move.

    #[event]
    struct HoldingPeriodStarted has drop, store {
        nft_id: u64,
        expires_at: u64,
    }

    #[event]
    struct HoldingPeriodCancelled has drop, store {
        nft_id: u64,
    }

    // C-NO-PT-WD (2026-05-19): ClaimEntry + ClaimExecuted removed alongside
    // escrow::claim_all. SUPRA-only end-of-life exits emit MktBurned with
    // reason=3 (see tokens.move).

    #[event]
    struct SettlementTransfer has drop, store {
        from_nft_id: u64,
        to_nft_id: u64,
        token: address,
        amount: u64,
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

        move_to(deployer, ProtocolTokenSet {
            metadata: vector::empty(),
        });
    }

    /// ESC-1: called once by tokens::init_module to record the canonical
    /// EMM/KAY/TEE metadata addresses (tokens -> escrow friend direction).
    /// Idempotent: rebuilds the set on each call.
    public(friend) fun register_protocol_tokens(
        emm: address,
        kay: address,
        tee: address,
    ) acquires ProtocolTokenSet {
        let set = borrow_global_mut<ProtocolTokenSet>(@deadmkt);
        set.metadata = vector::empty();
        vector::push_back(&mut set.metadata, emm);
        vector::push_back(&mut set.metadata, kay);
        vector::push_back(&mut set.metadata, tee);
    }

    // ================================================================
    // Internal helpers
    // ================================================================

    /// Resolve nft_id -> trustee address.
    fun get_trustee_addr(nft_id: u64): address {
        nft::get_trustee_address(nft_id)
    }

    /// True if the trustee started winding down AND the holding period has expired.
    /// When true, the node is exiting -- recovery via reactivate does not apply;
    /// only claim_all / rushed_withdrawal make sense from here.
    fun is_holding_period_expired(config: &WithdrawalConfig, now: u64): bool {
        config.holding_period_started &&
            now >= config.holding_period_start_time
                 + config.holding_period_days * SECONDS_PER_DAY
    }

    /// Check if an escrow is active (not expired by holding period or inactivity).
    fun check_active(trustee_addr: address): bool acquires Escrow, WithdrawalConfig {
        if (!exists<Escrow>(trustee_addr) || !exists<WithdrawalConfig>(trustee_addr)) {
            return false
        };

        let config = borrow_global<WithdrawalConfig>(trustee_addr);
        let escrow = borrow_global<Escrow>(trustee_addr);
        let now = timestamp::now_seconds();

        // Non-recoverable: wind-down holding period started and elapsed.
        if (is_holding_period_expired(config, now)) {
            return false
        };

        // Recoverable: pure inactivity past holding_period_days of silence.
        let expiry_seconds = config.holding_period_days * SECONDS_PER_DAY;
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

    /// True if the escrow holds any non-zero balance in any tracked token.
    fun has_any_balance(escrow: &Escrow): bool {
        let i = 0;
        let len = vector::length(&escrow.known_tokens);
        while (i < len) {
            let token_addr = *vector::borrow(&escrow.known_tokens, i);
            if (*table::borrow(&escrow.balances, token_addr) > 0) {
                return true
            };
            i = i + 1;
        };
        false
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

        // Create or reset Escrow. H5: a ghost Escrow can only come from
        // deregister_trader (which ASSERTED zero balances) -- the burn path
        // destroys the resource outright -- so the reuse below can no longer
        // inherit a stranded remainder.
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

        event::emit(TraderRegistered {
            nft_id,
            trustee: trustee_addr,
            holding_period_days,
            rushed_withdrawal_enabled,
            timestamp: now,
        });
    }

    /// Deregister a trader. All balances must be zero. Called by the trustee.
    /// Must be done BEFORE burning the NFT to prevent fund lockup.
    public entry fun deregister_trader(
        caller: &signer,
        nft_id: u64,
    ) acquires Escrow, WithdrawalConfig {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        // Verify caller is the trustee
        assert!(
            nft::get_trustee_address(nft_id) == caller_addr,
            error::permission_denied(E_NOT_TRUSTEE)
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
            timestamp: now,
        });
    }

    // Minimum EMM/KAY/TEE balance across all known tokens in `escrow` -- i.e.
    // the largest equal triple that can be burned. Returns 0 when no tokens
    // are known. Shared by the two authorize_* exit paths, which enforce the
    // equal-triple invariant identically (the terminal burn no longer uses
    // it -- H5 converts the full remainder).
    fun min_triple(escrow: &Escrow): u64 {
        let len = vector::length(&escrow.known_tokens);
        if (len == 0) {
            return 0
        };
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
        min_balance
    }

    // compute_min_triple_for_exit removed (H5): the exit path converts the
    // ENTIRE per-token remainder (tokens::convert_full_remainder_for_exit),
    // not just the balanced triple. min_triple stays for the two authorize_*
    // paths (claim_all / rushed), which keep the equal-triple rule --
    // C-NO-PT-WD remains in force everywhere outside the terminal burn.

    /// H5: terminal teardown -- destroy the Escrow resource outright, after
    /// the full-remainder conversion drained it. Every remaining balance
    /// entry must be zero (E_ESCROW_NOT_EMPTY otherwise), and destroy_empty
    /// is a second, structural guarantee that nothing survives. Burned is
    /// genuinely terminal: no ghost escrow, no re-mint balance inheritance,
    /// storage reclaimed (H7 lemma e).
    public(friend) fun destroy_escrow_for_exit(nft_id: u64) acquires Escrow {
        let trustee_addr = get_trustee_addr(nft_id);
        if (!exists<Escrow>(trustee_addr)) {
            return
        };
        let Escrow { nft_id: _, balances, known_tokens, last_activity_at: _ } =
            move_from<Escrow>(trustee_addr);
        let i = 0;
        let len = vector::length(&known_tokens);
        while (i < len) {
            let token = *vector::borrow(&known_tokens, i);
            if (table::contains(&balances, token)) {
                let bal = table::remove(&mut balances, token);
                assert!(bal == 0, error::invalid_state(E_ESCROW_NOT_EMPTY));
            };
            i = i + 1;
        };
        // Every key is inserted via ensure_balance_entry, which mirrors it
        // into known_tokens -- so the loop above emptied the table.
        table::destroy_empty(balances);
    }

    /// Caller-less variant of deregister_trader used by exits::burn_trustee_nft.
    /// The orchestrator has already authorised this call (trustee path or
    /// is_abandoned fallback) and has already drained escrow + token state
    /// via tokens::convert_full_remainder_for_exit. This fn cleans up the
    /// escrow's WithdrawalConfig + heartbeat + dereg timestamp.
    ///
    /// Single decrement site: pool_config::live_nft_count drops here, via
    /// remove_heartbeat. exits.move does NOT call decrement_live_nft_count
    /// separately.
    public(friend) fun deregister_for_exit(nft_id: u64) acquires WithdrawalConfig {
        let trustee_addr = get_trustee_addr(nft_id);
        let now = timestamp::now_seconds();

        // If WithdrawalConfig was already torn down (rare race), nothing to do
        // here -- the burn-exit flow is still progressable.
        if (exists<WithdrawalConfig>(trustee_addr)) {
            let WithdrawalConfig {
                nft_id: _,
                holding_period_days: _,
                rushed_withdrawal_enabled: _,
                holding_period_started: _,
                holding_period_start_time: _,
                holding_period_trigger: _,
                pending_rushed: _,
            } = move_from<WithdrawalConfig>(trustee_addr);
        };

        // Same removal sequence as deregister_trader: heartbeat (decrements
        // live_nft_count if still present) then R51 timestamp.
        pool_config::remove_heartbeat(nft_id);
        nft::record_deregistration(nft_id);

        event::emit(TraderDeregistered {
            nft_id,
            trustee: trustee_addr,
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
    ) acquires EscrowVault, Escrow, TokenRegistry, ProtocolTokenSet {
        let trustee_addr = signer::address_of(trustee);
        let now = timestamp::now_seconds();

        assert!(nft::is_trustee(trustee_addr), error::permission_denied(E_NOT_TRUSTEE));
        assert!(exists<WithdrawalConfig>(trustee_addr), error::not_found(E_NOT_REGISTERED));
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        // ESC-1: reject non-protocol tokens so known_tokens stays {EMM,KAY,TEE}.
        // Fails open only until tokens::init_module registers the set (deploy-time);
        // checked before the FA transfer so a bad token aborts cleanly.
        {
            let protocol = borrow_global<ProtocolTokenSet>(@deadmkt);
            assert!(
                vector::is_empty(&protocol.metadata) ||
                    vector::contains(&protocol.metadata, &token_metadata),
                error::invalid_argument(E_NOT_PROTOCOL_TOKEN)
            );
        };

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
        caller: &signer,
        nft_id: u64,
    ) acquires WithdrawalConfig {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        assert!(
            nft::get_trustee_address(nft_id) == caller_addr,
            error::permission_denied(E_NOT_TRUSTEE)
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

    // C-NO-PT-WD (2026-05-19): execute_rushed_withdrawal removed. The per-
    // token wallet exit path is gone -- beneficiaries exit as SUPRA via
    // tokens::rushed_withdrawal_as_supra, which consumes the same
    // pending_rushed state via the authorize_rushed_withdrawal friend.

    /// Cancel a pending rushed withdrawal.
    public entry fun cancel_rushed_withdrawal(
        caller: &signer,
        nft_id: u64,
    ) acquires WithdrawalConfig {
        let caller_addr = signer::address_of(caller);

        assert!(
            nft::get_trustee_address(nft_id) == caller_addr,
            error::permission_denied(E_NOT_TRUSTEE)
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
        caller: &signer,
        nft_id: u64,
    ) acquires WithdrawalConfig {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        assert!(
            nft::get_trustee_address(nft_id) == caller_addr,
            error::permission_denied(E_NOT_TRUSTEE)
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
        caller: &signer,
        nft_id: u64,
    ) acquires WithdrawalConfig {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        assert!(
            nft::get_trustee_address(nft_id) == caller_addr,
            error::permission_denied(E_NOT_TRUSTEE)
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
    // C-NO-PT-WD (2026-05-19): escrow::claim_all (public fun) removed.
    // It was already unreachable from outside Move (not entry, no in-package
    // callers). Beneficiary end-of-life exits go through
    // tokens::claim_all_as_supra, which consumes the same holding-period
    // state via the authorize_claim_all friend below.

    /// Authorize a beneficiary claim_all and return the max burnable triple amount.
    /// Does all authorization checks (holding period, grace period, R52 freeze).
    /// Does NOT transfer tokens -- caller uses debit_escrow for the actual withdrawal.
    /// Resets withdrawal config after authorization.
    public(friend) fun authorize_claim_all(
        caller_addr: address,
        nft_id: u64,
    ): (address, u64) acquires Escrow, WithdrawalConfig {
        let now = timestamp::now_seconds();

        assert!(
            nft::get_trustee_address(nft_id) == caller_addr,
            error::permission_denied(E_NOT_TRUSTEE)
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
        let min_balance = min_triple(escrow);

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
        caller_addr: address,
        nft_id: u64,
    ): (address, u64) acquires Escrow, WithdrawalConfig {
        assert!(
            nft::get_trustee_address(nft_id) == caller_addr,
            error::permission_denied(E_NOT_TRUSTEE)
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
        let min_balance = min_triple(escrow);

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
        assert!(has_any_balance(escrow), error::invalid_state(E_INSUFFICIENT_ESCROW));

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

        // Wind-down path: reactivate does not apply to exiting nodes.
        assert!(
            !is_holding_period_expired(config, now),
            error::invalid_state(E_HOLDING_EXPIRED)
        );

        let expiry_seconds = config.holding_period_days * SECONDS_PER_DAY;
        let escrow = borrow_global_mut<Escrow>(trustee_addr);
        let nft_id = escrow.nft_id;

        // Must be within grace window past inactivity expiry.
        assert!(
            now <= escrow.last_activity_at + expiry_seconds + REACTIVATE_GRACE_SECS,
            error::permission_denied(E_GRACE_NOT_MET)
        );

        // Must still hold at least 1 unit of any escrowed token.
        assert!(has_any_balance(escrow), error::invalid_state(E_INSUFFICIENT_ESCROW));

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

    // H4: registered arm of exits::is_abandoned. TRUE once a REGISTERED
    // trustee is past every self-recovery window -- i.e. strictly beyond the
    // reactivate() acceptance window (reactivate allows now <= deadline +
    // REACTIVATE_GRACE_SECS; abandoned requires now > it), so the recoverable
    // and abandoned phases never overlap and never gap (INCLUSIVE-ABORT,
    // standing rule 5). The wind-down arm has no reactivate() path at all,
    // but third parties still wait the same grace beyond its deadline so a
    // living trustee always has time to self-exit first.
    #[view]
    public fun is_past_recovery(nft_id: u64): bool acquires Escrow, WithdrawalConfig {
        let trustee_addr = get_trustee_addr(nft_id);
        if (!exists<Escrow>(trustee_addr) || !exists<WithdrawalConfig>(trustee_addr)) {
            return false
        };
        let config = borrow_global<WithdrawalConfig>(trustee_addr);
        let escrow = borrow_global<Escrow>(trustee_addr);
        let now = timestamp::now_seconds();
        let expiry_seconds = config.holding_period_days * SECONDS_PER_DAY;

        // Inactivity arm: past the reactivate() grace window.
        if (now > escrow.last_activity_at + expiry_seconds + REACTIVATE_GRACE_SECS) {
            return true
        };
        // Wind-down arm: holding period started, elapsed, plus the same grace.
        config.holding_period_started &&
            now > config.holding_period_start_time + expiry_seconds + REACTIVATE_GRACE_SECS
    }

    #[view]
    public fun get_reactivate_grace_secs(): u64 { REACTIVATE_GRACE_SECS }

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
    // (The pre-DMKT14 nft::burn_pair consumer is gone; kept as a public
    // view -- and H5 gives it new meaning: false after a terminal burn.)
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

    #[test_only]
    public fun set_protocol_tokens_for_test(emm: address, kay: address, tee: address) acquires ProtocolTokenSet {
        register_protocol_tokens(emm, kay, tee);
    }

    // C-NO-PT-WD test helper. Zero out all known-token balances for a
    // trader without going through claim_all (which has been removed).
    // Tests that need an empty-escrow state as a setup step (deregister
    // flows, heartbeat-after-reap, etc.) use this in place of the
    // former claim_all-as-drain pattern.
    #[test_only]
    public fun drain_balances_for_test(nft_id: u64) acquires Escrow {
        let trustee_addr = get_trustee_addr(nft_id);
        let escrow = borrow_global_mut<Escrow>(trustee_addr);
        let len = vector::length(&escrow.known_tokens);
        let i = 0;
        while (i < len) {
            let token_addr = *vector::borrow(&escrow.known_tokens, i);
            if (table::contains(&escrow.balances, token_addr)) {
                let balance = table::borrow_mut(&mut escrow.balances, token_addr);
                *balance = 0;
            };
            i = i + 1;
        };
    }

    // H5 test helper: does an Escrow resource still exist for nft_id's
    // trustee (lemma-e assertions: after burn, no member-keyed resource).
    #[test_only]
    public fun escrow_exists_for_test(nft_id: u64): bool {
        exists<Escrow>(get_trustee_addr(nft_id))
    }
}
