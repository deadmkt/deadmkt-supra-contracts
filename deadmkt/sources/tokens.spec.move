/// tokens.move -- Formal Specification
///
/// Invariants, pre/post conditions, and abort conditions for
/// Trippples token system: EMM, KAY, TEE minting from SUPRA,
/// VDRF-controlled minting periods, triple burning for SUPRA
/// redemption, and private vault locking.
///
/// Reference: TRIPPPLES_SCOPE v1.2, TRIPPPLES_ANALYSIS v1.2
spec deadmkt::tokens {

    // ================================================================
    // Module-level invariants
    // ================================================================

    spec module {

        // INVARIANT 1: Treasury solvency
        // Treasury resource account balance == circulating * SUPRA_PER_TOKEN_UNIT.
        // Cannot express as a global invariant because coin::balance requires
        // a function call on a resource account address. Verified in tests
        // (TK-16, TK-18, TK-21, TK-24, TK-59) and enforced by balance
        // assertions in claim_mint and burn_mkt.

        // INVARIANT 2: Burn symmetry
        // Total burned is always equal across all three tokens.
        invariant [global] exists<GlobalMintState>(@deadmkt) ==>
            (global<GlobalMintState>(@deadmkt).total_minted_m -
             global<GlobalMintState>(@deadmkt).circulating_m) ==
            (global<GlobalMintState>(@deadmkt).total_minted_k -
             global<GlobalMintState>(@deadmkt).circulating_k) &&
            (global<GlobalMintState>(@deadmkt).total_minted_k -
             global<GlobalMintState>(@deadmkt).circulating_k) ==
            (global<GlobalMintState>(@deadmkt).total_minted_t -
             global<GlobalMintState>(@deadmkt).circulating_t);

        // INVARIANT 3: Circulating never exceeds total minted
        invariant [global] exists<GlobalMintState>(@deadmkt) ==>
            global<GlobalMintState>(@deadmkt).circulating_m <=
                global<GlobalMintState>(@deadmkt).total_minted_m;
        invariant [global] exists<GlobalMintState>(@deadmkt) ==>
            global<GlobalMintState>(@deadmkt).circulating_k <=
                global<GlobalMintState>(@deadmkt).total_minted_k;
        invariant [global] exists<GlobalMintState>(@deadmkt) ==>
            global<GlobalMintState>(@deadmkt).circulating_t <=
                global<GlobalMintState>(@deadmkt).total_minted_t;

        // INVARIANT 4: Valid global state enum
        invariant [global] exists<GlobalMintState>(@deadmkt) ==>
            global<GlobalMintState>(@deadmkt).state <= 3;

        // INVARIANT 5: Treasury and PendingMintEscrow always exist together
        invariant [global] exists<Treasury>(@deadmkt) ==
            exists<PendingMintEscrow>(@deadmkt);

        // INVARIANT 6: GlobalMintState always exists if Treasury exists
        invariant [global] exists<Treasury>(@deadmkt) ==
            exists<GlobalMintState>(@deadmkt);

        // INVARIANT 7: LockConfig always exists if Treasury exists
        invariant [global] exists<Treasury>(@deadmkt) ==
            exists<LockConfig>(@deadmkt);

        // INVARIANT 7b: MintConfig always exists if Treasury exists
        invariant [global] exists<Treasury>(@deadmkt) ==
            exists<MintConfig>(@deadmkt);

        // INVARIANT 8: Lock duration bounds are sane
        invariant [global] exists<LockConfig>(@deadmkt) ==>
            global<LockConfig>(@deadmkt).min_lock_duration_secs >= 1;
        invariant [global] exists<LockConfig>(@deadmkt) ==>
            global<LockConfig>(@deadmkt).max_lock_duration_secs >=
                global<LockConfig>(@deadmkt).min_lock_duration_secs;

        // INVARIANT 9: VDRF_PENDING implies valid trigger address
        invariant [global] exists<GlobalMintState>(@deadmkt) ==>
            (global<GlobalMintState>(@deadmkt).state == 1) ==>
                global<GlobalMintState>(@deadmkt).pending_trigger_address != @0x0;

        // INVARIANT 10: VDRF_PENDING implies trigger SUPRA > 0
        invariant [global] exists<GlobalMintState>(@deadmkt) ==>
            (global<GlobalMintState>(@deadmkt).state == 1) ==>
                global<GlobalMintState>(@deadmkt).pending_trigger_supra > 0;
    }

    // ================================================================
    // init_module
    // ================================================================

    spec init_module {
        requires !exists<Treasury>(@deadmkt);
        requires !exists<PendingMintEscrow>(@deadmkt);
        requires !exists<GlobalMintState>(@deadmkt);
        requires !exists<LockConfig>(@deadmkt);
        requires !exists<TokenCaps>(@deadmkt);
        requires !exists<MintConfig>(@deadmkt);
        requires !exists<LockVault>(@deadmkt);

        ensures exists<Treasury>(@deadmkt);
        ensures exists<PendingMintEscrow>(@deadmkt);
        ensures exists<GlobalMintState>(@deadmkt);
        ensures exists<LockConfig>(@deadmkt);
        ensures exists<TokenCaps>(@deadmkt);
        ensures exists<MintConfig>(@deadmkt);
        ensures exists<LockVault>(@deadmkt);

        ensures global<GlobalMintState>(@deadmkt).state == 0;
        ensures global<GlobalMintState>(@deadmkt).current_period_end == 0;
        ensures global<GlobalMintState>(@deadmkt).current_hold_duration == 0;
        ensures global<GlobalMintState>(@deadmkt).block_end == 0;
        ensures global<GlobalMintState>(@deadmkt).rotation_index == 0;
        ensures global<GlobalMintState>(@deadmkt).pending_trigger_address == @0x0;
        ensures global<GlobalMintState>(@deadmkt).pending_trigger_supra == 0;
        ensures global<GlobalMintState>(@deadmkt).total_minted_m == 0;
        ensures global<GlobalMintState>(@deadmkt).total_minted_k == 0;
        ensures global<GlobalMintState>(@deadmkt).total_minted_t == 0;
        ensures global<GlobalMintState>(@deadmkt).circulating_m == 0;
        ensures global<GlobalMintState>(@deadmkt).circulating_k == 0;
        ensures global<GlobalMintState>(@deadmkt).circulating_t == 0;

        ensures global<LockConfig>(@deadmkt).min_lock_duration_secs == 3600;
        ensures global<LockConfig>(@deadmkt).max_lock_duration_secs == 2592000;

        // MintConfig production defaults
        ensures global<MintConfig>(@deadmkt).first_mint_hold_secs == 691200;
        ensures global<MintConfig>(@deadmkt).vdrf_timeout_blocks == 100;
        ensures global<MintConfig>(@deadmkt).block_base_duration_secs == 518400;
        ensures global<MintConfig>(@deadmkt).rotation_hour_step == 10800;
        ensures global<MintConfig>(@deadmkt).vdrf_enabled == false;
    }

    // ================================================================
    // validate_amounts
    // ================================================================

    spec validate_amounts {
        aborts_if m == 0 || k == 0 || t == 0;
        aborts_if (m + k + t) % 1000000 != 0; // 10 tokens = 1_000_000 base units
        // Base ratio and delta ratio checks also abort on violation.
    }

    // ================================================================
    // request_mint
    // ================================================================

    spec request_mint {
        let caller_addr = signer::address_of(caller);
        let gs = global<GlobalMintState>(@deadmkt);

        aborts_if !escrow::is_registered(caller_addr);

        aborts_if exists<NftMintState>(caller_addr) &&
            option::is_some(global<NftMintState>(caller_addr).pending_mint);

        // Circulating supply unchanged (tokens not minted until claim)
        ensures global<GlobalMintState>(@deadmkt).circulating_m ==
            old(global<GlobalMintState>(@deadmkt).circulating_m);
        ensures global<GlobalMintState>(@deadmkt).circulating_k ==
            old(global<GlobalMintState>(@deadmkt).circulating_k);
        ensures global<GlobalMintState>(@deadmkt).circulating_t ==
            old(global<GlobalMintState>(@deadmkt).circulating_t);
    }

    // ================================================================
    // process_roll
    //
    // Processes VDRF roll result (1-7). Uses conditional return
    // (not assert) for Gap C race condition safety.
    // ================================================================

    spec process_roll {
        // If state was VDRF_PENDING: transitions to OPEN or BLOCKED
        ensures old(global<GlobalMintState>(@deadmkt).state) == 1 ==>
            (global<GlobalMintState>(@deadmkt).state == 2 ||
             global<GlobalMintState>(@deadmkt).state == 3);

        // Trigger fields cleared after processing
        ensures old(global<GlobalMintState>(@deadmkt).state) == 1 ==>
            global<GlobalMintState>(@deadmkt).pending_trigger_address == @0x0 &&
            global<GlobalMintState>(@deadmkt).pending_trigger_supra == 0;

        // Circulating unchanged (no tokens minted in callback)
        ensures global<GlobalMintState>(@deadmkt).circulating_m ==
            old(global<GlobalMintState>(@deadmkt).circulating_m);
        ensures global<GlobalMintState>(@deadmkt).circulating_k ==
            old(global<GlobalMintState>(@deadmkt).circulating_k);
        ensures global<GlobalMintState>(@deadmkt).circulating_t ==
            old(global<GlobalMintState>(@deadmkt).circulating_t);
    }

    // ================================================================
    // cancel_pending_mint
    // ================================================================

    spec cancel_pending_mint {
        let caller_addr = signer::address_of(caller);
        let gs = global<GlobalMintState>(@deadmkt);

        aborts_if gs.state != 1;
        aborts_if gs.pending_trigger_address != caller_addr;
        aborts_if block::get_current_block_height() < gs.pending_since + 100;

        ensures global<GlobalMintState>(@deadmkt).state == 0;
        ensures global<GlobalMintState>(@deadmkt).pending_trigger_address == @0x0;
        ensures global<GlobalMintState>(@deadmkt).pending_trigger_supra == 0;
    }

    // ================================================================
    // claim_mint
    //
    // SPEC CONSTRAINT: does NOT read GlobalMintState for hold check.
    // Reads only PendingMint.claimable_at. (Gap D)
    // ================================================================

    spec claim_mint {
        let caller_addr = signer::address_of(caller);

        aborts_if !exists<NftMintState>(caller_addr);
        aborts_if !option::is_some(
            global<NftMintState>(caller_addr).pending_mint);

        let pending = option::borrow(global<NftMintState>(caller_addr).pending_mint);
        aborts_if timestamp::now_seconds() < pending.claimable_at;

        ensures global<GlobalMintState>(@deadmkt).circulating_m ==
            old(global<GlobalMintState>(@deadmkt).circulating_m) + pending.m_amount;
        ensures global<GlobalMintState>(@deadmkt).circulating_k ==
            old(global<GlobalMintState>(@deadmkt).circulating_k) + pending.k_amount;
        ensures global<GlobalMintState>(@deadmkt).circulating_t ==
            old(global<GlobalMintState>(@deadmkt).circulating_t) + pending.t_amount;

        ensures global<GlobalMintState>(@deadmkt).total_minted_m ==
            old(global<GlobalMintState>(@deadmkt).total_minted_m) + pending.m_amount;
        ensures global<GlobalMintState>(@deadmkt).total_minted_k ==
            old(global<GlobalMintState>(@deadmkt).total_minted_k) + pending.k_amount;
        ensures global<GlobalMintState>(@deadmkt).total_minted_t ==
            old(global<GlobalMintState>(@deadmkt).total_minted_t) + pending.t_amount;

        ensures !option::is_some(global<NftMintState>(caller_addr).pending_mint);
        ensures global<NftMintState>(caller_addr).first_mint_completed == true;
    }

    // ================================================================
    // burn_mkt
    //
    // Does NOT require escrow registration. Anyone with equal
    // triples in wallet can burn for SUPRA.
    // ================================================================

    spec burn_mkt {
        let caller_addr = signer::address_of(caller);

        aborts_if burn_amount == 0;
        // FA balance checks: caller must hold burn_amount of each token.
        // Cannot express FA primary_fungible_store::balance in spec.
        // Verified in tests: TK-22 (insufficient), TK-20 (full burn).

        ensures global<GlobalMintState>(@deadmkt).circulating_m ==
            old(global<GlobalMintState>(@deadmkt).circulating_m) - burn_amount;
        ensures global<GlobalMintState>(@deadmkt).circulating_k ==
            old(global<GlobalMintState>(@deadmkt).circulating_k) - burn_amount;
        ensures global<GlobalMintState>(@deadmkt).circulating_t ==
            old(global<GlobalMintState>(@deadmkt).circulating_t) - burn_amount;

        ensures global<GlobalMintState>(@deadmkt).total_minted_m ==
            old(global<GlobalMintState>(@deadmkt).total_minted_m);
        ensures global<GlobalMintState>(@deadmkt).total_minted_k ==
            old(global<GlobalMintState>(@deadmkt).total_minted_k);
        ensures global<GlobalMintState>(@deadmkt).total_minted_t ==
            old(global<GlobalMintState>(@deadmkt).total_minted_t);
    }

    // ================================================================
    // lock_tokens
    //
    // Physically withdraws FA from caller's primary store and deposits
    // to LockVault resource account. Tokens are custodied until unlock.
    // ================================================================

    spec lock_tokens {
        let caller_addr = signer::address_of(caller);
        let lock_config = global<LockConfig>(@deadmkt);

        aborts_if !escrow::is_registered(caller_addr);
        aborts_if symbol > 2;
        aborts_if amount == 0;
        aborts_if min_duration_secs < lock_config.min_lock_duration_secs;
        aborts_if min_duration_secs > lock_config.max_lock_duration_secs;

        ensures exists<TokenVault>(caller_addr);
    }

    // ================================================================
    // unlock_tokens
    //
    // Physically withdraws FA from LockVault resource account and
    // deposits to caller's primary store (wallet). Always returns
    // to wallet regardless of registration status.
    // ================================================================

    spec unlock_tokens {
        let caller_addr = signer::address_of(caller);

        aborts_if !exists<TokenVault>(caller_addr);

        let vault = global<TokenVault>(caller_addr);
        aborts_if lock_index >= len(vault.locks);

        let lock = vault.locks[lock_index];
        aborts_if lock.claimed;
        aborts_if timestamp::now_seconds() < lock.minimum_unlock_at;
    }

    // ================================================================
    // update_lock_config
    // ================================================================

    spec update_lock_config {
        aborts_if signer::address_of(admin) != pool_config::get_admin();
        aborts_if min_lock_duration_secs < 1;
        aborts_if max_lock_duration_secs < min_lock_duration_secs;

        ensures global<LockConfig>(@deadmkt).min_lock_duration_secs == min_lock_duration_secs;
        ensures global<LockConfig>(@deadmkt).max_lock_duration_secs == max_lock_duration_secs;
    }

    // ================================================================
    // update_mint_config
    // ================================================================

    spec update_mint_config {
        aborts_if signer::address_of(admin) != pool_config::get_admin();
        aborts_if vdrf_timeout_blocks < 1;
        aborts_if block_base_duration_secs < 1;
        aborts_if rotation_hour_step < 1;

        ensures global<MintConfig>(@deadmkt).first_mint_hold_secs == first_mint_hold_secs;
        ensures global<MintConfig>(@deadmkt).vdrf_timeout_blocks == vdrf_timeout_blocks;
        ensures global<MintConfig>(@deadmkt).block_base_duration_secs == block_base_duration_secs;
        ensures global<MintConfig>(@deadmkt).rotation_hour_step == rotation_hour_step;
        ensures global<MintConfig>(@deadmkt).vdrf_enabled == vdrf_enabled;
    }

    // ================================================================
    // vdrf_callback
    //
    // Called by Supra VRF system. Verifies callback, extracts roll,
    // delegates to process_roll. Graceful no-op via process_roll
    // if cancel already ran (Gap C).
    // ================================================================

    spec vdrf_callback {
        // Verified by supra_vrf::verify_callback before processing.
        // Roll extracted as (random_number % 7) + 1.
        // Delegates to process_roll -- see that spec for postconditions.
    }

    // ================================================================
    // admin_trigger_roll
    //
    // Testnet fallback. Admin-only. Hash-based pseudo-random.
    // Not cryptographically secure -- replace with real VDRF.
    // ================================================================

    spec admin_trigger_roll {
        aborts_if signer::address_of(admin) != pool_config::get_admin();
        aborts_if global<GlobalMintState>(@deadmkt).state != 1; // VDRF_PENDING
        // Delegates to process_roll -- see that spec for postconditions.
    }

    // ================================================================
    // safe_deregister
    //
    // Wrapper that enforces token-level guards before deregistration.
    // Avoids circular dependency: tokens calls escrow, not reverse.
    // ================================================================

    spec safe_deregister {
        let trustee_addr = nft::get_trustee_address(nft_id);

        // Aborts if trustee has unclaimed pending mint
        // Aborts if trustee is VDRF trigger minter
        // Aborts if trustee has active locks
        // Also aborts with any escrow::deregister_trader abort conditions
    }

    // ================================================================
    // View functions
    // ================================================================

    spec get_mint_state {
        ensures result_1 == global<GlobalMintState>(@deadmkt).state;
        ensures result_2 == global<GlobalMintState>(@deadmkt).current_period_end;
        ensures result_3 == global<GlobalMintState>(@deadmkt).current_hold_duration;
        ensures result_4 == global<GlobalMintState>(@deadmkt).block_end;
        ensures result_5 == global<GlobalMintState>(@deadmkt).rotation_index;
    }

    spec get_mint_config {
        ensures result_1 == global<MintConfig>(@deadmkt).first_mint_hold_secs;
        ensures result_2 == global<MintConfig>(@deadmkt).vdrf_timeout_blocks;
        ensures result_3 == global<MintConfig>(@deadmkt).block_base_duration_secs;
        ensures result_4 == global<MintConfig>(@deadmkt).rotation_hour_step;
        ensures result_5 == global<MintConfig>(@deadmkt).vdrf_enabled;
    }

    spec get_circulating_supply {
        ensures result_1 == global<GlobalMintState>(@deadmkt).circulating_m;
        ensures result_2 == global<GlobalMintState>(@deadmkt).circulating_k;
        ensures result_3 == global<GlobalMintState>(@deadmkt).circulating_t;
    }

    spec get_total_minted {
        ensures result_1 == global<GlobalMintState>(@deadmkt).total_minted_m;
        ensures result_2 == global<GlobalMintState>(@deadmkt).total_minted_k;
        ensures result_3 == global<GlobalMintState>(@deadmkt).total_minted_t;
    }

    spec is_minting_open {
        let gs = global<GlobalMintState>(@deadmkt);
        ensures result == (gs.state == 2 &&
            timestamp::now_seconds() <= gs.current_period_end);
    }

    spec get_nft_mint_state {
        ensures !exists<NftMintState>(addr) ==>
            (result_1 == false && result_2 == false);
        ensures exists<NftMintState>(addr) ==>
            result_1 == global<NftMintState>(addr).first_mint_completed &&
            result_2 == option::is_some(global<NftMintState>(addr).pending_mint);
    }

    spec get_metadata_address {
        aborts_if symbol > 2;
    }
}
