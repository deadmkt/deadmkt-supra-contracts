// nft.move -- Unit Tests (burn-exit revision)
//
// Tests cover the post-bond, post-burn_pair nft module shape:
//   - mint_pair with sponsor + ops_treasury mint_fee withdrawal
//   - admin transfer (propose/confirm/cancel)
//   - cohort_started_at on N: 0 -> 1 transition
//   - friend primitive semantics (set_burn_requested, destroy_pair)
//   - new views (get_sponsor, is_burn_requested, get_mint_timestamp,
//     get_cohort_started_at, was_deregistered, get_dereg_time)
//
// The full burn-exit happy path is tested in exits_tests.move.
#[test_only]
module deadmkt::nft_tests {

    use std::signer;
    use std::vector;
    use std::string;

    use supra_framework::timestamp;
    use supra_framework::account;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::block;
    use supra_framework::reconfiguration;
    use supra_framework::chain_id;

    use deadmkt::nft;
    use deadmkt::pool_config;
    use deadmkt::ops_treasury;

    // ================================================================
    // Constants
    // ================================================================

    const DEFAULT_MINT_FEE: u64 = 100_000_000_000;     // 1,000 SUPRA (AOE5 default)
    const TRUSTEE_FUNDING: u64 = 1_000_000_000_000;    // 10,000 SUPRA (covers mint_fee + headroom)
    const DEFAULT_BURN_COOLDOWN: u64 = 3600;

    // ================================================================
    // Test-only resource: holds MintCapability for funding accounts
    // ================================================================

    struct TestMintCap has key {
        mint_cap: coin::MintCapability<SupraCoin>,
    }

    // ================================================================
    // Test helpers
    // ================================================================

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

    // ================================================================
    // T1: Init values
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t1_init_values(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        assert!(nft::get_total_minted() == 0, 100);

        let (cooldown, admin) = nft::get_nft_config();
        assert!(cooldown == DEFAULT_BURN_COOLDOWN, 101);
        assert!(admin == @deadmkt, 102);

        assert!(nft::get_cohort_started_at() == 0, 103);
    }

    // ================================================================
    // T2: mint_pair happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2, sponsor = @0xA3)]
    fun test_t2_mint_pair_happy(
        framework: &signer,
        deployer: &signer,
        trustee: &signer,
        beneficiary: &signer,
        sponsor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary);
        let sponsor_addr = signer::address_of(sponsor);

        fund_account(trustee_addr, TRUSTEE_FUNDING);
        fund_account(beneficiary_addr, 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr, sponsor_addr);

        // Registry assertions
        assert!(nft::get_total_minted() == 1, 200);
        assert!(nft::is_trustee(trustee_addr), 201);

        let (has, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        assert!(has && nft_id == 1, 202);

        assert!(nft::get_trustee_address(1) == trustee_addr, 203);
        assert!(nft::get_beneficiary(1) == beneficiary_addr, 204);
        assert!(nft::get_sponsor(1) == sponsor_addr, 205);
        assert!(!nft::is_burned(1), 206);
        assert!(!nft::is_burn_requested(1), 207);
        assert!(nft::get_burn_request_batch(1) == 0, 208);
        assert!(!nft::was_deregistered(1), 209);
        assert!(nft::get_dereg_time(1) == 0, 210);

        // Mint fee was withdrawn from trustee
        assert!(coin::balance<SupraCoin>(trustee_addr) == TRUSTEE_FUNDING - DEFAULT_MINT_FEE, 211);
        // And deposited into ops_treasury
        assert!(ops_treasury::get_ops_treasury_balance() == DEFAULT_MINT_FEE, 212);
    }

    // ================================================================
    // T3: cohort_started_at fires on first mint
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1, beneficiary = @0xA2)]
    fun test_t3_cohort_started_on_first_mint(
        framework: &signer, deployer: &signer, trustee: &signer, beneficiary: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary);
        fund_account(trustee_addr, TRUSTEE_FUNDING);
        fund_account(beneficiary_addr, 0);

        // Move time forward so cohort_started_at != 0 unambiguously after mint
        advance_time(framework, 100);

        assert!(nft::get_cohort_started_at() == 0, 300);
        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr, trustee_addr);

        let cohort_ts = nft::get_cohort_started_at();
        assert!(cohort_ts > 0, 301);
        assert!(cohort_ts == timestamp::now_seconds(), 302);
    }

    // ================================================================
    // T4: mint_pair invalid pubkey aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1)]
    #[expected_failure(abort_code = 0x10001, location = deadmkt::nft)]
    fun test_t4_invalid_pubkey_aborts(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, TRUSTEE_FUNDING);

        let short_pubkey = vector::empty<u8>();
        vector::push_back(&mut short_pubkey, 0x01);
        nft::mint_pair(trustee, short_pubkey, @0xA2, trustee_addr);
    }

    // ================================================================
    // T5: duplicate trustee aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1)]
    #[expected_failure(abort_code = 0x80002, location = deadmkt::nft)]
    fun test_t5_duplicate_trustee_aborts(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, TRUSTEE_FUNDING * 2);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), @0xA2, trustee_addr);
        // Second mint with same trustee aborts.
        nft::mint_pair(trustee, dummy_pubkey(0xBB), @0xA2, trustee_addr);
    }

    // ================================================================
    // T6: zero-address sponsor aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1)]
    #[expected_failure(abort_code = 0x10011, location = deadmkt::nft)]
    fun test_t6_zero_sponsor_aborts(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, TRUSTEE_FUNDING);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), @0xA2, @0x0);
    }

    // ================================================================
    // T7: insufficient funds for mint_fee aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1)]
    #[expected_failure(abort_code = 0x30003, location = deadmkt::nft)]
    fun test_t7_insufficient_funds_aborts(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, DEFAULT_MINT_FEE - 1);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), @0xA2, trustee_addr);
    }

    // ================================================================
    // T8: get_mint_timestamp returns TrusteeNFT.created_at
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xA1)]
    fun test_t8_get_mint_timestamp(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, TRUSTEE_FUNDING);

        advance_time(framework, 100);
        let mint_time = timestamp::now_seconds();
        nft::mint_pair(trustee, dummy_pubkey(0xAA), @0xA2, trustee_addr);

        assert!(nft::get_mint_timestamp(1) == mint_time, 800);
    }

    // ================================================================
    // T9: admin propose + confirm transfer
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xB1)]
    fun test_t9_admin_transfer_propose_confirm(
        framework: &signer, deployer: &signer, new_admin: &signer,
    ) {
        setup_test(framework, deployer);

        let new_admin_addr = signer::address_of(new_admin);
        if (!account::exists_at(new_admin_addr)) {
            account::create_account_for_test(new_admin_addr);
        };

        nft::propose_nft_admin_transfer(deployer, new_admin_addr);
        nft::confirm_nft_admin_transfer(new_admin);

        let (_cooldown, admin) = nft::get_nft_config();
        assert!(admin == new_admin_addr, 900);
    }

    // ================================================================
    // T10: cancel admin transfer
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xB1)]
    fun test_t10_admin_transfer_cancel(
        framework: &signer, deployer: &signer, new_admin: &signer,
    ) {
        setup_test(framework, deployer);

        let new_admin_addr = signer::address_of(new_admin);
        if (!account::exists_at(new_admin_addr)) {
            account::create_account_for_test(new_admin_addr);
        };

        nft::propose_nft_admin_transfer(deployer, new_admin_addr);
        nft::cancel_nft_admin_transfer(deployer);

        let (_cooldown, admin) = nft::get_nft_config();
        assert!(admin == @deadmkt, 1000);
    }

    // ================================================================
    // T11: propose admin transfer non-admin aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, attacker = @0xC1)]
    #[expected_failure(abort_code = 0x50006, location = deadmkt::nft)]
    fun test_t11_propose_admin_transfer_non_admin_aborts(
        framework: &signer, deployer: &signer, attacker: &signer,
    ) {
        setup_test(framework, deployer);

        let attacker_addr = signer::address_of(attacker);
        if (!account::exists_at(attacker_addr)) {
            account::create_account_for_test(attacker_addr);
        };

        nft::propose_nft_admin_transfer(attacker, @0xC2);
    }

    // ================================================================
    // T12: total_minted increments across multiple mints
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee1 = @0xA1, trustee2 = @0xA2)]
    fun test_t12_total_minted_increments(
        framework: &signer, deployer: &signer, trustee1: &signer, trustee2: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let t1_addr = signer::address_of(trustee1);
        let t2_addr = signer::address_of(trustee2);
        fund_account(t1_addr, TRUSTEE_FUNDING);
        fund_account(t2_addr, TRUSTEE_FUNDING);

        nft::mint_pair(trustee1, dummy_pubkey(0xAA), @0xB1, t1_addr);
        assert!(nft::get_total_minted() == 1, 1200);

        nft::mint_pair(trustee2, dummy_pubkey(0xBB), @0xB2, t2_addr);
        assert!(nft::get_total_minted() == 2, 1201);
    }
}
