/// ops_treasury.move -- Formal Specification (H7 reduced prove target)
///
/// This module is table-free and leaf-positioned (zero deadmkt imports), so
/// the prover can verify it -- EXCEPT fund_dvrf_subscription, which calls
/// the external supra_addr::deposit module (check_client_fund /
/// check_min_balance_client_v2 / deposit_fund_v2). Those natives have no
/// Boogie translation, so that one function is pragma-skipped; its gates are
/// covered by unit tests + the AOE5-M live measurement pass instead.
spec deadmkt::ops_treasury {

    spec module {
        // H6 floors as global invariants: once OpsTreasuryConfig exists,
        // the fossilizable-bad states are unrepresentable (asserted at both
        // init_module and update_config via assert_config_floors).
        invariant [global] exists<OpsTreasuryConfig>(@deadmkt) ==>
            global<OpsTreasuryConfig>(@deadmkt).decay_period_secs > 0;
        invariant [global] exists<OpsTreasuryConfig>(@deadmkt) ==>
            global<OpsTreasuryConfig>(@deadmkt).dvrf_top_up_amount > 0;
        invariant [global] exists<OpsTreasuryConfig>(@deadmkt) ==>
            global<OpsTreasuryConfig>(@deadmkt).decay_per_period <=
                global<OpsTreasuryConfig>(@deadmkt).mint_fee;
        invariant [global] exists<OpsTreasuryConfig>(@deadmkt) ==>
            global<OpsTreasuryConfig>(@deadmkt).max_refund_bps <= 10000;
    }

    // External supra_addr::deposit calls have no prover stubs.
    spec fund_dvrf_subscription {
        pragma verify = false;
    }

    // H1: burn_admin is one-way -- after it, the admin is the sentinel.
    spec burn_admin {
        ensures global<OpsTreasuryConfig>(@deadmkt).admin == @0x0;
    }
}
