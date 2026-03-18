/// escrow.move -- Formal Specification
///
/// Invariants, pre/post conditions, and abort conditions for
/// per-trustee token custody and withdrawal logic.
spec deadmkt::escrow {

    // ================================================================
    // Module-level invariants
    // ================================================================

    spec module {
        invariant [global] exists<EscrowVault>(@deadmkt) ==>
            global<EscrowVault>(@deadmkt).vault_address != @0x0;

        invariant [global] exists<EscrowVault>(@deadmkt) ==>
            exists<TokenRegistry>(@deadmkt);
    }

    // ================================================================
    // init_module
    //
    // Creates resource account with seed b"deadmkt_escrow_vault".
    // ================================================================

    spec init_module(deployer: &signer) {
        requires !exists<EscrowVault>(@deadmkt);
        requires !exists<TokenRegistry>(@deadmkt);

        ensures exists<EscrowVault>(@deadmkt);
        ensures exists<TokenRegistry>(@deadmkt);
    }

    // ================================================================
    // register_trader
    //
    // Creates Escrow and WithdrawalConfig at trustee's address.
    // WithdrawalConfig is the authority for is_registered().
    // If Escrow already exists (ghost from prior deregistration --
    // Table has no drop in Supra), it is reused and fields reset.
    // Calls nft::record_registration(nft_id) for R58 burn_pair guard.
    //
    // NOTE: Does NOT call record_heartbeat or increment_live_nft_count.
    // Node is not counted in pool sizing until its first heartbeat
    // (which requires escrowed capital). See HEARTBEAT_SCOPE.md.
    // ================================================================

    spec register_trader(
        trustee: &signer,
        nft_id: u64,
        holding_period_days: u64,
        rushed_withdrawal_enabled: bool,
    ) {
        let trustee_addr = signer::address_of(trustee);

        aborts_if !nft::is_trustee(trustee_addr) with std::error::permission_denied(E_NOT_TRUSTEE);
        aborts_if exists<WithdrawalConfig>(trustee_addr) with std::error::already_exists(E_ALREADY_REGISTERED);
        aborts_if holding_period_days < 1 || holding_period_days > 367
            with std::error::invalid_argument(E_INVALID_HOLDING_PERIOD);

        ensures exists<Escrow>(trustee_addr);
        ensures exists<WithdrawalConfig>(trustee_addr);
        ensures global<WithdrawalConfig>(trustee_addr).nft_id == nft_id;
        ensures global<WithdrawalConfig>(trustee_addr).holding_period_days == holding_period_days;
        ensures global<WithdrawalConfig>(trustee_addr).rushed_withdrawal_enabled == rushed_withdrawal_enabled;
        ensures global<WithdrawalConfig>(trustee_addr).holding_period_started == false;
        // live_nft_count unchanged -- node not counted until first heartbeat
        ensures global<pool_config::PoolConfig>(@deadmkt).live_nft_count ==
            old(global<pool_config::PoolConfig>(@deadmkt).live_nft_count);
    }

    // ================================================================
    // deregister_trader
    //
    // Destroys WithdrawalConfig. Escrow resource may remain (Table
    // has no drop) but is logically dead -- is_registered() returns
    // false. Re-registration will reuse the ghost Escrow.
    //
    // Caller must be current beneficiary of the NFT pair.
    // All balances must be zero. No pending rushed withdrawal.
    // Calls nft::record_deregistration(nft_id) for R51 burn cooldown
    // and R58 active_escrows clear.
    //
    // Calls pool_config::remove_heartbeat(nft_id) instead of
    // decrement_live_nft_count. remove_heartbeat decrements count
    // IF the NFT is still in the heartbeat registry. If already
    // reaped by the sweep, remove_heartbeat is a no-op (no double
    // decrement). See HEARTBEAT_SCOPE.md.
    // ================================================================

    spec deregister_trader(beneficiary: &signer, nft_id: u64) {
        let beneficiary_addr = signer::address_of(beneficiary);
        let trustee_addr = nft::get_trustee_address(nft_id);

        aborts_if nft::get_beneficiary(nft_id) != beneficiary_addr
            with std::error::permission_denied(E_NOT_BENEFICIARY);

        // WithdrawalConfig destroyed -- trustee is no longer registered
        ensures !exists<WithdrawalConfig>(trustee_addr);
        // live_nft_count decremented if still in heartbeat registry,
        // unchanged if already reaped
        ensures global<pool_config::PoolConfig>(@deadmkt).live_nft_count <=
            old(global<pool_config::PoolConfig>(@deadmkt).live_nft_count);
    }

    // ================================================================
    // deposit
    //
    // Transfers FA tokens from trustee to EscrowVault resource account.
    // Updates Escrow.balances ledger and Escrow.known_tokens tracker.
    // Resets last_activity_at (reactivates on inactivity).
    // ================================================================

    spec deposit(
        trustee: &signer,
        token_metadata: address,
        amount: u64,
    ) {
        let trustee_addr = signer::address_of(trustee);

        aborts_if !nft::is_trustee(trustee_addr) with std::error::permission_denied(E_NOT_TRUSTEE);
        aborts_if !exists<WithdrawalConfig>(trustee_addr) with std::error::not_found(E_NOT_REGISTERED);
        aborts_if amount == 0 with std::error::invalid_argument(E_ZERO_AMOUNT);
    }

    // ================================================================
    // transfer_to_beneficiary
    //
    // Trustee sends tokens from escrow to beneficiary.
    // FA tokens move from vault to beneficiary's address.
    // Updates last_activity_at.
    // ================================================================

    spec transfer_to_beneficiary(
        trustee: &signer,
        nft_id: u64,
        token_metadata: address,
        amount: u64,
    ) {
        let trustee_addr = signer::address_of(trustee);

        aborts_if !nft::is_trustee(trustee_addr) with std::error::permission_denied(E_NOT_TRUSTEE);
        aborts_if !exists<WithdrawalConfig>(trustee_addr) with std::error::not_found(E_NOT_REGISTERED);
        aborts_if amount == 0 with std::error::invalid_argument(E_ZERO_AMOUNT);
    }

    // ================================================================
    // request_rushed_withdrawal
    //
    // Beneficiary requests rushed withdrawal. Does NOT check balance
    // at request time (balance may change during grace period).
    // Mutual exclusion: cannot request if holding period active.
    // ================================================================

    spec request_rushed_withdrawal(
        beneficiary: &signer,
        nft_id: u64,
        token_metadata: address,
        amount: u64,
    ) {
        let beneficiary_addr = signer::address_of(beneficiary);
        let trustee_addr = nft::get_trustee_address(nft_id);

        aborts_if nft::get_beneficiary(nft_id) != beneficiary_addr
            with std::error::permission_denied(E_NOT_BENEFICIARY);
        aborts_if amount == 0 with std::error::invalid_argument(E_ZERO_AMOUNT);
        aborts_if !exists<WithdrawalConfig>(trustee_addr);

        // Mutual exclusion & uniqueness
        aborts_if global<WithdrawalConfig>(trustee_addr).holding_period_started
            with std::error::invalid_state(E_HOLDING_PERIOD_ACTIVE);
        aborts_if option::is_some(global<WithdrawalConfig>(trustee_addr).pending_rushed)
            with std::error::already_exists(E_WITHDRAWAL_ALREADY_PENDING);
        aborts_if !global<WithdrawalConfig>(trustee_addr).rushed_withdrawal_enabled
            with std::error::invalid_state(E_RUSHED_NOT_ENABLED);

        ensures option::is_some(global<WithdrawalConfig>(trustee_addr).pending_rushed);
    }

    // ================================================================
    // execute_rushed_withdrawal
    //
    // Beneficiary executes after grace period.
    // actual_amount = min(requested, available).
    // last_activity_at NOT updated (beneficiary action).
    // pending_rushed cleared.
    // ================================================================

    spec execute_rushed_withdrawal(beneficiary: &signer, nft_id: u64) {
        let beneficiary_addr = signer::address_of(beneficiary);
        let trustee_addr = nft::get_trustee_address(nft_id);

        aborts_if nft::get_beneficiary(nft_id) != beneficiary_addr
            with std::error::permission_denied(E_NOT_BENEFICIARY);
        aborts_if !exists<WithdrawalConfig>(trustee_addr);
        aborts_if option::is_none(global<WithdrawalConfig>(trustee_addr).pending_rushed)
            with std::error::not_found(E_NO_PENDING_WITHDRAWAL);

        // pending_rushed cleared after execution
        ensures option::is_none(global<WithdrawalConfig>(trustee_addr).pending_rushed);
    }

    // ================================================================
    // cancel_rushed_withdrawal
    //
    // Beneficiary cancels a pending rushed withdrawal.
    // No balance change. pending_rushed cleared.
    // ================================================================

    spec cancel_rushed_withdrawal(beneficiary: &signer, nft_id: u64) {
        let beneficiary_addr = signer::address_of(beneficiary);
        let trustee_addr = nft::get_trustee_address(nft_id);

        aborts_if nft::get_beneficiary(nft_id) != beneficiary_addr
            with std::error::permission_denied(E_NOT_BENEFICIARY);
        aborts_if !exists<WithdrawalConfig>(trustee_addr);
        aborts_if option::is_none(global<WithdrawalConfig>(trustee_addr).pending_rushed)
            with std::error::not_found(E_NO_PENDING_WITHDRAWAL);

        ensures option::is_none(global<WithdrawalConfig>(trustee_addr).pending_rushed);
    }

    // ================================================================
    // start_holding_period
    //
    // Mutual exclusion: cannot start if rushed withdrawal pending.
    // Cannot start if already started.
    // ================================================================

    spec start_holding_period(beneficiary: &signer, nft_id: u64) {
        let beneficiary_addr = signer::address_of(beneficiary);
        let trustee_addr = nft::get_trustee_address(nft_id);

        aborts_if nft::get_beneficiary(nft_id) != beneficiary_addr
            with std::error::permission_denied(E_NOT_BENEFICIARY);
        aborts_if !exists<WithdrawalConfig>(trustee_addr);
        aborts_if global<WithdrawalConfig>(trustee_addr).holding_period_started
            with std::error::invalid_state(E_HOLDING_PERIOD_ACTIVE);
        aborts_if option::is_some(global<WithdrawalConfig>(trustee_addr).pending_rushed)
            with std::error::invalid_state(E_PENDING_WITHDRAWAL);

        ensures global<WithdrawalConfig>(trustee_addr).holding_period_started == true;
        ensures global<WithdrawalConfig>(trustee_addr).holding_period_trigger == 1; // TRIGGER_MANUAL
    }

    // ================================================================
    // cancel_holding_period
    //
    // Cannot cancel after expiry. Cannot cancel if not started.
    // ================================================================

    spec cancel_holding_period(beneficiary: &signer, nft_id: u64) {
        let beneficiary_addr = signer::address_of(beneficiary);
        let trustee_addr = nft::get_trustee_address(nft_id);

        aborts_if nft::get_beneficiary(nft_id) != beneficiary_addr
            with std::error::permission_denied(E_NOT_BENEFICIARY);
        aborts_if !exists<WithdrawalConfig>(trustee_addr);
        aborts_if !global<WithdrawalConfig>(trustee_addr).holding_period_started
            with std::error::invalid_state(E_NO_HOLDING_PERIOD);

        ensures global<WithdrawalConfig>(trustee_addr).holding_period_started == false;
        ensures global<WithdrawalConfig>(trustee_addr).holding_period_trigger == 0; // TRIGGER_NONE
    }

    // ================================================================
    // claim_all
    //
    // Transfers ALL tokens from escrow to beneficiary in one tx.
    // Requires either: (a) manual holding period expired, or
    // (b) inactivity exceeded holding_period_days.
    //
    // Iterates known_tokens vector. Config resets ONCE after all
    // transfers (not per-token -- MONEY_PATH_AUDIT 5B fix).
    // last_activity_at NOT updated (beneficiary action).
    // ================================================================

    spec claim_all(beneficiary: &signer, nft_id: u64) {
        let beneficiary_addr = signer::address_of(beneficiary);
        let trustee_addr = nft::get_trustee_address(nft_id);

        aborts_if nft::get_beneficiary(nft_id) != beneficiary_addr
            with std::error::permission_denied(E_NOT_BENEFICIARY);
        aborts_if !exists<Escrow>(trustee_addr);
        aborts_if !exists<WithdrawalConfig>(trustee_addr);

        // Config reset after all transfers
        ensures global<WithdrawalConfig>(trustee_addr).holding_period_started == false;
        ensures global<WithdrawalConfig>(trustee_addr).holding_period_trigger == 0; // TRIGGER_NONE
        ensures option::is_none(global<WithdrawalConfig>(trustee_addr).pending_rushed);
    }

    // ================================================================
    // transfer_between (friend -- settlement path)
    //
    // LEDGER ONLY -- no FA token movement.
    // from balance decremented, to balance incremented.
    // Both last_activity_at updated.
    // Conservation: total ledger balance unchanged.
    //
    // Note: amount > 0 not explicitly asserted -- callers must ensure.
    // from_escrow must have sufficient balance.
    // ================================================================

    spec transfer_between(
        from_nft_id: u64,
        to_nft_id: u64,
        token_metadata: address,
        amount: u64,
    ) {
        let from_addr = nft::get_trustee_address(from_nft_id);
        let to_addr = nft::get_trustee_address(to_nft_id);

        aborts_if !exists<Escrow>(from_addr);
        aborts_if !exists<Escrow>(to_addr);
    }

    // ================================================================
    // View functions
    // ================================================================

    spec get_balance(nft_id: u64, token_metadata: address): u64 {
        // Returns 0 if Escrow doesn't exist or token not in balances.
        // Never aborts (safe to call for any nft_id/token pair).
    }

    spec is_registered(trustee_addr: address): bool {
        ensures result == exists<WithdrawalConfig>(trustee_addr);
    }

    spec is_active(nft_id: u64): bool {
        // Returns false if Escrow or WithdrawalConfig doesn't exist.
        // Returns false if manual holding period expired.
        // Returns false if inactivity > holding_period_days.
    }

    spec has_pending_rushed(nft_id: u64): bool {
        // Returns false if WithdrawalConfig doesn't exist.
        // Returns option::is_some(config.pending_rushed) otherwise.
    }

    spec get_vault_address(): address {
        aborts_if !exists<EscrowVault>(@deadmkt);
        ensures result == global<EscrowVault>(@deadmkt).vault_address;
    }

    // get_last_activity returns Escrow.last_activity_at for the given nft_id.
    // Updated by deposit, transfer_to_beneficiary, and settlement transfer_between.
    spec get_last_activity(nft_id: u64): u64 {
        // Aborts if nft_id not in NFT registry or Escrow doesn't exist
    }

    // get_withdrawal_config returns (holding_period_days, holding_period_start_time,
    //   rushed_withdrawal_enabled, holding_period_started, holding_period_trigger_u8, nft_id)
    spec get_withdrawal_config(nft_id: u64): (u64, u64, bool, bool, u64, u8) {
        // Aborts if nft_id not in NFT registry or WithdrawalConfig doesn't exist
    }

    // has_escrow returns true if Escrow resource exists at addr.
    // Public view. Not used by R58 (which uses NFTRegistry.active_escrows instead).
    spec has_escrow(addr: address): bool {
        ensures result == exists<Escrow>(addr);
    }

    // ================================================================
    // heartbeat
    //
    // Proves the node is alive and has capital at stake.
    // Must be called by the registered trustee.
    // Requires at least 1 token of any type in escrow (bal > 0).
    // Calls pool_config::record_heartbeat(nft_id) which:
    //   - If new entry: adds to active_nfts, increments live_nft_count
    //   - If existing: updates last_heartbeat_batch timestamp only
    //
    // This is the ONLY path that increments live_nft_count for a node.
    // Registration does not count the node. First heartbeat with
    // capital activates it. See HEARTBEAT_SCOPE.md.
    // ================================================================

    spec heartbeat(trustee: &signer) {
        let trustee_addr = signer::address_of(trustee);

        // Must be registered
        aborts_if !exists<WithdrawalConfig>(trustee_addr)
            with std::error::not_found(E_NOT_REGISTERED);

        // Must have Escrow resource
        aborts_if !exists<Escrow>(trustee_addr);

        // Must have at least 1 token with balance > 0 in escrow
        // (iterates known_tokens, checks balances table)
        // Aborts with E_INSUFFICIENT_ESCROW if all balances are zero.

        // HeartbeatRegistry must exist for record_heartbeat call
        aborts_if !exists<pool_config::HeartbeatRegistry>(@deadmkt);

        // live_nft_count either stays the same (existing entry) or increments (new/re-animation)
        ensures global<pool_config::PoolConfig>(@deadmkt).live_nft_count >=
            old(global<pool_config::PoolConfig>(@deadmkt).live_nft_count);
    }
}
