/// exits.move -- Formal Specification (H7)
///
/// THE CONSOLIDATED LEMMA REGISTER for the DMKT14 hardening pass. These are
/// the fund-conservation and totality claims the whole keyburn case rests
/// on. Status 2026-07-06: unit-test-pinned + spec-documented; MECHANICAL
/// PROOF BLOCKED by two toolchain gaps (record in DRIFT_NOTES/H7 row):
///   (1) the supra_cli container has no Boogie/Z3 backend (prover reaches
///       condition generation, then "No boogie executable set");
///   (2) the Move prover rejects aptos_std::table's native functions in
///       specs, and escrow/nft/pool_config/settlement/tokens all hold Table
///       state -- proving them needs spec-level table abstractions or
///       module filtering (ops_treasury passes condition generation via
///       `prove --filter ops_treasury`).
///
/// Lemma register (owner in parens; unit-test pins in the test files):
///   (a) REFUND MONOTONICITY (exits/ops_treasury): no burn ever decreases
///       any other sponsor's achievable refund -- r <= T/N implies
///       (T - r) / (N - 1) >= T/N. Certifies refund fairness under zombie
///       dilution (F3/H3).
///   (b) RESOLVE COMPLETENESS (tokens/exits): after resolve_inactive,
///       has_pending_state(trustee) is false, modulo UNEXPIRED locks which
///       resolve waits out by design (H4). Pinned by exits_tests H4-4 /
///       tokens_tests T-TK-H4.
///   (c) REPORT/BURN PARTITION (pool_config/settlement/exits): both gates
///       read the ONE constant REPORT_WINDOW_BATCHES, and there exists NO
///       batch in which a report is still acceptable AND the burn gate
///       passes (H2; gives standard I7 formal meaning; W3). Pinned by the
///       paired boundary tests (report accepted at K / rejected at K+1;
///       burn aborts at stamp+K / passes at stamp+K+1).
///   (d) COUNTER SITES (nft): the unburned count has exactly one increment
///       site (mint_trustee_nft: total_minted) and one decrement site
///       (destroy_trustee_nft: burned_count) (H3).
///   (e) TERMINAL CLEANLINESS (escrow/tokens/nft): after burn_trustee_nft,
///       NO resource keyed to the member address holds value -- Escrow
///       destroyed, TokenVault destroyed, NftMintState destroyed,
///       TrusteeNFT destroyed (H5). Pinned by T-TK-H5a/b lemma-e asserts.
///   (f) NO EXIT-PATH OVERFLOW (tokens/exits): every exit-path multiply
///       uses u128 intermediates and asserts the u64 ceiling
///       (E_SUPRA_OVERFLOW) -- the conversion sum + peg, the triple burn,
///       the decay/cap refund math (F6/H5).
///
/// Base invariants (H7 targets for the mechanical pass):
///   - escrow ledger zero-sum: EscrowVault balance == sum of all Escrow
///     ledger entries per token;
///   - ops_treasury balance >= outstanding refund obligations
///     (min(nominal, treasury/N) makes insolvency impossible by
///     construction -- the feasibility verdict's load-bearing clamp);
///   - tokens circulating_x == total_minted_x - burned_x per token;
///   - no SignerCapability escapes module scope.
spec deadmkt::exits {

    spec module {
        // H7 spec pin: GRACE_WINDOW floor (> 0). H3: the bootstrap lockout
        // is purely temporal -- this window is the ONLY thing standing
        // between a fresh cohort's donated treasury and a sybil flip.
        invariant BOOTSTRAP_GRACE_SECS > 0;
    }

    // The quiet gate + blocked term + pending-state trio are asserted in
    // burn_trustee_nft's body; their boundary behavior is pinned by
    // exits_tests (H2-1..5) and the partition pair in settlement_tests.
    spec burn_trustee_nft {
        // Documentation-grade: full aborts_if enumeration deferred to the
        // mechanical pass (blocked -- see header).
        pragma aborts_if_is_partial = true;
    }

    spec resolve_inactive {
        pragma aborts_if_is_partial = true;
    }
}
