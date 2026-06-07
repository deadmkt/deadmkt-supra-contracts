/// exits -- Burn-exit orchestrator (AOE4 + AOE10)
///
/// Hosts request_burn_pair + execute_burn_pair. Lives separately from nft.move
/// to avoid module dependency cycles: nft<->tokens and nft<->escrow would
/// not compile if execute_burn_pair were placed in nft.move (Move rejects
/// cyclic module deps).
///
/// Dep direction: exits -> nft, escrow, tokens, pool_config, ops_treasury.
/// Nothing imports exits (it is the protocol's top-level orchestrator).
///
/// Refund formula (rev4):
///   if N_active < 5 AND now < cohort_started_at + 86_400:
///     abort E_BOOTSTRAP_LOCKOUT
///   if N_active_before_burn == 1:
///     refund = treasury_balance              // last-NFT carve-out (uncapped)
///   else:
///     max_refund = mint_fee * max_refund_bps / 10_000      // rev5: AOE5 cap
///     decay      = tenure_secs * decay_per_period / decay_period_secs
///     nominal    = max(0, max_refund - decay)
///     pro_rata   = treasury_balance / N_active_before_burn
///     refund     = min(nominal, pro_rata)
///
/// rev5 (2026-NN-NN): refund cap. nominal starts at max_refund (default
/// 95% of mint_fee = 950 SUPRA at default mint_fee) instead of mint_fee,
/// then decays. A day-0 mint-and-burn costs (1 - max_refund_bps/10_000)
/// of mint_fee (= 50 SUPRA at defaults). Flips are unprofitable at any
/// tenure. Last-NFT carve-out remains uncapped so wind-down still drains
/// cleanly.
///
/// Two payout destinations:
///   - Mint-fee refund (from ops_treasury)    -> sponsor
///   - Leftover-token-burn-to-SUPRA           -> beneficiary
///
/// Bootstrap lockout: every cohort gets a 24-hour window to reach N >= 5
/// before any burns are allowed (cohort_started_at resets on N: 0 -> 1
/// transition in nft::mint_pair). Protects donor-bootstrap from
/// arbitrage via the last-NFT carve-out.
module deadmkt::exits {

    use std::signer;
    use std::error;

    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::timestamp;
    use supra_framework::event;

    use deadmkt::nft;
    use deadmkt::escrow;
    use deadmkt::tokens;
    use deadmkt::pool_config;
    use deadmkt::ops_treasury;

    // ================================================================
    // Error codes
    // ================================================================

    const E_NOT_BENEFICIARY: u64 = 1;          // request: signer doesn't hold beneficiary NFT
    const E_ALREADY_BURNING: u64 = 2;          // request: burn already requested
    const E_NOT_BURNING: u64 = 3;              // execute: no outstanding request
    const E_ALREADY_BURNED: u64 = 4;           // execute: registry.burned already contains nft_id
    const E_NOT_TRUSTEE_OR_INACTIVE: u64 = 5;  // execute: caller not trustee and trustee still active
    const E_BURN_COOLDOWN: u64 = 6;            // R51: cooldown not elapsed since deregistration
    const E_BOOTSTRAP_LOCKOUT: u64 = 7;        // cohort < 5 NFTs and < 1 day old
    const E_NFT_NOT_FOUND: u64 = 8;
    const E_PENDING_MINT_ACTIVE: u64 = 9;      // execute: trustee has unclaimed PendingMint
                                               // (would orphan token-backing SUPRA in
                                               // PendingMintEscrow). Trustee must wait for
                                               // hold to expire and claim_mint first, or
                                               // call cancel_pending_mint if still in the
                                               // dVRF-pending window.

    // ================================================================
    // Constants
    // ================================================================

    /// Bootstrap lockout: minimum N to allow burns during the grace window.
    const BOOTSTRAP_N_THRESHOLD: u64 = 5;
    const BPS_DENOMINATOR: u64 = 10_000;       // basis-points denominator (100% = 10_000 bps)

    /// Bootstrap lockout: grace window in seconds (24 hours).
    const BOOTSTRAP_GRACE_SECS: u64 = 86_400;

    // ================================================================
    // Events
    // ================================================================

    #[event]
    struct BurnRequested has drop, store {
        nft_id: u64,
        beneficiary: address,
        requested_at_batch: u64,
        timestamp: u64,
    }

    #[event]
    struct BurnExecuted has drop, store {
        nft_id: u64,
        executor: address,              // who called execute (trustee or fallback caller)
        sponsor: address,
        beneficiary: address,
        refund_supra: u64,              // amount paid from ops_treasury to sponsor
        treasury_before: u64,
        treasury_after: u64,
        active_nfts_before_burn: u64,
        supra_to_beneficiary: u64,      // total SUPRA from token-burn at execute
        is_fallback: bool,              // true if executed via is_active==false path
        is_last_nft: bool,              // true if N==1 carve-out fired
        nominal_refund: u64,            // what the time-decay formula would have paid (pre-cap)
        timestamp: u64,
    }

    // ================================================================
    // Entry: request_burn_pair
    // ================================================================

    /// Beneficiary requests that their NFT pair be burned.
    ///
    /// This is a commitment, not a reservation: there is no cancel path.
    /// The trustee (or, if the trustee has been reaped, anyone) calls
    /// execute_burn_pair at a later time to actually perform the burn.
    ///
    /// The beneficiary still has access to claim_all_as_supra +
    /// rushed_withdrawal_as_supra during the request-execute gap if they
    /// want to extract token escrow earlier; the burn-exit doesn't lock
    /// those out.
    public entry fun request_burn_pair(beneficiary: &signer, nft_id: u64) {
        let beneficiary_addr = signer::address_of(beneficiary);
        let now = timestamp::now_seconds();

        assert!(
            nft::get_beneficiary(nft_id) == beneficiary_addr,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        assert!(
            !nft::is_burn_requested(nft_id),
            error::invalid_state(E_ALREADY_BURNING)
        );

        let batch = pool_config::get_current_batch_id();
        nft::set_burn_requested(nft_id, batch);

        event::emit(BurnRequested {
            nft_id,
            beneficiary: beneficiary_addr,
            requested_at_batch: batch,
            timestamp: now,
        });
    }

    // ================================================================
    // Entry: execute_burn_pair
    // ================================================================

    /// Execute the burn. Two paths:
    ///   - Trustee path: signer's address matches the registered trustee.
    ///   - Fallback path: trustee has been reaped (is_active(nft_id) == false);
    ///     any signer can call ("death-of-parent" safety valve).
    public entry fun execute_burn_pair(caller: &signer, nft_id: u64) {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        // ---- 1. Outstanding-request + not-already-burned ----

        assert!(
            nft::is_burn_requested(nft_id),
            error::invalid_state(E_NOT_BURNING)
        );
        assert!(
            !nft::is_burned(nft_id),
            error::invalid_state(E_ALREADY_BURNED)
        );

        // ---- 2. Bootstrap lockout (before any other gating) ----

        let n_now = pool_config::get_live_nft_count();
        let cohort_started_at = nft::get_cohort_started_at();
        if (n_now < BOOTSTRAP_N_THRESHOLD &&
            now < cohort_started_at + BOOTSTRAP_GRACE_SECS) {
            abort error::permission_denied(E_BOOTSTRAP_LOCKOUT)
        };

        // ---- 3. Path determination ----

        let trustee_addr = nft::get_trustee_address(nft_id);
        let is_fallback = if (caller_addr == trustee_addr) {
            false
        } else {
            // Fallback path requires the trustee to have been reaped.
            assert!(
                !escrow::is_active(nft_id),
                error::permission_denied(E_NOT_TRUSTEE_OR_INACTIVE)
            );
            true
        };

        // ---- 3b. Pending-mint guard (rev6) ----
        //
        // If the trustee triggered a token mint but never claimed it, its
        // SUPRA backing sits in tokens::PendingMintEscrow keyed to a
        // PendingMint record at trustee_addr. destroy_pair would not touch
        // that record, and a post-burn claim_mint would abort inside
        // escrow::deposit (WithdrawalConfig torn down by deregister_for_exit,
        // is_trustee returns false) -- stranding the SUPRA permanently.
        //
        // Block the exit until the trustee resolves the pending mint:
        //   - if still in the dVRF-pending window: cancel_pending_mint
        //   - if past hold: claim_mint
        // Either path drains PendingMintEscrow cleanly.
        assert!(
            !tokens::has_pending_mint(trustee_addr),
            error::invalid_state(E_PENDING_MINT_ACTIVE)
        );

        // ---- 4. R51 burn cooldown carry-forward ----

        if (nft::was_deregistered(nft_id)) {
            let dereg_time = nft::get_dereg_time(nft_id);
            let (cooldown_secs, _admin) = nft::get_nft_config();
            assert!(
                now >= dereg_time + cooldown_secs,
                error::permission_denied(E_BURN_COOLDOWN)
            );
        };

        // ---- 5. Token sweep (drains escrow, sends SUPRA to beneficiary) ----

        let beneficiary_addr = nft::get_beneficiary(nft_id);
        let supra_to_beneficiary = tokens::burn_to_supra_for_exit(nft_id, beneficiary_addr);

        // ---- 6. Escrow deregister (single decrement site for live_nft_count) ----

        escrow::deregister_for_exit(nft_id);

        // ---- 7. Compute refund ----
        // Snapshot AFTER deregister so N reflects the -1.

        let treasury_addr = ops_treasury::get_ops_treasury_address();
        let treasury_before = coin::balance<SupraCoin>(treasury_addr);
        // n_before = N as it was BEFORE deregister_for_exit (i.e., counting this NFT).
        let live_after = pool_config::get_live_nft_count();
        let n_before = live_after + 1;

        let is_last_nft = n_before == 1;
        let mint_fee = ops_treasury::get_mint_fee();
        let decay_per_period = ops_treasury::get_decay_per_period();
        let decay_period_secs = ops_treasury::get_decay_period_secs();
        let max_refund_bps = ops_treasury::get_max_refund_bps();

        let mint_ts = nft::get_mint_timestamp(nft_id);
        let tenure_secs = if (now > mint_ts) { now - mint_ts } else { 0 };
        let total_decay = (tenure_secs * decay_per_period) / decay_period_secs;
        // rev5: cap starts at max_refund (= mint_fee * bps / 10_000), not mint_fee.
        let max_refund = (mint_fee * max_refund_bps) / BPS_DENOMINATOR;
        let nominal = if (total_decay >= max_refund) { 0 } else { max_refund - total_decay };

        let refund = if (is_last_nft) {
            treasury_before     // last-NFT carve-out uncapped, drains residual
        } else {
            let pro_rata = treasury_before / n_before;
            if (nominal < pro_rata) { nominal } else { pro_rata }
        };

        // ---- 8. Pay the refund ----

        let sponsor_addr = nft::get_sponsor(nft_id);
        ops_treasury::process_burn_refund(sponsor_addr, refund);

        // ---- 9. Destroy NFTs + mark burned ----

        nft::destroy_pair(nft_id);

        // ---- 10. Emit event ----

        let treasury_after = coin::balance<SupraCoin>(treasury_addr);
        event::emit(BurnExecuted {
            nft_id,
            executor: caller_addr,
            sponsor: sponsor_addr,
            beneficiary: beneficiary_addr,
            refund_supra: refund,
            treasury_before,
            treasury_after,
            active_nfts_before_burn: n_before,
            supra_to_beneficiary,
            is_fallback,
            is_last_nft,
            nominal_refund: nominal,
            timestamp: now,
        });
    }

    // ================================================================
    // View: preview_burn_refund
    // ================================================================

    /// Live computation of what `execute_burn_pair` would pay if it ran now.
    /// Reflects bootstrap lockout (returns 0 if locked out), the carve-out
    /// (returns treasury_balance if N==1), and the time-decay + pro-rata
    /// combo for the normal case.
    ///
    /// Does NOT mutate state. Safe to call as a view.
    #[view]
    public fun preview_burn_refund(nft_id: u64): u64 {
        // Bootstrap lockout makes "what would I get" undefined; surface 0.
        let n_now = pool_config::get_live_nft_count();
        let cohort_started_at = nft::get_cohort_started_at();
        let now = timestamp::now_seconds();
        if (n_now < BOOTSTRAP_N_THRESHOLD &&
            now < cohort_started_at + BOOTSTRAP_GRACE_SECS) {
            return 0
        };

        let treasury_addr = ops_treasury::get_ops_treasury_address();
        let treasury = coin::balance<SupraCoin>(treasury_addr);
        let n_before = n_now;  // before this hypothetical burn

        if (n_before == 0) {
            return 0
        };
        if (n_before == 1) {
            return treasury
        };

        let mint_fee = ops_treasury::get_mint_fee();
        let decay_per_period = ops_treasury::get_decay_per_period();
        let decay_period_secs = ops_treasury::get_decay_period_secs();
        let max_refund_bps = ops_treasury::get_max_refund_bps();

        let mint_ts = nft::get_mint_timestamp(nft_id);
        let tenure_secs = if (now > mint_ts) { now - mint_ts } else { 0 };
        let total_decay = (tenure_secs * decay_per_period) / decay_period_secs;
        let max_refund = (mint_fee * max_refund_bps) / BPS_DENOMINATOR;
        let nominal = if (total_decay >= max_refund) { 0 } else { max_refund - total_decay };

        let pro_rata = treasury / n_before;
        if (nominal < pro_rata) { nominal } else { pro_rata }
    }

    // ================================================================
    // View helpers
    // ================================================================

    #[view]
    public fun get_bootstrap_n_threshold(): u64 { BOOTSTRAP_N_THRESHOLD }

    #[view]
    public fun get_bootstrap_grace_secs(): u64 { BOOTSTRAP_GRACE_SECS }

    /// True if the bootstrap lockout would block a burn right now.
    #[view]
    public fun is_bootstrap_locked(): bool {
        let n_now = pool_config::get_live_nft_count();
        let cohort_started_at = nft::get_cohort_started_at();
        let now = timestamp::now_seconds();
        n_now < BOOTSTRAP_N_THRESHOLD &&
            now < cohort_started_at + BOOTSTRAP_GRACE_SECS
    }
}
