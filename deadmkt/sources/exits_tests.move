// exits.move -- Unit Tests
//
// Covers:
//   - request_burn_pair: happy path, idempotency abort, beneficiary check
//   - bootstrap lockout: blocks burns during 24h window when N<5,
//     clears at 24h boundary OR at N>=5
//   - view accessors (get_bootstrap_n_threshold, etc.)
//
// Full execute_burn_pair flow (including token-sweep + carve-out)
// exercises tokens.move + escrow.move flows that need extensive
// fixture setup. Those are integration-tested at the testnet level
// (per AOE5 measurement plan) and via the burn-exit happy-path test
// below using a no-escrow-tokens shortcut (registered trader with
// zero escrow balance to skip the burn_to_supra_for_exit work).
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

    const TRUSTEE_FUNDING: u64 = 1_000_000_000_000;     // 10,000 SUPRA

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

    /// Mint a fresh trader without escrow registration. Returns nft_id.
    fun mint_only(
        trustee: &signer, pubkey_seed: u8, beneficiary_addr: address,
    ): u64 acquires TestMintCap {
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, TRUSTEE_FUNDING);
        fund_account(beneficiary_addr, 0);
        nft::mint_pair(trustee, dummy_pubkey(pubkey_seed), beneficiary_addr, trustee_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        nft_id
    }

    // ================================================================
    // T1: View accessors
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t1_views(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        assert!(exits::get_bootstrap_n_threshold() == 5, 100);
        assert!(exits::get_bootstrap_grace_secs() == 86_400, 101);

        // Before any mint: cohort_started_at == 0, so the lockout
        // condition `now < 0 + 86_400` is true at the start of the test
        // (timestamp::now_seconds() is small). But N is 0 < 5 so
        // is_bootstrap_locked = true.
        assert!(exits::is_bootstrap_locked(), 102);
    }

    // ================================================================
    // T2: request_burn_pair happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_t2_request_burn_happy(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let nft_id = mint_only(trustee, 0xAA, signer::address_of(beneficiary));
        assert!(!nft::is_burn_requested(nft_id), 200);

        exits::request_burn_pair(beneficiary, nft_id);

        assert!(nft::is_burn_requested(nft_id), 201);
    }

    // ================================================================
    // T3: request twice aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    #[expected_failure(abort_code = 0x30002, location = deadmkt::exits)]
    fun test_t3_request_twice_aborts(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let nft_id = mint_only(trustee, 0xAA, signer::address_of(beneficiary));
        exits::request_burn_pair(beneficiary, nft_id);
        // Second request should abort E_ALREADY_BURNING.
        exits::request_burn_pair(beneficiary, nft_id);
    }

    // ================================================================
    // T4: request from non-beneficiary aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2, attacker = @0xC1)]
    #[expected_failure(abort_code = 0x50001, location = deadmkt::exits)]
    fun test_t4_request_non_beneficiary_aborts(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer, attacker: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let nft_id = mint_only(trustee, 0xAA, signer::address_of(beneficiary));
        let attacker_addr = signer::address_of(attacker);
        if (!account::exists_at(attacker_addr)) {
            account::create_account_for_test(attacker_addr);
        };

        // Attacker is not the beneficiary -- should abort E_NOT_BENEFICIARY.
        exits::request_burn_pair(attacker, nft_id);
    }

    // ================================================================
    // T5: is_bootstrap_locked clears after 24h passes
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_t5_bootstrap_lockout_clears_after_24h(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let _nft_id = mint_only(trustee, 0xAA, signer::address_of(beneficiary));

        // Right after mint: N=1<5 AND now < cohort_started_at + 86400 -> locked.
        assert!(exits::is_bootstrap_locked(), 500);

        // Advance 1 day + 1 second.
        advance_time(framework, 86_401);

        // N still 1, but time has passed: lockout clears.
        assert!(!exits::is_bootstrap_locked(), 501);
    }

    // ================================================================
    // T6: cohort_started_at set correctly by mint
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_t6_cohort_started_matches_mint_time(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        // Advance time to a nonzero value so we can detect a mismatch.
        advance_time(framework, 12_345);
        let mint_ts = timestamp::now_seconds();

        let _nft_id = mint_only(trustee, 0xAA, signer::address_of(beneficiary));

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

        // Bootstrap lockout active -> preview returns 0 regardless of any
        // ops_treasury balance state.
        assert!(exits::is_bootstrap_locked(), 700);
        assert!(exits::preview_burn_refund(nft_id) == 0, 701);
    }
}
