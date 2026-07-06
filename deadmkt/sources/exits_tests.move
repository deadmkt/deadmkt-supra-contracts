// exits.move -- Unit Tests
//
// Covers (DMKT14: single-call burn_trustee_nft, no request step, no beneficiary):
//   - bootstrap lockout (blocks during window, clears at 24h)
//   - burn_trustee_nft full flow (carve-out, decay refund, refund routing)
//   - H2 quiet-period gate (blocked-grace freeze, quiet-clock boundary,
//     never-settled burn, deregistered-burns-immediately -- R51 deleted)
//   - H4 dead-trustee resolution (is_abandoned phases, resolve_inactive
//     arms, pending-state trio at burn, NftMintState teardown)
//   - Last-NFT carve-out (refund = entire treasury balance)
//   - Decay formula at concrete tenure values
//   - View accessors
//
// What's not unit-tested:
//   - Token sweep with non-empty escrow (would need fungible-asset fixture
//     setup; the burn_to_supra_for_exit path is exercised via the
//     return-zero-on-empty-escrow case)
//   - Fallback path (caller != trustee, trustee reaped); requires
//     escrow's heartbeat-reap automation interaction, deferred to testnet
//   - dVRF top-up paths (need supra_addr::deposit state)
#[test_only]
module deadmkt::exits_tests {

    use std::signer;
    use std::vector;
    use std::string;

    use supra_framework::account;
    use supra_framework::block;
    use supra_framework::chain_id;
    use supra_framework::coin;
    use supra_framework::reconfiguration;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::timestamp;

    use deadmkt::exits;
    use deadmkt::nft;
    use deadmkt::ops_treasury;
    use deadmkt::pool_config;
    use deadmkt::escrow;
    use deadmkt::tokens;
    use deadmkt::settlement;

    const TRUSTEE_FUNDING: u64    = 1_000_000_000_000;     // 10,000 SUPRA
    const MINT_FEE: u64           = 100_000_000_000;       // 1,000 SUPRA (AOE5 default)
    const DECAY_PER_PERIOD: u64   = 5_000_000_000;         // 50 SUPRA
    const DECAY_PERIOD_SECS: u64  = 2_592_000;             // 30 days
    const BOOTSTRAP_GRACE_SECS: u64 = 86_400;              // 24 hours
    // Registered-arm abandonment horizon for the mint_and_register fixture:
    // holding_period 30 days + REACTIVATE_GRACE_SECS (2 days), + 1s strict.
    const ABANDONED_AFTER_SECS: u64 = 32 * 86_400 + 1;

    struct TestMintCap has key {
        mint_cap: coin::MintCapability<SupraCoin>,
    }

    fun dummy_pubkey(seed: u8): vector<u8> {
        let pubkey = vector::empty<u8>();
        let i = 0;
        while (i < 32) {
            vector::push_back(&mut pubkey, seed);
            i = i + 1;
        };
        pubkey
    }

    fun setup_test(framework: &signer, deployer: &signer) {
        account::create_account_for_test(signer::address_of(framework));
        chain_id::initialize_for_test(framework, 4);
        timestamp::set_time_has_started_for_testing(framework);
        reconfiguration::initialize_for_test(framework);
        block::initialize_for_test(framework, 1000);

        let deployer_addr = signer::address_of(deployer);
        if (!account::exists_at(deployer_addr)) {
            account::create_account_for_test(deployer_addr);
        };

        if (!coin::is_coin_initialized<SupraCoin>()) {
            let (burn_cap, freeze_cap, mint_cap) =
                coin::initialize<SupraCoin>(
                    framework,
                    string::utf8(b"Supra"),
                    string::utf8(b"SUPRA"),
                    8,
                    true,
                );
            coin::destroy_burn_cap(burn_cap);
            coin::destroy_freeze_cap(freeze_cap);
            move_to(framework, TestMintCap { mint_cap });
        };

        pool_config::init_for_test(deployer);
        ops_treasury::init_for_test(deployer);
        nft::init_for_test(deployer);
        escrow::init_for_test(deployer);
        tokens::init_for_test(deployer);
    }

    fun fund_account(addr: address, amount: u64) acquires TestMintCap {
        if (!account::exists_at(addr)) {
            account::create_account_for_test(addr);
        };
        let acct = account::create_signer_for_test(addr);
        if (!coin::is_account_registered<SupraCoin>(addr)) {
            coin::register<SupraCoin>(&acct);
        };
        if (amount > 0) {
            let cap = borrow_global<TestMintCap>(@0x1);
            let coins = coin::mint<SupraCoin>(amount, &cap.mint_cap);
            coin::deposit<SupraCoin>(addr, coins);
        };
    }

    fun advance_time(_framework: &signer, seconds: u64) {
        let current = timestamp::now_seconds();
        timestamp::update_global_time_for_test_secs(current + seconds);
    }

    fun advance_blocks(_framework: &signer, n: u64) {
        let vm = account::create_signer_for_test(@0x0);
        let i = 0;
        while (i < n) {
            block::emit_writeset_block_event(&vm, @0x0);
            i = i + 1;
        };
    }

    /// Mint a fresh trader without escrow registration. Returns nft_id.
    /// recipient_addr is the payout/recipient address used by tests when
    /// calling burn_trustee_nft (DMKT14 dropped the beneficiary NFT, so this
    /// is now just a funded address tests can route exit proceeds to).
    fun mint_only(
        trustee: &signer, pubkey_seed: u8, recipient_addr: address,
    ): u64 acquires TestMintCap {
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, TRUSTEE_FUNDING);
        fund_account(recipient_addr, 0);
        nft::mint_trustee_nft(trustee, dummy_pubkey(pubkey_seed), trustee_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        nft_id
    }

    /// Mint + register a trader and bump live_nft_count.
    ///
    /// In production, live_nft_count gets bumped by escrow::heartbeat AFTER
    /// the trader has deposited tokens. The test uses
    /// pool_config::record_heartbeat_for_test to mirror that increment without
    /// needing fungible-asset deposits in the fixture.
    fun mint_and_register(
        trustee: &signer, pubkey_seed: u8, recipient_addr: address,
    ): u64 acquires TestMintCap {
        let nft_id = mint_only(trustee, pubkey_seed, recipient_addr);
        escrow::register_trader(trustee, nft_id, 30, true);
        pool_config::record_heartbeat_for_test(nft_id);
        nft_id
    }

    // ================================================================
    // T1: View accessors
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t1_views(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        assert!(exits::get_bootstrap_grace_secs() == 86_400, 101);
        // H3: time-only lockout. At t=0 with cohort_started_at=0 the window
        // is still open -- locked.
        assert!(exits::is_bootstrap_locked(), 102);
    }

    // removed (DMKT14): test_t2_request_burn_happy -- request step + is_burn_requested
    //   state no longer exist (two-step burn collapsed into burn_trustee_nft).
    // removed (DMKT14): test_t3_request_twice_aborts -- E_ALREADY_BURNING / request
    //   step removed; there is no double-request state to abort on.

    // ================================================================
    // T4: burn as non-trustee while NFT still active aborts
    //
    // DMKT14: the old "request from non-beneficiary" case maps cleanly onto
    // "burn as non-trustee while is_active==true -> E_NOT_TRUSTEE_OR_INACTIVE".
    // The attacker is neither the trustee nor a valid fallback caller (the
    // trustee is still active), so burn_trustee_nft must reject them.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2, attacker = @0xC1)]
    #[expected_failure(abort_code = 0x50005, location = deadmkt::exits)]
    fun test_t4_burn_non_trustee_active_aborts(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer, attacker: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        // mint_and_register so the trustee is active (is_active==true), which
        // forces the non-trustee caller down the rejected fallback branch.
        let nft_id = mint_and_register(trustee, 0xAA, signer::address_of(beneficiary));
        // Clear bootstrap lockout so the path-determination check (not the
        // lockout) is what aborts.
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);
        let attacker_addr = signer::address_of(attacker);
        if (!account::exists_at(attacker_addr)) {
            account::create_account_for_test(attacker_addr);
        };
        // Caller != trustee and trustee still active -> E_NOT_TRUSTEE_OR_INACTIVE (0x50005).
        exits::burn_trustee_nft(attacker, nft_id, attacker_addr);
    }

    // ================================================================
    // T5: bootstrap lockout clears after 24h
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_t5_bootstrap_lockout_clears_after_24h(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let _ = mint_only(trustee, 0xAA, signer::address_of(beneficiary));
        assert!(exits::is_bootstrap_locked(), 500);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);
        assert!(!exits::is_bootstrap_locked(), 501);
    }

    // ================================================================
    // T6: cohort_started_at matches mint timestamp
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_t6_cohort_started_matches_mint_time(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        advance_time(framework, 12_345);
        let mint_ts = timestamp::now_seconds();
        let _ = mint_only(trustee, 0xAA, signer::address_of(beneficiary));
        assert!(nft::get_cohort_started_at() == mint_ts, 600);
    }

    // ================================================================
    // T7: preview_burn_refund returns 0 during lockout
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_t7_preview_zero_during_lockout(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let nft_id = mint_only(trustee, 0xAA, signer::address_of(beneficiary));
        assert!(exits::is_bootstrap_locked(), 700);
        assert!(exits::preview_burn_refund(nft_id) == 0, 701);
    }

    // ================================================================
    // T8: burn_trustee_nft happy path (single NFT after lockout clears)
    //
    // N=1 -> carve-out fires -> refund = treasury_balance
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_t8_burn_trustee_nft_happy_single_nft(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let trustee_addr = signer::address_of(trustee);
        let nft_id = mint_and_register(trustee, 0xAA, signer::address_of(beneficiary));

        // After mint + register: live_nft_count = 1, ops_treasury holds mint_fee.
        assert!(pool_config::get_live_nft_count() == 1, 800);
        assert!(ops_treasury::get_ops_treasury_balance() == MINT_FEE, 801);

        // Advance past the bootstrap lockout window.
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Sponsor (= trustee) balance before the burn.
        let sponsor_balance_before = coin::balance<SupraCoin>(trustee_addr);

        // DMKT14: single call; recipient = beneficiary addr (payout target).
        exits::burn_trustee_nft(trustee, nft_id, signer::address_of(beneficiary));

        // NFT destroyed.
        assert!(nft::is_burned(nft_id), 802);
        assert!(!nft::is_trustee(trustee_addr), 803);
        // live_nft_count back to 0.
        assert!(pool_config::get_live_nft_count() == 0, 804);
        // Carve-out fired: ops_treasury fully drained to the sponsor.
        assert!(ops_treasury::get_ops_treasury_balance() == 0, 805);
        // Sponsor (= trustee) received the full treasury balance (= mint_fee).
        let sponsor_balance_after = coin::balance<SupraCoin>(trustee_addr);
        assert!(sponsor_balance_after == sponsor_balance_before + MINT_FEE, 806);
    }

    // ================================================================
    // T9: execute aborts during bootstrap lockout
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    #[expected_failure(abort_code = 0x50007, location = deadmkt::exits)]
    fun test_t9_burn_blocked_during_lockout(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let nft_id = mint_and_register(trustee, 0xAA, signer::address_of(beneficiary));

        // Stay inside the bootstrap window (no time advance) and N=1<5.
        // Should abort with E_BOOTSTRAP_LOCKOUT (0x50007 -- permission_denied(7)).
        exits::burn_trustee_nft(trustee, nft_id, signer::address_of(beneficiary));
    }

    // ================================================================
    // T10: deregistered NFT burns IMMEDIATELY -- R51 is deleted (H2)
    //
    // The quiet-period gate replaced the deregister cooldown: burn delay now
    // attaches to settlement activity, not deregistration. A trustee who
    // deregisters (never having settled) may burn in the same block.
    // Deregistered keeps only heartbeat-release semantics.
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    fun test_t10_deregistered_burns_immediately(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);

        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);
        assert!(!exits::is_bootstrap_locked(), 1000);

        // Trustee t1 deregisters, then burns with NO cooldown wait: never
        // settled -> quiet clock reads quiet -> burn passes immediately.
        escrow::deregister_trader(t1, nft1);
        assert!(nft::was_deregistered(nft1), 1001);

        exits::burn_trustee_nft(t1, nft1, ben_addr);
        assert!(nft::is_burned(nft1), 1002);
    }

    // ================================================================
    // T11: decay formula at day 15 with N=5 (decay binds, not pro_rata)
    //
    // Tenure = 15 days -> nominal = 1000 - 50*(15/30) = 975
    // Treasury after 5 mints = 5000; pro_rata = 5000/5 = 1000
    // refund = min(nominal, pro_rata) = 975
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    fun test_t11_decay_at_day_fifteen(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);
        let t1_addr = signer::address_of(t1);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);

        assert!(ops_treasury::get_ops_treasury_balance() == MINT_FEE * 5, 1100);
        assert!(pool_config::get_live_nft_count() == 5, 1101);

        // Advance 15 days. Decay = 50 SUPRA over 30 days -> 25 SUPRA at day 15.
        advance_time(framework, 15 * 86_400);

        let sponsor_balance_before = coin::balance<SupraCoin>(t1_addr);

        exits::burn_trustee_nft(t1, nft1, ben_addr);

        // rev5: nominal starts at max_refund = mint_fee * 9500 / 10_000 = 950 SUPRA,
        // then decays. Expected nominal at day 15:
        //   max_refund = 100_000_000_000 * 9500 / 10_000 = 95_000_000_000  (950 SUPRA)
        //   decay      = 5_000_000_000 * (15*86_400) / 2_592_000 = 2_500_000_000  (25 SUPRA)
        //   nominal    = max_refund - decay = 92_500_000_000  (925 SUPRA)
        let max_refund: u64 = (MINT_FEE * 9_500) / 10_000;
        let expected_nominal: u64 = max_refund - (DECAY_PER_PERIOD * (15 * 86_400)) / DECAY_PERIOD_SECS;
        // pro_rata = 5000 SUPRA / 5 = 1000 SUPRA > nominal, so refund = nominal.
        let sponsor_balance_after = coin::balance<SupraCoin>(t1_addr);
        let actual_refund = sponsor_balance_after - sponsor_balance_before;
        assert!(actual_refund == expected_nominal, 1102);
        assert!(actual_refund == 92_500_000_000, 1103);  // 925 SUPRA (was 975 pre-rev5)

        // Treasury reduced by exactly the refund (no carve-out, no other flow).
        assert!(ops_treasury::get_ops_treasury_balance() == MINT_FEE * 5 - actual_refund, 1104);

        // N decremented from 5 to 4.
        assert!(pool_config::get_live_nft_count() == 4, 1105);
    }

    // ================================================================
    // T12: last-NFT carve-out (5 mints, 4 burns, 5th gets entire treasury)
    //
    // After 4 burns at day 0 (each refund = 1000 SUPRA), treasury = 1000.
    // 5th burn: N_before = 1, carve-out -> refund = treasury_balance.
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    fun test_t12_last_nft_carve_out(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);
        let t5_addr = signer::address_of(t5);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let nft2 = mint_and_register(t2, 0x02, ben_addr);
        let nft3 = mint_and_register(t3, 0x03, ben_addr);
        let nft4 = mint_and_register(t4, 0x04, ben_addr);
        let nft5 = mint_and_register(t5, 0x05, ben_addr);

        // N = 5 -> count-based lockout cleared. Also advance time past the
        // 24h grace window so even as N drops below 5 mid-test the lockout's
        // time gate stays expired.
        assert!(pool_config::get_live_nft_count() == 5, 1200);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Burn 1: N=5 -> N=4. With ~1 day of tenure, nominal is slightly
        // below mint_fee but pro_rata is also tracking down -- refund will
        // still be < 1000. Exact math is checked in T11/T13; here we focus
        // on the carve-out + N tracking.
        exits::burn_trustee_nft(t1, nft1, ben_addr);
        assert!(pool_config::get_live_nft_count() == 4, 1201);

        exits::burn_trustee_nft(t2, nft2, ben_addr);
        exits::burn_trustee_nft(t3, nft3, ben_addr);
        exits::burn_trustee_nft(t4, nft4, ben_addr);

        // After 4 burns: N=1. Treasury amount depends on the decay/pro_rata
        // path actually taken (which depends on time since mint). The carve-
        // out test below doesn't depend on the exact starting amount -- only
        // that the LAST burn drains whatever remains.
        assert!(pool_config::get_live_nft_count() == 1, 1202);

        let treasury_before_last_burn = ops_treasury::get_ops_treasury_balance();
        let t5_balance_before = coin::balance<SupraCoin>(t5_addr);

        // Last burn: N_before=1 carve-out fires -> refund = entire treasury.
        exits::burn_trustee_nft(t5, nft5, ben_addr);

        let t5_balance_after = coin::balance<SupraCoin>(t5_addr);
        let received = t5_balance_after - t5_balance_before;
        assert!(received == treasury_before_last_burn, 1204);
        // Treasury fully drained.
        assert!(ops_treasury::get_ops_treasury_balance() == 0, 1205);
        // N now 0.
        assert!(pool_config::get_live_nft_count() == 0, 1206);
    }

    // ================================================================
    // T13: preview_burn_refund matches actual decay at day 30 (5% loss)
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    fun test_t13_preview_matches_execute_at_day_thirty(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);

        advance_time(framework, 30 * 86_400);

        // rev5: max_refund = 950 SUPRA. decay at day 30 = 50 SUPRA.
        // nominal = 950 - 50 = 900 SUPRA. pro_rata = 5000/5 = 1000.
        // refund = min(900, 1000) = 900.
        let expected: u64 = 90_000_000_000;
        let previewed = exits::preview_burn_refund(nft1);
        assert!(previewed == expected, 1300);

        let t1_addr = signer::address_of(t1);
        let sponsor_before = coin::balance<SupraCoin>(t1_addr);
        exits::burn_trustee_nft(t1, nft1, ben_addr);
        let actual = coin::balance<SupraCoin>(t1_addr) - sponsor_before;
        assert!(actual == previewed, 1301);
    }

    // ================================================================
    // T14: max_refund cap proves day-0 flip is unprofitable
    //
    // Mint 5 to clear count lockout, advance past time lockout, then mint
    // a 6th. The 6th NFT's tenure is ~0 -> decay ~0 -> nominal would be
    // ~mint_fee (1000) without the rev5 cap. With the cap, nominal = 950.
    // Burning the 6th NFT at tenure ~0 -> sponsor receives 950, losing 50
    // SUPRA vs the mint_fee they paid. This is the flip disincentive.
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        t6 = @0xA6,
        beneficiary = @0xB1,
    )]
    fun test_t14_max_refund_caps_short_tenure(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        t6: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let _ = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);

        // N=5 clears the count lockout. Advance past the time gate too so
        // the 6th NFT's mint doesn't re-trigger anything.
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);
        assert!(!exits::is_bootstrap_locked(), 1400);

        let nft6 = mint_and_register(t6, 0x06, ben_addr);
        // 6th NFT minted "now" -- tenure_secs == 0 -> decay == 0 ->
        // nominal_raw_no_cap would be mint_fee = 1000 SUPRA, but the rev5
        // cap pins it at max_refund = 950 SUPRA.

        let t6_addr = signer::address_of(t6);
        let sponsor_before = coin::balance<SupraCoin>(t6_addr);

        exits::burn_trustee_nft(t6, nft6, ben_addr);

        let actual = coin::balance<SupraCoin>(t6_addr) - sponsor_before;
        // Exact cap: 1000 * 9500 / 10_000 = 950 SUPRA = 95_000_000_000 raw.
        assert!(actual == 95_000_000_000, 1401);
        // Sponsor (= t6 addr in self-funded test) lost exactly 50 SUPRA.
        // (Trustee paid MINT_FEE = 1000, sponsor received 950, net -50.
        //  In this test both are the same address so the net is -50.)
        // pro_rata at this point = (6 * MINT_FEE) / 6 = MINT_FEE = 1000,
        // which is > max_refund so the cap binds, not the pro_rata.
        assert!(pool_config::get_live_nft_count() == 5, 1402);
    }

    // ================================================================
    // T15: rev6 pending-mint guard blocks burn_trustee_nft
    //
    // Scenario: trustee minted NFT + triggered first-mint (SUPRA sits in
    // PendingMintEscrow); during the hold window the trustee tries to burn.
    // Without the rev6 guard, this would orphan the PendingMintEscrow SUPRA
    // (claim_mint would later abort inside escrow::deposit). With the guard,
    // burn_trustee_nft aborts with E_PENDING_MINT_ACTIVE.
    //
    // Uses tokens::set_pending_mint_for_test to poke pending_mint state
    // without staging the dVRF + Treasury flow.
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    // H4: the pending-state trio now aborts inside
    // tokens::assert_no_pending_state -- E_HAS_PENDING_MINT = 6,
    // invalid_state (0x30006), location tokens.
    #[expected_failure(abort_code = 0x30006, location = deadmkt::tokens)]
    fun test_t15_pending_mint_blocks_exit(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        // 5 NFTs to clear the bootstrap count gate.
        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Trustee t1 has a pending mint waiting on the 8-day hold.
        tokens::set_pending_mint_for_test(
            t1,
            100_000,           // m_amount
            100_000,           // k_amount
            100_000,           // t_amount
            100_000_000_000,   // supra_cost (1,000 SUPRA token-backing)
            timestamp::now_seconds() + 691_200, // claimable_at = +8 days
        );
        assert!(tokens::has_pending_mint(signer::address_of(t1)), 1500);

        // Pending-state trio guard 1: aborts with tokens::E_HAS_PENDING_MINT
        // (error::invalid_state = 0x3, code 6 -> 0x30006)
        exits::burn_trustee_nft(t1, nft1, ben_addr);
    }

    // ================================================================
    // T16: clearing the pending mint unblocks burn_trustee_nft (rev6)
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    fun test_t16_pending_mint_cleared_unblocks_exit(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);
        let t1_addr = signer::address_of(t1);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        tokens::set_pending_mint_for_test(
            t1, 100_000, 100_000, 100_000, 100_000_000_000,
            timestamp::now_seconds() + 691_200,
        );
        assert!(tokens::has_pending_mint(t1_addr), 1600);

        // Simulates the trustee resolving the pending mint (claim_mint
        // or cancel_pending_mint, depending on which window they're in).
        tokens::clear_pending_mint_for_test(t1_addr);
        assert!(!tokens::has_pending_mint(t1_addr), 1601);

        exits::burn_trustee_nft(t1, nft1, ben_addr);
        assert!(nft::is_burned(nft1), 1602);
        // H4: the burn tears down NftMintState (no burned-address dVRF
        // interactions; re-mint at this address reads as a first mint).
        assert!(!tokens::mint_state_exists_for_test(t1_addr), 1603);
    }

    // ================================================================
    // H2-1: blocked NFT cannot burn during the enforcement grace window
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    #[expected_failure(abort_code = 0x5000B, location = deadmkt::exits)]
    fun test_h2_blocked_burn_during_grace_aborts(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Block nft1 with enforcement far in the future -> grace running.
        pool_config::block_nft_for_test(nft1, @0xFACE, 1_000_000);
        assert!(!pool_config::is_enforcement_active(nft1), 1700);

        // E_BLOCKED_GRACE (permission_denied(11) = 0x5000B).
        exits::burn_trustee_nft(t1, nft1, ben_addr);
    }

    // ================================================================
    // H2-2: blocked NFT burns once enforcement is active -- never a flat
    // !is_blocked (post-keyburn unblock_nft is dead; a permanent block would
    // be a permanent dead-end)
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    fun test_h2_blocked_burn_after_enforcement_succeeds(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Block nft1 with enforcement_at_batch = 0 -> already active.
        pool_config::block_nft_for_test(nft1, @0xFACE, 0);
        assert!(pool_config::is_enforcement_active(nft1), 1800);

        exits::burn_trustee_nft(t1, nft1, ben_addr);
        assert!(nft::is_burned(nft1), 1801);
    }

    // ================================================================
    // H2-3/H2-4: quiet-clock boundary (W3 partition, burn side).
    // At stamp + K the burn ABORTS (and, per the settlement_tests pair, a
    // report on the stamp batch is still accepted); at stamp + K + 1 it
    // proceeds (and the report is rejected). Both sides read the ONE
    // constant pool_config::get_report_window_batches().
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    #[expected_failure(abort_code = 0x3000A, location = deadmkt::exits)]
    fun test_h2_burn_at_quiet_boundary_aborts(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Stamp a settle at batch 100, jump to exactly stamp + K.
        let k = pool_config::get_report_window_batches();
        pool_config::set_settlement_stamp_for_test(nft1, 100);
        pool_config::set_batch_id_for_test(100 + k);
        assert!(!pool_config::is_quiet(nft1), 1900);

        // E_NOT_QUIET (invalid_state(10) = 0x3000A).
        exits::burn_trustee_nft(t1, nft1, ben_addr);
    }

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    fun test_h2_burn_past_quiet_boundary_succeeds(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        let k = pool_config::get_report_window_batches();
        pool_config::set_settlement_stamp_for_test(nft1, 100);
        pool_config::set_batch_id_for_test(100 + k + 1);
        assert!(pool_config::is_quiet(nft1), 2000);

        exits::burn_trustee_nft(t1, nft1, ben_addr);
        assert!(nft::is_burned(nft1), 2001);
    }

    // ================================================================
    // H2-5 (W2): never-settled burn -- an absent stamp reads quiet.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_h2_never_settled_burn_succeeds(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let nft_id = mint_and_register(trustee, 0xAA, signer::address_of(beneficiary));
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // No settlement ever happened: absent stamp != abort (W2).
        let (has_stamp, _) = pool_config::get_last_settled_batch(nft_id);
        assert!(!has_stamp, 2100);
        assert!(pool_config::is_quiet(nft_id), 2101);

        exits::burn_trustee_nft(trustee, nft_id, signer::address_of(beneficiary));
        assert!(nft::is_burned(nft_id), 2102);
    }

    // ================================================================
    // H4-1: resolve_inactive on a still-recoverable trustee aborts
    // (inside the inactivity + REACTIVATE_GRACE window = NOT abandoned)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, janitor = @0xC1)]
    #[expected_failure(abort_code = 0x5000C, location = deadmkt::exits)]
    fun test_h4_resolve_recovering_trustee_aborts(
        framework: &signer, deployer: &signer, trustee: &signer, janitor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let nft_id = mint_and_register(trustee, 0xAA, @0xB1);

        // 31 days: past the 30-day inactivity expiry (is_active false) but
        // INSIDE the 2-day reactivate grace -> recoverable, NOT abandoned.
        advance_time(framework, 31 * 86_400);
        assert!(!escrow::is_active(nft_id), 2200);
        assert!(!exits::is_abandoned(nft_id), 2201);

        fund_account(signer::address_of(janitor), 0);
        // E_NOT_ABANDONED (permission_denied(12) = 0x5000C).
        exits::resolve_inactive(janitor, nft_id);
    }

    // ================================================================
    // H4-2: fallback burn inside the recovery grace aborts likewise --
    // one threshold for ALL third-party intervention (no griefing window
    // between reap and reactivate)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, janitor = @0xC1)]
    #[expected_failure(abort_code = 0x50005, location = deadmkt::exits)]
    fun test_h4_fallback_burn_inside_recovery_grace_aborts(
        framework: &signer, deployer: &signer, trustee: &signer, janitor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let nft_id = mint_and_register(trustee, 0xAA, @0xB1);

        advance_time(framework, 31 * 86_400);
        assert!(!escrow::is_active(nft_id), 2300);

        let janitor_addr = signer::address_of(janitor);
        fund_account(janitor_addr, 0);
        // Pre-H2 gate (!is_active) would have allowed this. Now:
        // E_NOT_TRUSTEE_OR_INACTIVE (permission_denied(5) = 0x50005).
        exits::burn_trustee_nft(janitor, nft_id, janitor_addr);
    }

    // ================================================================
    // H4-3: join-griefing closed -- fallback burn on a FRESH unregistered
    // mint aborts inside UNREGISTERED_GRACE, proceeds after it
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, attacker = @0xC1)]
    #[expected_failure(abort_code = 0x50005, location = deadmkt::exits)]
    fun test_h4_fallback_burn_unregistered_inside_grace_aborts(
        framework: &signer, deployer: &signer, trustee: &signer, attacker: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        // Minted, never registered: no WithdrawalConfig, is_active false --
        // the exact join-griefing shape (third hostile-burn appearance, F4).
        let nft_id = mint_only(trustee, 0xAA, @0xB1);

        // Clear the bootstrap lockout's time gate but stay well inside
        // UNREGISTERED_GRACE (30 days).
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);
        assert!(!exits::is_abandoned(nft_id), 2400);

        let attacker_addr = signer::address_of(attacker);
        fund_account(attacker_addr, 0);
        exits::burn_trustee_nft(attacker, nft_id, attacker_addr);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, janitor = @0xC1)]
    fun test_h4_fallback_burn_unregistered_after_grace_succeeds(
        framework: &signer, deployer: &signer, trustee: &signer, janitor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let nft_id = mint_only(trustee, 0xAA, @0xB1);

        // Past created_at + UNREGISTERED_GRACE (strict >): judgeable.
        advance_time(framework, nft::get_unregistered_grace_secs() + 1);
        assert!(exits::is_abandoned(nft_id), 2500);

        let janitor_addr = signer::address_of(janitor);
        fund_account(janitor_addr, 0);
        let sponsor_before = coin::balance<SupraCoin>(trustee_addr);

        exits::burn_trustee_nft(janitor, nft_id, janitor_addr);

        assert!(nft::is_burned(nft_id), 2501);
        // Anti-theft: sponsor (= trustee in this fixture) got the refund;
        // the janitor's supplied recipient received nothing (empty escrow).
        assert!(coin::balance<SupraCoin>(trustee_addr) > sponsor_before, 2502);
        assert!(coin::balance<SupraCoin>(janitor_addr) == 0, 2503);
    }

    // ================================================================
    // H4-4: resolve_inactive clears a dead trustee's pending mint --
    // backing SUPRA refunded to the TRUSTEE wallet, then the fallback
    // burn passes (lemma b: after resolve, has_pending_state is false)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, janitor = @0xC1)]
    fun test_h4_resolve_pending_mint_then_fallback_burn(
        framework: &signer, deployer: &signer, trustee: &signer, janitor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let nft_id = mint_and_register(trustee, 0xAA, @0xB1);

        // Trustee has an unclaimed pending mint; its SUPRA backing sits in
        // PendingMintEscrow (fund it to mirror the real request_mint flow).
        let supra_cost = 100_000_000_000;
        tokens::set_pending_mint_for_test(
            trustee, 100_000, 100_000, 100_000, supra_cost,
            timestamp::now_seconds() + 691_200,
        );
        fund_account(tokens::get_pending_escrow_addr(), supra_cost);

        // Trustee dies: past holding period + reactivate grace.
        advance_time(framework, ABANDONED_AFTER_SECS);
        assert!(exits::is_abandoned(nft_id), 2600);
        assert!(tokens::has_pending_state(trustee_addr), 2601);

        let janitor_addr = signer::address_of(janitor);
        fund_account(janitor_addr, 0);
        let trustee_before = coin::balance<SupraCoin>(trustee_addr);

        exits::resolve_inactive(janitor, nft_id);

        // Anti-theft: refund went to the trustee, not the janitor.
        assert!(coin::balance<SupraCoin>(trustee_addr) == trustee_before + supra_cost, 2602);
        assert!(coin::balance<SupraCoin>(janitor_addr) == 0, 2603);
        // Lemma (b): nothing pending remains.
        assert!(!tokens::has_pending_state(trustee_addr), 2604);

        // The then-passing fallback burn.
        exits::burn_trustee_nft(janitor, nft_id, janitor_addr);
        assert!(nft::is_burned(nft_id), 2605);
    }

    // ================================================================
    // H4-5: resolve_inactive with NOTHING to resolve aborts (W5 -- totality
    // over the empty cell, never a silent success)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, janitor = @0xC1)]
    #[expected_failure(abort_code = 0x3000D, location = deadmkt::exits)]
    fun test_h4_resolve_nothing_aborts(
        framework: &signer, deployer: &signer, trustee: &signer, janitor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let nft_id = mint_and_register(trustee, 0xAA, @0xB1);

        advance_time(framework, ABANDONED_AFTER_SECS);
        assert!(exits::is_abandoned(nft_id), 2700);

        fund_account(signer::address_of(janitor), 0);
        // E_NOTHING_TO_RESOLVE (invalid_state(13) = 0x3000D).
        exits::resolve_inactive(janitor, nft_id);
    }

    // ================================================================
    // H4-6: burning while the global dVRF trigger aborts (trio guard 2 --
    // no stranded 6-in-7 roll), and resolve_inactive clears the trigger
    // with the refund forced to the trustee
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xB1)]
    #[expected_failure(abort_code = 0x30007, location = deadmkt::tokens)]
    fun test_h4_burn_while_dvrf_trigger_aborts(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let nft_id = mint_and_register(trustee, 0xAA, signer::address_of(beneficiary));
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        tokens::set_dvrf_trigger_for_test(trustee_addr, 100_000_000_000);

        // tokens::E_IS_DVRF_TRIGGER (invalid_state(7) = 0x30007).
        exits::burn_trustee_nft(trustee, nft_id, signer::address_of(beneficiary));
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, janitor = @0xC1)]
    fun test_h4_resolve_dvrf_trigger_refunds_trustee(
        framework: &signer, deployer: &signer, trustee: &signer, janitor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let nft_id = mint_and_register(trustee, 0xAA, @0xB1);

        let committed = 100_000_000_000;
        tokens::set_dvrf_trigger_for_test(trustee_addr, committed);
        fund_account(tokens::get_pending_escrow_addr(), committed);

        // Dead trustee + the dVRF timeout elapsed (default 100 blocks) --
        // resolve never breaks an in-flight dVRF request.
        advance_time(framework, ABANDONED_AFTER_SECS);
        advance_blocks(framework, 101);
        assert!(exits::is_abandoned(nft_id), 2800);

        fund_account(signer::address_of(janitor), 0);
        let trustee_before = coin::balance<SupraCoin>(trustee_addr);

        exits::resolve_inactive(janitor, nft_id);

        assert!(coin::balance<SupraCoin>(trustee_addr) == trustee_before + committed, 2801);
        assert!(!tokens::has_pending_state(trustee_addr), 2802);
    }

    // ================================================================
    // H3-1: bootstrap lockout is TIME-ONLY -- a sybil-filled 5-mint cohort
    // cannot buy an early burn (the old N >= 5 escape is deleted)
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    #[expected_failure(abort_code = 0x50007, location = deadmkt::exits)]
    fun test_h3_sybil_cohort_still_time_locked(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);

        // N = 5 (the old escape's threshold) but NO time has passed:
        // still locked -- E_BOOTSTRAP_LOCKOUT (0x50007).
        assert!(nft::get_unburned_count() == 5, 3000);
        assert!(exits::is_bootstrap_locked(), 3001);
        exits::burn_trustee_nft(t1, nft1, ben_addr);
    }

    // ================================================================
    // H3-2: carve-out keys on UNBURNED count, not the live count. After a
    // full deregister (live == 0) with two unburned NFTs, the first burner
    // does NOT drain the treasury; the carve-out fires only at unburned==1.
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, beneficiary = @0xB1,
    )]
    fun test_h3_carveout_keys_on_unburned_not_live(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);
        let t2_addr = signer::address_of(t2);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let nft2 = mint_and_register(t2, 0x02, ben_addr);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Both deregister: live count collapses to 0, unburned stays 2 --
        // the exact mass-exit shape that used to hand the first burner the
        // whole treasury (F3).
        escrow::deregister_trader(t1, nft1);
        escrow::deregister_trader(t2, nft2);
        assert!(pool_config::get_live_nft_count() == 0, 3100);
        assert!(nft::get_unburned_count() == 2, 3101);

        let treasury_before = ops_treasury::get_ops_treasury_balance();
        assert!(treasury_before == MINT_FEE * 2, 3102);

        // First burn: n_before = 2 -> pro-rata/nominal path, NOT the
        // carve-out. Treasury must NOT be drained.
        exits::burn_trustee_nft(t1, nft1, ben_addr);
        let treasury_mid = ops_treasury::get_ops_treasury_balance();
        assert!(treasury_mid > 0, 3103);
        assert!(nft::get_unburned_count() == 1, 3104);

        // Second burn: unburned == 1 -> carve-out drains the residual.
        let t2_before = coin::balance<SupraCoin>(t2_addr);
        exits::burn_trustee_nft(t2, nft2, ben_addr);
        assert!(ops_treasury::get_ops_treasury_balance() == 0, 3105);
        assert!(coin::balance<SupraCoin>(t2_addr) == t2_before + treasury_mid, 3106);
        assert!(nft::get_unburned_count() == 0, 3107);
    }

    // ================================================================
    // H3-3 (I9): preview == execute for a DEREGISTERED NFT. The old
    // live-count preview was off by one whenever the NFT wasn't in the
    // heartbeat registry; both sides now read the unburned count.
    // ================================================================

    #[test(
        framework = @0x1, deployer = @deadmkt,
        t1 = @0xA1, t2 = @0xA2, t3 = @0xA3, t4 = @0xA4, t5 = @0xA5,
        beneficiary = @0xB1,
    )]
    fun test_h3_preview_equals_execute_for_deregistered(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, t3: &signer, t4: &signer, t5: &signer,
        beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);
        let t1_addr = signer::address_of(t1);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let _ = mint_and_register(t2, 0x02, ben_addr);
        let _ = mint_and_register(t3, 0x03, ben_addr);
        let _ = mint_and_register(t4, 0x04, ben_addr);
        let _ = mint_and_register(t5, 0x05, ben_addr);
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Deregister t1: it leaves the live count but stays unburned.
        escrow::deregister_trader(t1, nft1);
        assert!(pool_config::get_live_nft_count() == 4, 3200);
        assert!(nft::get_unburned_count() == 5, 3201);

        let previewed = exits::preview_burn_refund(nft1);
        let before = coin::balance<SupraCoin>(t1_addr);
        exits::burn_trustee_nft(t1, nft1, ben_addr);
        let actual = coin::balance<SupraCoin>(t1_addr) - before;
        assert!(actual == previewed, 3202);
    }

    // ================================================================
    // H3-4 (R1): preview_burn surfaces the FIRST FAILING gate in the burn
    // path's order (0=burnable, 1=burned, 2=lockout, 3=blocked-grace,
    // 4=not-quiet, 5=pending-mint, 6=dvrf-trigger, 7=locks)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xB1)]
    fun test_h3_preview_burn_first_failing_gate(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let nft_id = mint_and_register(trustee, 0xAA, signer::address_of(beneficiary));

        // Inside the bootstrap window: gate 2, refund surfaced as 0.
        let (gate, refund) = exits::preview_burn(nft_id);
        assert!(gate == 2 && refund == 0, 3300);

        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Blocked with enforcement pending: gate 3.
        pool_config::block_nft_for_test(nft_id, @0xFACE, 1_000_000);
        let (gate, _) = exits::preview_burn(nft_id);
        assert!(gate == 3, 3301);
        pool_config::remove_block_record_for_test(nft_id);

        // Settled recently: gate 4.
        let k = pool_config::get_report_window_batches();
        pool_config::set_settlement_stamp_for_test(nft_id, 100);
        pool_config::set_batch_id_for_test(100 + k);
        let (gate, _) = exits::preview_burn(nft_id);
        assert!(gate == 4, 3302);
        pool_config::set_batch_id_for_test(100 + k + 1);

        // Pending mint: gate 5.
        tokens::set_pending_mint_for_test(
            trustee, 100_000, 100_000, 100_000, 100_000_000_000,
            timestamp::now_seconds() + 691_200,
        );
        let (gate, _) = exits::preview_burn(nft_id);
        assert!(gate == 5, 3303);
        tokens::clear_pending_mint_for_test(trustee_addr);

        // All gates clear: burnable, refund == preview_burn_refund.
        let (gate, refund) = exits::preview_burn(nft_id);
        assert!(gate == 0, 3304);
        assert!(refund == exits::preview_burn_refund(nft_id), 3305);
        assert!(refund > 0, 3306);

        // Burned: gate 1.
        exits::burn_trustee_nft(trustee, nft_id, signer::address_of(beneficiary));
        let (gate, refund) = exits::preview_burn(nft_id);
        assert!(gate == 1 && refund == 0, 3307);
    }

    // ================================================================
    // H3-5: the cohort window re-arms ONLY at genuine full wind-down
    // (unburned 0 -> 1), and a mid-cohort mint does not reset it
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, t1 = @0xA1, t2 = @0xA2, beneficiary = @0xB1)]
    fun test_h3_cohort_rearms_at_full_winddown(
        framework: &signer, deployer: &signer, t1: &signer, t2: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let ben_addr = signer::address_of(beneficiary);

        let nft1 = mint_and_register(t1, 0x01, ben_addr);
        let first_cohort = nft::get_cohort_started_at();
        advance_time(framework, BOOTSTRAP_GRACE_SECS + 1);

        // Mid-cohort mint (unburned 1 -> 2): cohort does NOT reset, so the
        // window stays expired and burns stay open.
        let _nft2 = mint_and_register(t2, 0x02, ben_addr);
        assert!(nft::get_cohort_started_at() == first_cohort, 3400);
        assert!(!exits::is_bootstrap_locked(), 3401);

        // Wind down fully: burn both (unburned -> 0).
        exits::burn_trustee_nft(t1, nft1, ben_addr);
        exits::burn_trustee_nft(t2, _nft2, ben_addr);
        assert!(nft::get_unburned_count() == 0, 3402);

        // Next mint re-arms the window (unburned 0 -> 1).
        advance_time(framework, 1000);
        let t3 = account::create_signer_for_test(@0xA7);
        let rearm_time = timestamp::now_seconds();
        let _ = mint_only(&t3, 0x07, ben_addr);
        assert!(nft::get_cohort_started_at() == rearm_time, 3403);
        assert!(exits::is_bootstrap_locked(), 3404);
    }

    // ================================================================
    // H1b: keyburn_status() reflects each sentinel as its burn lands,
    // and reads all-four-burned after the full AOE6 sequence
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_h1b_keyburn_status_walk(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::init_for_test(deployer);

        let (ops, pc, set, nft_b) = exits::keyburn_status();
        assert!(!ops && !pc && !set && !nft_b, 4000);

        ops_treasury::burn_admin(deployer);
        let (ops, pc, set, nft_b) = exits::keyburn_status();
        assert!(ops && !pc && !set && !nft_b, 4001);

        pool_config::burn_admin(deployer);
        let (ops, pc, set, nft_b) = exits::keyburn_status();
        assert!(ops && pc && !set && !nft_b, 4002);

        settlement::burn_admin(deployer);
        let (ops, pc, set, nft_b) = exits::keyburn_status();
        assert!(ops && pc && set && !nft_b, 4003);

        nft::burn_admin(deployer);
        let (ops, pc, set, nft_b) = exits::keyburn_status();
        assert!(ops && pc && set && nft_b, 4004);
    }

    // ================================================================
    // H6/H7 pinning: floors of the pure (no-update-path) constants.
    // Their enforcement point is compile-time -- these tests pin the
    // values so a future edit that violates a floor fails the suite.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_h6_pure_constant_floor_pins(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // GRACE_WINDOW (bootstrap lockout): > 0, time-only.
        assert!(exits::get_bootstrap_grace_secs() > 0, 4100);
        // REACTIVATE_GRACE_SECS: > 0.
        assert!(escrow::get_reactivate_grace_secs() > 0, 4101);
        // UNREGISTERED_GRACE: > 0 AND >= first_mint_hold (production default
        // is live here -- exits_tests never lowers MintConfig).
        let grace = nft::get_unregistered_grace_secs();
        let (first_mint_hold, _, _, _, _) = tokens::get_mint_config();
        assert!(grace > 0 && first_mint_hold <= grace, 4102);
        // REPORT_WINDOW_BATCHES (K): > 0 (cap pinned at H7 post-AOE5-M).
        assert!(pool_config::get_report_window_batches() > 0, 4103);
    }
}
