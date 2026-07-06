/// exit_math -- pure refund arithmetic (H7 reduced prove target)
///
/// TABLE-FREE BY DESIGN: this module has zero deadmkt imports and no
/// resources, so the Move prover can verify it end-to-end (the Table-holding
/// modules cannot be proven -- aptos_std::table natives are rejected in
/// specs). The two functions here ARE the exit refund formula; exits.move
/// calls them from both burn_trustee_nft and preview_burn_refund, which also
/// removes the old duplicated inline math (I9: preview == execute by
/// construction).
///
/// What the prover certifies here (see exit_math spec blocks + H7 lemma
/// register in exits.spec.move):
///   - lemma (f), refund half: the decay/cap math NEVER aborts for any
///     inputs with decay_period_secs > 0 (all intermediates in u128; a u64
///     * u64 product always fits u128).
///   - the PRO-RATA CLAMP: capped_refund(nominal, treasury, n) <= treasury/n
///     for all inputs. Lemma (a) refund monotonicity is a one-line corollary:
///     if r <= T/N then r*N <= T, so (T-r)*N >= T*(N-1), i.e.
///     (T-r)/(N-1) >= T/N -- no burn ever lowers another sponsor's
///     achievable equal share.
module deadmkt::exit_math {

    const BPS_DENOMINATOR: u64 = 10_000;

    /// The rev5 nominal refund: max_refund = mint_fee * bps / 10_000,
    /// linearly decayed by tenure. All intermediates u128 (lemma f).
    /// Callers guarantee decay_period_secs > 0 (H6 floors it at both init
    /// and update in ops_treasury).
    public fun nominal_refund(
        mint_fee: u64,
        max_refund_bps: u64,
        tenure_secs: u64,
        decay_per_period: u64,
        decay_period_secs: u64,
    ): u64 {
        let total_decay_128 = ((tenure_secs as u128) * (decay_per_period as u128))
            / (decay_period_secs as u128);
        let max_refund_128 = ((mint_fee as u128) * (max_refund_bps as u128))
            / (BPS_DENOMINATOR as u128);
        if (total_decay_128 >= max_refund_128) { 0 }
        else { ((max_refund_128 - total_decay_128) as u64) }
    }

    /// The pro-rata clamp: min(nominal, treasury / n). The load-bearing
    /// sentence of the whole refund design -- insolvency is impossible by
    /// construction because no refund exceeds the equal share.
    /// Callers guarantee n > 0 (execute reads the unburned count with the
    /// burning NFT still counted; preview returns early at n == 0).
    public fun capped_refund(nominal: u64, treasury: u64, n: u64): u64 {
        let pro_rata = treasury / n;
        if (nominal < pro_rata) { nominal } else { pro_rata }
    }

    spec nominal_refund {
        // PROVER-FOUND precondition (first run, 2026-07-06): without the
        // bps cap, mint_fee * bps / 10^4 can exceed u64 and the final cast
        // aborts -- i.e. the H6 floor `max_refund_bps <= 10_000` (asserted
        // at ops_treasury init AND update) is LOAD-BEARING for burn
        // totality, not cosmetic. The prover surfaced this interplay
        // mechanically; the requires encodes it as this function's contract.
        requires max_refund_bps <= BPS_DENOMINATOR;
        // Lemma (f), refund half: given the bps cap, aborts ONLY on a zero
        // decay period -- proven for ALL inputs, not sampled: u64 products
        // fit u128, the subtraction is guarded, and the u64 cast is bounded
        // by max_refund <= mint_fee.
        aborts_if decay_period_secs == 0;
        // The rev5 cap holds universally: never more than bps of the fee.
        ensures result <= (mint_fee as u128) * (max_refund_bps as u128) / (BPS_DENOMINATOR as u128);
    }

    spec capped_refund {
        aborts_if n == 0;
        // THE PRO-RATA CLAMP (lemma (a)'s premise, proven for all inputs):
        ensures result <= treasury / n;
        ensures result <= nominal;
    }
}
