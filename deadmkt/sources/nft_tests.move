// nft.move -- Unit Tests
//
// Tests match the formal specification in nft.spec.move.
// Uses real SupraCoin minting to exercise the full NFT lifecycle.
// Run with: `aptos move test --filter nft_tests`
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
    use deadmkt::escrow;
    use deadmkt::pool_config;

    // ================================================================
    // Constants
    // ================================================================

    const DEFAULT_BOND: u64 = 1000000000000; // 10_000 SUPRA (8 decimals)
    const DEFAULT_LOCK: u64 = 2592000;       // 30 days
    const SMALL_BOND: u64 = 100000000;       // 1 SUPRA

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
        timestamp::set_time_has_started_for_testing(framework);

        if (!account::exists_at(signer::address_of(framework))) {
            account::create_account_for_test(signer::address_of(framework));
        };

        let deployer_addr = signer::address_of(deployer);
        if (!account::exists_at(deployer_addr)) {
            account::create_account_for_test(deployer_addr);
        };

        // Initialize SupraCoin -- keep mint_cap for funding test accounts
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

        let (bond, lock, _cooldown, admin) = nft::get_nft_config();
        assert!(bond == DEFAULT_BOND, 101);
        assert!(lock == DEFAULT_LOCK, 102);
        assert!(admin == @deadmkt, 103);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t1b_vault_balance_zero(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        assert!(nft::get_bond_vault_balance() == 0, 110);
    }

    // ================================================================
    // T2: Mint pair -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t2_mint_pair_happy(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);

        fund_account(trustee_addr, DEFAULT_BOND + 1000);
        fund_account(beneficiary_addr, 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr);

        assert!(nft::is_trustee(trustee_addr) == true, 200);

        let (has_id, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        assert!(has_id == true, 201);
        assert!(nft_id == 1, 202);
        assert!(nft::get_total_minted() == 1, 203);
        assert!(nft::get_bond_vault_balance() == DEFAULT_BOND, 204);

        let (has_bond, bond_nft_id, bond_amount, _unlock) = nft::get_mint_bond(trustee_addr);
        assert!(has_bond == true, 205);
        assert!(bond_nft_id == 1, 206);
        assert!(bond_amount == DEFAULT_BOND, 207);

        assert!(coin::balance<SupraCoin>(trustee_addr) == 1000, 208);
        assert!(nft::is_burned(1) == false, 209);
    }

    // ================================================================
    // T2b: Sequential mints -- IDs increment
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, t1 = @0xBEEF, t2 = @0xFACE, b1 = @0xCAFE, b2 = @0xDEAF)]
    fun test_t2b_sequential_mint(
        framework: &signer, deployer: &signer,
        t1: &signer, t2: &signer, b1: &signer, b2: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        fund_account(signer::address_of(t1), DEFAULT_BOND);
        fund_account(signer::address_of(t2), DEFAULT_BOND);
        fund_account(signer::address_of(b1), 0);
        fund_account(signer::address_of(b2), 0);

        nft::mint_pair(t1, dummy_pubkey(0x11), signer::address_of(b1));
        nft::mint_pair(t2, dummy_pubkey(0x22), signer::address_of(b2));

        let (_, id1) = nft::get_trustee_nft_id(signer::address_of(t1));
        let (_, id2) = nft::get_trustee_nft_id(signer::address_of(t2));
        assert!(id1 == 1, 210);
        assert!(id2 == 2, 211);
        assert!(nft::get_total_minted() == 2, 212);
        assert!(nft::get_bond_vault_balance() == DEFAULT_BOND * 2, 213);
    }

    // ================================================================
    // T3: Duplicate mint
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 524290, location = deadmkt::nft)]
    fun test_t3_duplicate_mint(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        fund_account(signer::address_of(trustee), DEFAULT_BOND * 2);
        fund_account(signer::address_of(beneficiary_acct), 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));
        nft::mint_pair(trustee, dummy_pubkey(0xBB), signer::address_of(beneficiary_acct)); // E_ALREADY_HAS_NFT
    }

    // ================================================================
    // T3b/c: Invalid pubkey
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF)]
    #[expected_failure(abort_code = 65537, location = deadmkt::nft)]
    fun test_t3b_invalid_pubkey_length(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        fund_account(signer::address_of(trustee), DEFAULT_BOND);

        let short_key = vector::empty<u8>();
        let i = 0;
        while (i < 16) { vector::push_back(&mut short_key, 0xAB); i = i + 1; };
        nft::mint_pair(trustee, short_key, @0xDEAD);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF)]
    #[expected_failure(abort_code = 65537, location = deadmkt::nft)]
    fun test_t3c_empty_pubkey(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        fund_account(signer::address_of(trustee), DEFAULT_BOND);
        nft::mint_pair(trustee, vector::empty<u8>(), @0xDEAD);
    }

    // ================================================================
    // T4: Insufficient funds
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF)]
    #[expected_failure(abort_code = 196611, location = deadmkt::nft)]
    fun test_t4_insufficient_funds(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        fund_account(signer::address_of(trustee), DEFAULT_BOND - 1);
        nft::mint_pair(trustee, dummy_pubkey(0xAA), @0xDEAD); // E_INSUFFICIENT_FUNDS
    }

    // ================================================================
    // T5: Reclaim bond -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t5_reclaim_bond_happy(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);

        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));
        assert!(coin::balance<SupraCoin>(trustee_addr) == 0, 500);

        advance_time(framework, DEFAULT_LOCK + 1);
        nft::reclaim_mint_bond(trustee);

        assert!(coin::balance<SupraCoin>(trustee_addr) == DEFAULT_BOND, 501);
        assert!(nft::get_bond_vault_balance() == 0, 502);

        let (has_bond, _, _, _) = nft::get_mint_bond(trustee_addr);
        assert!(has_bond == false, 503);
        assert!(nft::is_trustee(trustee_addr) == true, 504);
    }

    // ================================================================
    // T6: Reclaim bond -- still locked
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327685, location = deadmkt::nft)]
    fun test_t6_reclaim_still_locked(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        fund_account(signer::address_of(trustee), DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));
        advance_time(framework, DEFAULT_LOCK / 2);
        nft::reclaim_mint_bond(trustee); // E_BOND_STILL_LOCKED
    }

    // ================================================================
    // T7: Reclaim bond -- no TrusteeNFT
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF)]
    #[expected_failure(abort_code = 393225, location = deadmkt::nft)]
    fun test_t7_reclaim_no_nft(framework: &signer, deployer: &signer, trustee: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(trustee));
        nft::reclaim_mint_bond(trustee); // E_NFT_NOT_FOUND
    }

    // ================================================================
    // T8: Burn pair -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t8_burn_pair_happy(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);

        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(beneficiary_addr, 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);

        advance_time(framework, DEFAULT_LOCK + 1);
        nft::reclaim_mint_bond(trustee);

        nft::burn_pair(beneficiary_acct, nft_id);

        assert!(nft::is_trustee(trustee_addr) == false, 800);
        assert!(nft::is_burned(nft_id) == true, 801);
        assert!(nft::get_total_minted() == 1, 802);
    }

    // ================================================================
    // T8b: Burn with auto-return of bond
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t8b_burn_auto_return_bond(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);

        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(beneficiary_addr, 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);

        advance_time(framework, DEFAULT_LOCK + 1);
        assert!(coin::balance<SupraCoin>(trustee_addr) == 0, 810);

        // Burn without reclaiming -- auto-returns bond
        nft::burn_pair(beneficiary_acct, nft_id);

        assert!(coin::balance<SupraCoin>(trustee_addr) == DEFAULT_BOND, 811);
        assert!(nft::get_bond_vault_balance() == 0, 812);
    }

    // ================================================================
    // T9: Burn -- not beneficiary
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327688, location = deadmkt::nft)]
    fun test_t9_burn_not_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        fund_account(signer::address_of(trustee), DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);
        fund_account(signer::address_of(rando), 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));
        let (_, nft_id) = nft::get_trustee_nft_id(signer::address_of(trustee));
        advance_time(framework, DEFAULT_LOCK + 1);

        nft::burn_pair(rando, nft_id); // E_NOT_BENEFICIARY
    }

    // ================================================================
    // T10: Burn -- bond still locked
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327685, location = deadmkt::nft)]
    fun test_t10_burn_bond_locked(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        fund_account(signer::address_of(trustee), DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));
        let (_, nft_id) = nft::get_trustee_nft_id(signer::address_of(trustee));

        nft::burn_pair(beneficiary_acct, nft_id); // E_BOND_STILL_LOCKED
    }

    // ================================================================
    // T11: Burn -- already burned
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196618, location = deadmkt::nft)]
    fun test_t11_burn_already_burned(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        fund_account(signer::address_of(trustee), DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));
        let (_, nft_id) = nft::get_trustee_nft_id(signer::address_of(trustee));
        advance_time(framework, DEFAULT_LOCK + 1);

        nft::burn_pair(beneficiary_acct, nft_id);
        nft::burn_pair(beneficiary_acct, nft_id); // E_NFT_BURNED
    }

    // ================================================================
    // T12: Zero bond mint
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF)]
    fun test_t12_zero_bond_mint(framework: &signer, deployer: &signer, trustee: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(trustee));

        nft::update_bond_config(deployer, 0, 60);
        nft::mint_pair(trustee, dummy_pubkey(0xAA), @0xDEAD);

        assert!(nft::is_trustee(signer::address_of(trustee)) == true, 1200);
        assert!(nft::get_bond_vault_balance() == 0, 1201);

        let (has_bond, _, amount, _) = nft::get_mint_bond(signer::address_of(trustee));
        assert!(has_bond == true, 1202);
        assert!(amount == 0, 1203);
    }

    // ================================================================
    // View function coverage
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_is_trustee_empty(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        assert!(nft::is_trustee(@0xDEAD) == false, 9900);
        assert!(nft::is_trustee(@deadmkt) == false, 9902);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_is_burned_nonexistent(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        assert!(nft::is_burned(0) == false, 9930);
        assert!(nft::is_burned(999) == false, 9931);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_get_mint_bond_empty(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        let (has, nft_id, amount, unlock) = nft::get_mint_bond(@0xDEAD);
        assert!(has == false, 9910);
        assert!(nft_id == 0, 9911);
        assert!(amount == 0, 9912);
        assert!(unlock == 0, 9913);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_get_trustee_nft_id_empty(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        let (has, id) = nft::get_trustee_nft_id(@0xDEAD);
        assert!(has == false, 9920);
        assert!(id == 0, 9921);
    }

    // ================================================================
    // Config update tests
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t13_update_bond_config(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        nft::update_bond_config(deployer, SMALL_BOND, 600);
        let (bond, lock, _cooldown, admin) = nft::get_nft_config();
        assert!(bond == SMALL_BOND, 1300);
        assert!(lock == 600, 1301);
        assert!(admin == @deadmkt, 1302);
    }

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327686, location = deadmkt::nft)]
    fun test_t14_update_config_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        nft::update_bond_config(rando, 0, 60);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65543, location = deadmkt::nft)]
    fun test_t15_lock_too_short(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        nft::update_bond_config(deployer, SMALL_BOND, 30);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t16_zero_bond(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        nft::update_bond_config(deployer, 0, 60);
        let (bond, lock, _, _) = nft::get_nft_config();
        assert!(bond == 0, 1600);
        assert!(lock == 60, 1601);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t16b_minimum_lock_boundary(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        nft::update_bond_config(deployer, SMALL_BOND, 60);
        let (_, lock, _, _) = nft::get_nft_config();
        assert!(lock == 60, 1610);
    }

    // ================================================================
    // Admin transfer tests
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE)]
    fun test_t17_admin_transfer(framework: &signer, deployer: &signer, new_admin: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(new_admin));
        nft::propose_nft_admin_transfer(deployer, signer::address_of(new_admin));
        let (_, _, _, admin) = nft::get_nft_config();
        assert!(admin == @deadmkt, 1700);
        nft::confirm_nft_admin_transfer(new_admin);
        let (_, _, _, admin) = nft::get_nft_config();
        assert!(admin == signer::address_of(new_admin), 1701);
    }

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE)]
    fun test_t18_cancel_admin_transfer(framework: &signer, deployer: &signer, new_admin: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(new_admin));
        nft::propose_nft_admin_transfer(deployer, signer::address_of(new_admin));
        nft::cancel_nft_admin_transfer(deployer);
        let (_, _, _, admin) = nft::get_nft_config();
        assert!(admin == @deadmkt, 1800);
    }

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE, wrong = @0xDEAD)]
    #[expected_failure(abort_code = 327693, location = deadmkt::nft)]
    fun test_t17b_wrong_confirmer(
        framework: &signer, deployer: &signer, new_admin: &signer, wrong: &signer,
    ) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(new_admin));
        account::create_account_for_test(signer::address_of(wrong));
        nft::propose_nft_admin_transfer(deployer, signer::address_of(new_admin));
        nft::confirm_nft_admin_transfer(wrong);
    }

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE)]
    fun test_t17c_new_admin_can_update(framework: &signer, deployer: &signer, new_admin: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(new_admin));
        nft::propose_nft_admin_transfer(deployer, signer::address_of(new_admin));
        nft::confirm_nft_admin_transfer(new_admin);
        nft::update_bond_config(new_admin, SMALL_BOND, 120);
        let (bond, lock, _cooldown, admin) = nft::get_nft_config();
        assert!(bond == SMALL_BOND, 1720);
        assert!(lock == 120, 1721);
        assert!(admin == signer::address_of(new_admin), 1722);
    }

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE)]
    #[expected_failure(abort_code = 327686, location = deadmkt::nft)]
    fun test_t17d_old_admin_rejected(framework: &signer, deployer: &signer, new_admin: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(new_admin));
        nft::propose_nft_admin_transfer(deployer, signer::address_of(new_admin));
        nft::confirm_nft_admin_transfer(new_admin);
        nft::update_bond_config(deployer, 0, 60); // E_NOT_ADMIN
    }

    #[test(framework = @0x1, deployer = @deadmkt, new1 = @0xACE, new2 = @0xABCD)]
    #[expected_failure(abort_code = 524302, location = deadmkt::nft)]
    fun test_duplicate_transfer_proposal(
        framework: &signer, deployer: &signer, new1: &signer, new2: &signer,
    ) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(new1));
        account::create_account_for_test(signer::address_of(new2));
        nft::propose_nft_admin_transfer(deployer, signer::address_of(new1));
        nft::propose_nft_admin_transfer(deployer, signer::address_of(new2));
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65547, location = deadmkt::nft)]
    fun test_propose_zero_admin(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        nft::propose_nft_admin_transfer(deployer, @0x0);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65547, location = deadmkt::nft)]
    fun test_propose_self_admin(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        nft::propose_nft_admin_transfer(deployer, @deadmkt);
    }

    // ================================================================
    // Missing negative tests
    // ================================================================

    // Double reclaim -- bond already reclaimed
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 393220, location = deadmkt::nft)]
    fun test_double_reclaim(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);
        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));

        advance_time(framework, DEFAULT_LOCK + 1);
        nft::reclaim_mint_bond(trustee);
        nft::reclaim_mint_bond(trustee); // E_NO_MINT_BOND
    }

    // ================================================================
    // Missing positive verification
    // ================================================================

    // Verify pubkey value after mint
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_pubkey_value_after_mint(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);

        let input_pubkey = dummy_pubkey(0x42);
        nft::mint_pair(trustee, copy input_pubkey, signer::address_of(beneficiary_acct));

        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        let stored_pubkey = nft::get_trustee_pubkey(nft_id);
        assert!(stored_pubkey == input_pubkey, 5000);
    }

    // Verify beneficiary address after mint
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_beneficiary_address_after_mint(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(beneficiary_addr, 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr);

        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        let stored_beneficiary = nft::get_beneficiary(nft_id);
        assert!(stored_beneficiary == beneficiary_addr, 5100);
    }

    // Verify trustee address lookup via nft_id
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_trustee_address_after_mint(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));

        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        let stored_trustee = nft::get_trustee_address(nft_id);
        assert!(stored_trustee == trustee_addr, 5200);
    }

    // Verify mint bond details
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_mint_bond_details(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(signer::address_of(beneficiary_acct), 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), signer::address_of(beneficiary_acct));

        let (has_bond, nft_id, amount, lock_until) = nft::get_mint_bond(trustee_addr);
        assert!(has_bond == true, 5300);
        assert!(amount == DEFAULT_BOND, 5301);
        assert!(lock_until > 0, 5302);
        assert!(nft_id == 1, 5303);
    }

    // ================================================================
    // R58: Burn with active escrow
    // ================================================================

    /// Full framework setup for tests that need escrow + pool_config.
    fun setup_full(framework: &signer, deployer: &signer) {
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
        nft::init_for_test(deployer);
        escrow::init_for_test(deployer);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196624, location = deadmkt::nft)] // E_ESCROW_EXISTS = 16, invalid_state category
    fun test_r58_burn_with_active_escrow(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(beneficiary_addr, 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);

        // Register trader -- sets NFTRegistry.active_escrows[nft_id] = true
        escrow::register_trader(trustee, nft_id, 30, true);

        // Advance past bond lock
        advance_time(framework, DEFAULT_LOCK + 1);
        nft::reclaim_mint_bond(trustee);

        // Try to burn while escrow is active -- should abort E_ESCROW_EXISTS
        nft::burn_pair(beneficiary_acct, nft_id);
    }

    // ================================================================
    // R51: Burn cooldown after deregistration
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327695, location = deadmkt::nft)] // E_BURN_COOLDOWN = 15, permission_denied
    fun test_r51_burn_during_cooldown(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(beneficiary_addr, 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);

        // Register then deregister -- sets deregistered_at
        escrow::register_trader(trustee, nft_id, 30, true);
        advance_time(framework, DEFAULT_LOCK + 1); // past bond lock
        escrow::deregister_trader(beneficiary_acct, nft_id);

        // Reclaim bond (lock expired)
        nft::reclaim_mint_bond(trustee);

        // Try to burn immediately after deregistration -- cooldown not elapsed
        // deregistered_at = now, burn_cooldown_seconds = 3600
        nft::burn_pair(beneficiary_acct, nft_id);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_r51_burn_after_cooldown(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        fund_account(trustee_addr, DEFAULT_BOND);
        fund_account(beneficiary_addr, 0);

        nft::mint_pair(trustee, dummy_pubkey(0xAA), beneficiary_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);

        // Register then deregister
        escrow::register_trader(trustee, nft_id, 30, true);
        advance_time(framework, DEFAULT_LOCK + 1);
        escrow::deregister_trader(beneficiary_acct, nft_id);
        nft::reclaim_mint_bond(trustee);

        // Advance past cooldown (3600 seconds)
        advance_time(framework, 3601);

        // Burn should succeed now
        nft::burn_pair(beneficiary_acct, nft_id);
        assert!(nft::is_burned(nft_id) == true, 5400);
    }
}
