/// exits -- Burn-exit orchestrator (AOE4)
///
/// Hosts the single-call burn_trustee_nft (DMKT14: the two-step
/// request/execute collapsed into one trustee-signed call). Lives separately
/// from nft.move to avoid module dependency cycles: nft<->tokens and
/// nft<->escrow would not compile if the burn logic were placed in nft.move
/// (Move rejects cyclic module deps).
///
/// Dep direction: exits -> nft, escrow, tokens, pool_config, ops_treasury.
/// Nothing imports exits (it is the protocol's top-level orchestrator).
///
/// Refund formula (rev5 + H3):
///   N = UNBURNED count (nft::get_unburned_count = total_minted - burned) --
///   H3 replaced every exit-side use of the live (heartbeat) count: a reaped
///   or deregistered member still counts toward N until their terminal burn,
///   so a mass reap can no longer hand the first burner the whole treasury.
///
///   if now < cohort_started_at + 86_400:
///     abort E_BOOTSTRAP_LOCKOUT              // H3: purely temporal, no N-term
///   if N_unburned_before_burn == 1:
///     refund = treasury_balance              // last-NFT carve-out (uncapped)
///   else:
///     max_refund = mint_fee * max_refund_bps / 10_000      // rev5: AOE5 cap
///     decay      = tenure_secs * decay_per_period / decay_period_secs
///     nominal    = max(0, max_refund - decay)
///     pro_rata   = treasury_balance / N_unburned_before_burn
///     refund     = min(nominal, pro_rata)
///
/// rev5 (2026-05-31, AOE5): refund cap. nominal starts at max_refund (default
/// 95% of mint_fee = 950 SUPRA at default mint_fee) instead of mint_fee,
/// then decays. A day-0 mint-and-burn costs (1 - max_refund_bps/10_000)
/// of mint_fee (= 50 SUPRA at defaults). Flips are unprofitable at any
/// tenure. Last-NFT carve-out remains uncapped so wind-down still drains
/// cleanly.
///
/// Two payout destinations:
///   - Mint-fee refund (from ops_treasury)    -> sponsor (on-chain, immutable)
///   - Full-remainder conversion (H5: the ENTIRE escrow, per-token at the
///     peg -- not just the balanced triple)   -> recipient (payout, supplied
///                                               by the trustee per-call from
///                                               node config)
///
/// Fallback (death-of-parent): once is_abandoned(nft_id) is true (H2/H4: the
/// trustee is past every self-recovery window -- inactivity + the reactivate
/// grace for the registered, created_at + UNREGISTERED_GRACE for the never-
/// registered), anyone may call burn_trustee_nft. In that path the
/// caller-supplied recipient is IGNORED and the residual goes to the
/// on-chain trustee address, so a random executor cannot redirect it.
///
/// H2 quiet-period gate: burn requires (not blocked OR enforcement active)
/// AND no settlement participation within the last REPORT_WINDOW_BATCHES
/// batches. This REPLACES R51 (the deregister cooldown): the burn delay now
/// attaches to actual settlement activity, batch-denominated so burns
/// survive total network death, and reads the SAME constant as report
/// acceptance in settlement::report_commit_violation -- so there is no batch
/// in which a report is still acceptable and the burn gate passes.
///
/// H4 resolve_inactive: permissionless dead-trustee cleanup (pending mint /
/// dVRF trigger / expired locks) under the anti-theft rule -- all proceeds
/// forced to the trustee address. Gated on the same is_abandoned predicate
/// as the fallback burn: one threshold for ALL third-party intervention.
///
/// Bootstrap lockout (H3: PURELY TEMPORAL): no burns within 24 hours of
/// cohort start, unconditionally -- cohort_started_at re-arms only on an
/// unburned 0 -> 1 mint (genuine full wind-down). The old "N >= 5 clears
/// early" escape was sybil-purchasable under the unburned counter (five bare
/// mints bought early burns) and was DELETED; genesis-cohort flips wait the
/// full 24h (accepted cost). Protects donor-bootstrap from arbitrage via the
/// last-NFT carve-out.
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
    use deadmkt::settlement;

    // ================================================================
    // Error codes
    // ================================================================

    // 1, 2, 3 retired (were E_NOT_BENEFICIARY / E_ALREADY_BURNING /
    // E_NOT_BURNING -- DMKT14 removed the request step + beneficiary).
    // 6 retired (was E_BURN_COOLDOWN -- R51 deleted by H2; the quiet-period
    //   gate E_NOT_QUIET is the burn-delay mechanism now).
    // 9 retired (was E_PENDING_MINT_ACTIVE -- the pending-state trio now
    //   aborts inside tokens::assert_no_pending_state with tokens' specific
    //   codes: E_HAS_PENDING_MINT / E_IS_DVRF_TRIGGER / E_HAS_ACTIVE_LOCKS).
    const E_ALREADY_BURNED: u64 = 4;           // burn: registry.burned already contains nft_id
    const E_NOT_TRUSTEE_OR_INACTIVE: u64 = 5;  // burn: caller not trustee and trustee not abandoned
    const E_BOOTSTRAP_LOCKOUT: u64 = 7;        // cohort < 5 NFTs and < 1 day old
    const E_NFT_NOT_FOUND: u64 = 8;
    const E_NOT_QUIET: u64 = 10;               // H2: settled within the last REPORT_WINDOW_BATCHES
    const E_BLOCKED_GRACE: u64 = 11;           // H2: blocked, enforcement grace still running
    const E_NOT_ABANDONED: u64 = 12;           // H4: resolve_inactive target still recoverable
    const E_NOTHING_TO_RESOLVE: u64 = 13;      // H4: resolve_inactive found no clearable state

    // ================================================================
    // Constants
    // ================================================================

    const BPS_DENOMINATOR: u64 = 10_000;       // basis-points denominator (100% = 10_000 bps)

    /// Bootstrap lockout: grace window in seconds (24 hours). H3: time-only,
    /// no N-term anywhere in the gate (the count escape was deleted as
    /// sybil-purchasable). Floor: > 0 -- H7 spec pin (no update path).
    const BOOTSTRAP_GRACE_SECS: u64 = 86_400;

    // H4: InactiveResolved.cleared_kind values.
    const CLEARED_PENDING_MINT: u8 = 1;
    const CLEARED_DVRF_TRIGGER: u8 = 2;
    const CLEARED_EXPIRED_LOCKS: u8 = 3;

    // R1 (H3): preview_burn first-failing-gate codes, in EXACTLY the order
    // burn_trustee_nft checks them. 0 = burnable now. The node's burn
    // preflight + MR2 status `burnable`+reason consume this.
    const GATE_BURNABLE: u64 = 0;
    const GATE_ALREADY_BURNED: u64 = 1;
    const GATE_BOOTSTRAP_LOCKOUT: u64 = 2;
    const GATE_BLOCKED_GRACE: u64 = 3;
    const GATE_NOT_QUIET: u64 = 4;
    const GATE_PENDING_MINT: u64 = 5;
    const GATE_DVRF_TRIGGER: u64 = 6;
    const GATE_LOCKS: u64 = 7;

    // ================================================================
    // Events
    // ================================================================

    #[event]
    struct BurnExecuted has drop, store {
        nft_id: u64,
        executor: address,              // who called burn (trustee or fallback caller)
        sponsor: address,
        recipient: address,             // where the token-burn SUPRA was sent (payout, or trustee in fallback)
        refund_supra: u64,              // amount paid from ops_treasury to sponsor
        treasury_before: u64,
        treasury_after: u64,
        active_nfts_before_burn: u64,
        supra_to_recipient: u64,        // total SUPRA from token-burn at exit
        is_fallback: bool,              // true if executed via is_active==false path
        is_last_nft: bool,              // true if N==1 carve-out fired
        nominal_refund: u64,            // what the time-decay formula would have paid (pre-cap)
        timestamp: u64,
    }

    #[event]
    /// H4: emitted once per cleared kind by resolve_inactive (R3: H8's
    /// global known-event assertion requires every scenario to emit).
    struct InactiveResolved has drop, store {
        nft_id: u64,
        trustee: address,               // the resolved (abandoned) trustee
        cleared_kind: u8,               // 1=pending_mint, 2=dvrf_trigger, 3=expired_locks
        amount_returned: u64,           // SUPRA refunded (kinds 1-2) or token units unlocked (kind 3)
        caller: address,                // the janitor paying gas
        timestamp: u64,
    }

    // ================================================================
    // Entry: burn_trustee_nft
    // ================================================================

    /// Burn the trustee NFT in a single call (DMKT14). Two paths:
    ///   - Trustee path: signer's address matches the registered trustee.
    ///     The token-burn SUPRA goes to `recipient` (the node's payout addr).
    ///   - Fallback path: trustee has been reaped (is_active(nft_id) == false);
    ///     any signer can call ("death-of-parent" safety valve). The supplied
    ///     `recipient` is IGNORED and the residual goes to the on-chain trustee
    ///     address, so a random executor cannot redirect it.
    public entry fun burn_trustee_nft(caller: &signer, nft_id: u64, recipient: address) {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        // ---- 1. Not-already-burned ----

        assert!(
            !nft::is_burned(nft_id),
            error::invalid_state(E_ALREADY_BURNED)
        );

        // ---- 2. Bootstrap lockout (before any other gating) ----
        //
        // H3: purely temporal -- no burns within GRACE of cohort start,
        // regardless of N (the count escape was sybil-purchasable).
        let cohort_started_at = nft::get_cohort_started_at();
        if (now < cohort_started_at + BOOTSTRAP_GRACE_SECS) {
            abort error::permission_denied(E_BOOTSTRAP_LOCKOUT)
        };

        // ---- 3. Path determination ----

        let trustee_addr = nft::get_trustee_address(nft_id);
        let is_fallback = if (caller_addr == trustee_addr) {
            false
        } else {
            // Fallback path requires the trustee to be ABANDONED (H2/H4):
            // past every self-recovery window, not merely is_active==false.
            // One threshold for all third-party intervention -- the same
            // predicate gates resolve_inactive -- so no griefing window
            // exists inside the recovery grace or UNREGISTERED_GRACE.
            assert!(
                is_abandoned(nft_id),
                error::permission_denied(E_NOT_TRUSTEE_OR_INACTIVE)
            );
            true
        };

        // Token-burn SUPRA destination: the trustee chooses `recipient` (payout)
        // on the normal path; on the fallback path it is forced to the on-chain
        // trustee address so a random executor cannot redirect it.
        let payout = if (is_fallback) { trustee_addr } else { recipient };

        // ---- 4. Quiet-period gate (H2 -- REPLACES R51) ----
        //
        // Blocked term mirrors escrow R52: a blocked NFT is frozen during the
        // enforcement grace window (reporters' in-flight evidence window) but
        // exitable once enforcement is active. NEVER a flat !is_blocked --
        // post-keyburn unblock_nft is dead, so a permanent block would be a
        // permanently unburnable NFT, an unpayable sponsor refund, and a
        // permanent diluter of every treasury/N share. Enforcement activation
        // is purely batch-derived (verified 2026-07-06: pool_config reads the
        // stored enforcement_at_batch against the live batch id -- no action
        // or signer required), so this gate opens by itself post-keyburn (W1).
        if (pool_config::is_blocked(nft_id)) {
            assert!(
                pool_config::is_enforcement_active(nft_id),
                error::permission_denied(E_BLOCKED_GRACE)
            );
        };

        // Quiet clock: no settlement participation within the last
        // REPORT_WINDOW_BATCHES batches -- the SAME constant that bounds
        // report acceptance in settlement::report_commit_violation, so a
        // member cannot burn while a violation report against them is still
        // acceptable (H7 lemma c). Batch-denominated: burns survive total
        // network death. An absent stamp reads quiet (never-settled member
        // may burn -- W2). Heartbeats/deposits/claims do NOT touch the stamp:
        // staying alive while quiet-clocking toward exit is intended.
        assert!(
            pool_config::is_quiet(nft_id),
            error::invalid_state(E_NOT_QUIET)
        );

        // ---- 5. Pending-state gate (H4 -- the safe_deregister trio) ----
        //
        // H5 first drains EXPIRED-but-unclaimed locks back into escrow (the
        // conversion below picks them up), so the trio gate only blocks on
        // genuinely LIVE state: an unclaimed PendingMint (its SUPRA backing
        // sits in PendingMintEscrow and would strand -- rev6), the global
        // dVRF trigger (burning would strand the 6-in-7 roll outcome), or an
        // UNEXPIRED lock (the F4 wait-out -- a lock is a public market
        // supply signal and is never broken). A LIVING trustee resolves
        // these via claim_mint / cancel_pending_mint (dVRF trigger only) /
        // unlock_to_escrow; for the DEAD, resolve_inactive clears them
        // permissionlessly.
        if (tokens::has_expired_unclaimed_locks(trustee_addr)) {
            tokens::unlock_expired_for_resolve(trustee_addr);
        };
        tokens::assert_no_pending_state(trustee_addr);

        // ---- 6. Terminal conversion (H5: ENTIRE remainder, per-token) ----
        //
        // Converts every escrowed unit -- balanced or not -- at the fixed
        // peg and pays the payout address. Nothing is stranded; the old
        // min-triple sweep left any imbalanced remainder in a ghost escrow
        // that a same-address re-mint inherited.
        let supra_to_recipient = tokens::convert_full_remainder_for_exit(nft_id, payout);

        // ---- 7. Escrow deregister (single decrement site for live_nft_count) ----

        escrow::deregister_for_exit(nft_id);

        // ---- 7b. Terminal resource teardown (H5) ----
        //
        // Escrow destroyed outright (asserts every balance is zero); the
        // fully-claimed TokenVault destroyed with it. Together with the NFT
        // + NftMintState destruction below: after burn, NO resource keyed to
        // the member address holds value (H7 lemma e).
        escrow::destroy_escrow_for_exit(nft_id);
        tokens::destroy_token_vault_for_exit(trustee_addr);

        // ---- 8. Compute refund ----

        let treasury_addr = ops_treasury::get_ops_treasury_address();
        let treasury_before = coin::balance<SupraCoin>(treasury_addr);
        // H3: N = UNBURNED count. This NFT is destroyed at step 10, so the
        // count still includes it here -- no post-decrement +1 juggling, and
        // preview_burn_refund reads the IDENTICAL value (I9 reconciliation).
        let n_before = nft::get_unburned_count();

        let is_last_nft = n_before == 1;
        let mint_fee = ops_treasury::get_mint_fee();
        let decay_per_period = ops_treasury::get_decay_per_period();
        let decay_period_secs = ops_treasury::get_decay_period_secs();
        let max_refund_bps = ops_treasury::get_max_refund_bps();

        let mint_ts = nft::get_mint_timestamp(nft_id);
        let tenure_secs = if (now > mint_ts) { now - mint_ts } else { 0 };
        // Decay + cap math in u128 (F6 exit-path sweep; H7 lemma f). The
        // result is <= max_refund <= mint_fee, so the u64 cast is safe.
        let total_decay_128 = ((tenure_secs as u128) * (decay_per_period as u128))
            / (decay_period_secs as u128);
        // rev5: cap starts at max_refund (= mint_fee * bps / 10_000), not mint_fee.
        let max_refund_128 = ((mint_fee as u128) * (max_refund_bps as u128))
            / (BPS_DENOMINATOR as u128);
        let nominal = if (total_decay_128 >= max_refund_128) { 0 }
            else { ((max_refund_128 - total_decay_128) as u64) };

        let refund = if (is_last_nft) {
            treasury_before     // last-NFT carve-out uncapped, drains residual
        } else {
            let pro_rata = treasury_before / n_before;
            if (nominal < pro_rata) { nominal } else { pro_rata }
        };

        // ---- 9. Pay the refund ----

        let sponsor_addr = nft::get_sponsor(nft_id);
        ops_treasury::process_burn_refund(sponsor_addr, refund);

        // ---- 10. Destroy the NFT + mark burned + tear down mint state ----

        nft::destroy_trustee_nft(nft_id);

        // H4: destroy NftMintState so no resource remains that enables
        // burned-address dVRF interactions. Side effect ACCEPTED (F7 relief
        // valve): a re-mint at this address reads as a first mint again.
        tokens::destroy_mint_state_for_exit(trustee_addr);

        // ---- 11. Emit event ----

        let treasury_after = coin::balance<SupraCoin>(treasury_addr);
        event::emit(BurnExecuted {
            nft_id,
            executor: caller_addr,
            sponsor: sponsor_addr,
            recipient: payout,
            refund_supra: refund,
            treasury_before,
            treasury_after,
            active_nfts_before_burn: n_before,
            supra_to_recipient,
            is_fallback,
            is_last_nft,
            nominal_refund: nominal,
            timestamp: now,
        });
    }

    // ================================================================
    // H4: is_abandoned -- ONE threshold for ALL third-party intervention
    // ================================================================

    // W01004: `//` not `///` -- this Supra compiler cannot match a doc
    // comment placed above a #[view] attribute (same quirk as the
    // 2026-06-14 publish-build pass).
    //
    // Phase-complete abandonment predicate. Gates BOTH the fallback burn
    // (burn_trustee_nft with caller != trustee) and resolve_inactive, so no
    // griefing window exists inside any recovery grace:
    //   - Registered phase: past the inactivity/wind-down deadline PLUS
    //     REACTIVATE_GRACE_SECS (strict complement of escrow::reactivate's
    //     acceptance window -- see escrow::is_past_recovery).
    //   - Pre-registration phase (minted, never registered -- no
    //     WithdrawalConfig exists): now > created_at + UNREGISTERED_GRACE.
    //     created_at is the one timestamp every trustee has from second
    //     zero. Fresh unregistered mints are NOT judgeable inside the
    //     grace (closes the F8 hostile-burn front-run / join-griefing).
    //     A deregistered-not-burned ghost also lands here: its created_at
    //     is long past, so it is judgeable immediately -- same as under
    //     the pre-H2 is_active fallback gate.
    //   - Burned: never abandoned (nothing left to judge).
    #[view]
    public fun is_abandoned(nft_id: u64): bool {
        if (nft::is_burned(nft_id)) {
            return false
        };
        let trustee_addr = nft::get_trustee_address(nft_id);
        if (escrow::is_registered(trustee_addr)) {
            escrow::is_past_recovery(nft_id)
        } else {
            let now = timestamp::now_seconds();
            now > nft::get_mint_timestamp(nft_id) + nft::get_unregistered_grace_secs()
        }
    }

    // ================================================================
    // H4: resolve_inactive -- permissionless dead-trustee resolution
    // ================================================================

    /// Clear whichever pending token-layer state an ABANDONED trustee holds,
    /// under the anti-theft rule (all proceeds forced to the trustee
    /// address; the caller is a janitor paying gas, nothing more):
    ///   - personal PendingMint: SUPRA backing refunded trustee-ward
    ///   - global dVRF trigger: unwound (post-timeout), SUPRA refunded
    ///   - EXPIRED unclaimed locks: unlocked into the trustee's escrow,
    ///     where the burn conversion picks them up (H5). UNEXPIRED locks
    ///     are waited out -- a lock is a public market supply signal and is
    ///     never broken, not even for the dead (F4).
    /// After a full resolve, tokens::has_pending_state(trustee) is false
    /// (H7 lemma b) and the fallback burn can proceed.
    ///
    /// Calling this on an address with NOTHING to resolve aborts with
    /// E_NOTHING_TO_RESOLVE -- totality over the empty cell, never a silent
    /// success (W5). An address whose only pending state is an unexpired
    /// lock also aborts with E_NOTHING_TO_RESOLVE: there is nothing
    /// resolvable YET; retry after the lock expires.
    public entry fun resolve_inactive(caller: &signer, nft_id: u64) {
        let caller_addr = signer::address_of(caller);
        let now = timestamp::now_seconds();

        assert!(
            !nft::is_burned(nft_id),
            error::invalid_state(E_ALREADY_BURNED)
        );
        assert!(
            is_abandoned(nft_id),
            error::permission_denied(E_NOT_ABANDONED)
        );

        let trustee_addr = nft::get_trustee_address(nft_id);
        let cleared_any = false;

        if (tokens::has_pending_mint(trustee_addr)) {
            let amount = tokens::refund_pending_mint_for_resolve(trustee_addr);
            event::emit(InactiveResolved {
                nft_id,
                trustee: trustee_addr,
                cleared_kind: CLEARED_PENDING_MINT,
                amount_returned: amount,
                caller: caller_addr,
                timestamp: now,
            });
            cleared_any = true;
        };

        if (tokens::is_dvrf_trigger(trustee_addr)) {
            let amount = tokens::cancel_dvrf_trigger_for_resolve(trustee_addr);
            event::emit(InactiveResolved {
                nft_id,
                trustee: trustee_addr,
                cleared_kind: CLEARED_DVRF_TRIGGER,
                amount_returned: amount,
                caller: caller_addr,
                timestamp: now,
            });
            cleared_any = true;
        };

        if (tokens::has_expired_unclaimed_locks(trustee_addr)) {
            let amount = tokens::unlock_expired_for_resolve(trustee_addr);
            event::emit(InactiveResolved {
                nft_id,
                trustee: trustee_addr,
                cleared_kind: CLEARED_EXPIRED_LOCKS,
                amount_returned: amount,
                caller: caller_addr,
                timestamp: now,
            });
            cleared_any = true;
        };

        assert!(cleared_any, error::invalid_state(E_NOTHING_TO_RESOLVE));
    }

    // ================================================================
    // View: preview_burn_refund
    // ================================================================

    // Live computation of what burn_trustee_nft would pay if it ran now.
    // H3 (I9 reconciliation): reads the SAME N source as execute -- the
    // unburned count, which includes this NFT until its destruction -- so
    // preview == execute for reaped and deregistered NFTs too (the old
    // live-count version was off by one whenever the NFT wasn't in the
    // heartbeat registry). Returns 0 while the bootstrap lockout holds.
    //
    // Does NOT mutate state. Safe to call as a view.
    #[view]
    public fun preview_burn_refund(nft_id: u64): u64 {
        // Bootstrap lockout makes "what would I get" undefined; surface 0.
        let cohort_started_at = nft::get_cohort_started_at();
        let now = timestamp::now_seconds();
        if (now < cohort_started_at + BOOTSTRAP_GRACE_SECS) {
            return 0
        };

        let treasury_addr = ops_treasury::get_ops_treasury_address();
        let treasury = coin::balance<SupraCoin>(treasury_addr);
        // Same value execute's step 8 reads (this NFT still counts).
        let n_before = nft::get_unburned_count();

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
        // Same u128 math as execute (F6 sweep; H7 lemma f).
        let total_decay_128 = ((tenure_secs as u128) * (decay_per_period as u128))
            / (decay_period_secs as u128);
        let max_refund_128 = ((mint_fee as u128) * (max_refund_bps as u128))
            / (BPS_DENOMINATOR as u128);
        let nominal = if (total_decay_128 >= max_refund_128) { 0 }
            else { ((max_refund_128 - total_decay_128) as u64) };

        let pro_rata = treasury / n_before;
        if (nominal < pro_rata) { nominal } else { pro_rata }
    }

    // R1 (H3): preview TOTALITY -- the first burn gate that would fail,
    // checked in EXACTLY burn_trustee_nft's order (GATE_* consts), plus the
    // refund execute would pay. gate == GATE_BURNABLE (0) means a
    // trustee-path burn passes right now. Fallback-path eligibility
    // (is_abandoned) is caller-dependent and deliberately NOT part of this
    // view -- pair it with is_abandoned(nft_id) for the janitor preflight.
    // The GATE_LOCKS arm checks UNEXPIRED locks only (H5): the burn drains
    // expired-but-unclaimed entries into the conversion itself, so only a
    // live lock actually blocks.
    #[view]
    public fun preview_burn(nft_id: u64): (u64, u64) {
        if (nft::is_burned(nft_id)) {
            return (GATE_ALREADY_BURNED, 0)
        };
        let now = timestamp::now_seconds();
        if (now < nft::get_cohort_started_at() + BOOTSTRAP_GRACE_SECS) {
            return (GATE_BOOTSTRAP_LOCKOUT, 0)
        };
        if (pool_config::is_blocked(nft_id) &&
            !pool_config::is_enforcement_active(nft_id)) {
            return (GATE_BLOCKED_GRACE, 0)
        };
        if (!pool_config::is_quiet(nft_id)) {
            return (GATE_NOT_QUIET, 0)
        };
        let trustee_addr = nft::get_trustee_address(nft_id);
        if (tokens::has_pending_mint(trustee_addr)) {
            return (GATE_PENDING_MINT, 0)
        };
        if (tokens::is_dvrf_trigger(trustee_addr)) {
            return (GATE_DVRF_TRIGGER, 0)
        };
        if (tokens::has_unexpired_locks(trustee_addr)) {
            return (GATE_LOCKS, 0)
        };
        (GATE_BURNABLE, preview_burn_refund(nft_id))
    }

    // ================================================================
    // View helpers
    // ================================================================

    // H1b: full keyburn state in ONE RPC call -- any third party can verify
    // that all four admin identities are the sentinel. TWO-TIER STORY,
    // stated honestly: this view verifies CONTRACT identities; CODE
    // immutability is verified separately against the package registry (the
    // AOE6 upgrade-policy freeze); EOA-side privileges (the automation
    // owner) are contained-by-architecture per F7, not burned. The tokens
    // module has no admin of its own -- it gates on pool_config's, so four
    // sentinels cover all five modules with admin-gated entries.
    #[view]
    public fun keyburn_status(): (bool, bool, bool, bool) {
        (
            ops_treasury::is_admin_burned(),
            pool_config::is_admin_burned(),
            settlement::is_admin_burned(),
            nft::is_admin_burned(),
        )
    }

    // get_bootstrap_n_threshold removed (H3): the lockout has no N-term.

    #[view]
    public fun get_bootstrap_grace_secs(): u64 { BOOTSTRAP_GRACE_SECS }

    // True if the bootstrap lockout would block a burn right now.
    // H3: purely temporal.
    #[view]
    public fun is_bootstrap_locked(): bool {
        let cohort_started_at = nft::get_cohort_started_at();
        let now = timestamp::now_seconds();
        now < cohort_started_at + BOOTSTRAP_GRACE_SECS
    }
}
