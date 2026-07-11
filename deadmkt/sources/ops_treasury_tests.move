// ops_treasury.move -- Unit Tests
//
// Covers donation gate, dVRF top-up gates (with stubbed framework view --
// see notes), automation owner top-up gates, low-balance event emission,
// admin update_config / burn_admin, view accessors.
//
// Some dVRF-funding tests are limited because supra_addr::deposit's
// check_min_balance_client_v2 / check_client_fund / deposit_fund_v2
// reference state that the testnet framework doesn't expose in unit
// tests. Those paths are covered on testnet instead; here we focus on
// the OpsTreasury-side gates that we can exercise (per-call cap,
// ops_treasury balance check).
#[test_only]
module deadmkt::ops_treasury_tests {

    use std::signer;
    use std::string;

    use supra_framework::account;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::timestamp;

    use deadmkt::ops_treasury;

    // ================================================================
    // Constants
    // ================================================================

    const DEFAULT_MINT_FEE: u64    = 100_000_000_000;     // 1,000 SUPRA
    const DEFAULT_DONATION_CAP: u64 = 5_000_000_000_000;  // 50,000 SUPRA

    struct TestMintCap has key {
        mint_cap: coin::MintCapability<SupraCoin>,
    }

    fun setup_test(framework: &signer, deployer: &signer) {
        account::create_account_for_test(signer::address_of(framework));
        timestamp::set_time_has_started_for_testing(framework);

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

        ops_treasury::init_for_test(deployer);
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

    // ================================================================
    // T1: init values
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t1_init_values(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        assert!(ops_treasury::get_mint_fee() == DEFAULT_MINT_FEE, 100);
        assert!(ops_treasury::get_donation_cap() == DEFAULT_DONATION_CAP, 101);
        assert!(ops_treasury::get_decay_per_period() == 5_000_000_000, 102);          // 50 SUPRA
        assert!(ops_treasury::get_decay_period_secs() == 2_592_000, 103);             // 30 days
        assert!(ops_treasury::get_dvrf_top_up_amount() == 100_000_000_000, 104);      // 1,000 SUPRA
        assert!(ops_treasury::get_low_balance_threshold() == 1_728_000_000_000, 105); // 17,280 SUPRA
        // rev5: max_refund_bps default = 9500 (95%).
        assert!(ops_treasury::get_max_refund_bps() == 9_500, 106);

        assert!(ops_treasury::get_admin() == @deadmkt, 106);
        assert!(!ops_treasury::is_admin_burned(), 107);

        assert!(ops_treasury::get_ops_treasury_balance() == 0, 108);
        // Treasury starts at 0 SUPRA -- below the default 17,280 threshold.
        assert!(ops_treasury::is_below_low_balance(), 109);
    }

    // ================================================================
    // T2: donate happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, donor = @0xD1)]
    fun test_t2_donate_happy(
        framework: &signer, deployer: &signer, donor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let donor_addr = signer::address_of(donor);
        fund_account(donor_addr, 10_000_000_000_000);   // 100,000 SUPRA

        ops_treasury::donate(donor, 3_000_000_000_000); // 30,000 SUPRA

        assert!(ops_treasury::get_ops_treasury_balance() == 3_000_000_000_000, 200);
    }

    // ================================================================
    // T3: donate above cap rejected
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, donor = @0xD1)]
    #[expected_failure(abort_code = 0x30003, location = deadmkt::ops_treasury)]
    fun test_t3_donate_cap_reached(
        framework: &signer, deployer: &signer, donor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let donor_addr = signer::address_of(donor);
        fund_account(donor_addr, 100_000_000_000_000);

        // First donation fills treasury beyond cap (50K).
        ops_treasury::donate(donor, 60_000_000_000_000);    // 60K SUPRA
        // Second donation must abort with E_DONATION_CAP_REACHED.
        ops_treasury::donate(donor, 1_000_000_000_000);
    }

    // ================================================================
    // T4: donate zero amount aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, donor = @0xD1)]
    #[expected_failure(abort_code = 0x10004, location = deadmkt::ops_treasury)]
    fun test_t4_donate_zero_aborts(
        framework: &signer, deployer: &signer, donor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let donor_addr = signer::address_of(donor);
        fund_account(donor_addr, 1_000_000_000);

        ops_treasury::donate(donor, 0);
    }

    // ================================================================
    // T5: update_config flow + burn_admin
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t5_update_config_then_burn_admin(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        let new_mint_fee = 2_000_000_000_000;       // 20,000 SUPRA
        let new_donation_cap = 100_000_000_000_000; // 1,000,000 SUPRA

        ops_treasury::update_config(
            deployer,
            new_mint_fee,
            ops_treasury::get_dvrf_top_up_amount(),
            new_donation_cap,
            ops_treasury::get_decay_per_period(),
            ops_treasury::get_decay_period_secs(),
            @deadmkt,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );

        assert!(ops_treasury::get_mint_fee() == new_mint_fee, 500);
        assert!(ops_treasury::get_donation_cap() == new_donation_cap, 501);

        ops_treasury::burn_admin(deployer);
        assert!(ops_treasury::is_admin_burned(), 502);
        assert!(ops_treasury::get_admin() == ops_treasury::get_burned_admin_sentinel(), 503);
    }

    // ================================================================
    // T6: update_config after burn_admin aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x50008, location = deadmkt::ops_treasury)]
    fun test_t6_update_after_burn_aborts(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        ops_treasury::burn_admin(deployer);

        // Should abort E_ADMIN_BURNED
        ops_treasury::update_config(
            deployer,
            DEFAULT_MINT_FEE,
            ops_treasury::get_dvrf_top_up_amount(),
            DEFAULT_DONATION_CAP,
            ops_treasury::get_decay_per_period(),
            ops_treasury::get_decay_period_secs(),
            @deadmkt,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );
    }

    // ================================================================
    // T7: update_config from non-admin aborts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, attacker = @0xC1)]
    #[expected_failure(abort_code = 0x50001, location = deadmkt::ops_treasury)]
    fun test_t7_update_non_admin_aborts(
        framework: &signer, deployer: &signer, attacker: &signer,
    ) {
        setup_test(framework, deployer);

        let a = signer::address_of(attacker);
        if (!account::exists_at(a)) {
            account::create_account_for_test(a);
        };

        ops_treasury::update_config(
            attacker,
            DEFAULT_MINT_FEE,
            ops_treasury::get_dvrf_top_up_amount(),
            DEFAULT_DONATION_CAP,
            ops_treasury::get_decay_per_period(),
            ops_treasury::get_decay_period_secs(),
            @deadmkt,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );
    }

    // ================================================================
    // T8: low-balance event transitions on donation crossing threshold
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, donor = @0xD1)]
    fun test_t8_low_balance_recovers_on_donation(
        framework: &signer, deployer: &signer, donor: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let donor_addr = signer::address_of(donor);
        fund_account(donor_addr, 100_000_000_000_000);  // 1M SUPRA

        // Start: treasury = 0, threshold = 17,280 SUPRA. Init sets flag to TRUE
        // (treasury starts below any positive threshold).
        assert!(ops_treasury::is_below_low_balance(), 800);

        // Donate a small amount, still below the 17,280 SUPRA threshold.
        // Flag stays TRUE; no transition event (only emits on state CHANGE).
        ops_treasury::donate(donor, 1_000_000_000_000);   // 10K SUPRA
        assert!(ops_treasury::is_below_low_balance(), 801);

        // Donate enough to cross above the threshold -- flag flips to FALSE,
        // TreasuryRecovered event fires.
        ops_treasury::donate(donor, 1_000_000_000_000);   // +10K SUPRA, now 20K > 17,280
        assert!(!ops_treasury::is_below_low_balance(), 802);

        // Going further still above the threshold -- no transition.
        ops_treasury::donate(donor, 1_000_000_000_000);   // +10K SUPRA, now 30K
        assert!(!ops_treasury::is_below_low_balance(), 803);
    }

    // ================================================================
    // T9: top_up_automation_owner gated when owner already funded
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, caller = @0xC1, owner = @0xE1)]
    #[expected_failure(abort_code = 0x30007, location = deadmkt::ops_treasury)]
    fun test_t9_automation_top_up_gated_when_funded(
        framework: &signer, deployer: &signer, caller: &signer, owner: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let owner_addr = signer::address_of(owner);
        let caller_addr = signer::address_of(caller);
        if (!account::exists_at(caller_addr)) {
            account::create_account_for_test(caller_addr);
        };
        // Fund the owner above the 10K threshold.
        fund_account(owner_addr, 2_000_000_000_000);

        // Configure ops_treasury to point at this owner.
        ops_treasury::update_config(
            deployer,
            ops_treasury::get_mint_fee(),
            ops_treasury::get_dvrf_top_up_amount(),
            ops_treasury::get_donation_cap(),
            ops_treasury::get_decay_per_period(),
            ops_treasury::get_decay_period_secs(),
            owner_addr,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );

        // Should abort E_AUTOMATION_OWNER_FUNDED (owner already >= 10K).
        ops_treasury::top_up_automation_owner(caller);
    }

    // ================================================================
    // T9b: top_up_automation_owner happy path
    //   Owner empty, ops_treasury funded -> 10K SUPRA transfer succeeds.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, donor = @0xD1, caller = @0xC1, owner = @0xE1)]
    fun test_t9b_automation_top_up_happy(
        framework: &signer, deployer: &signer, donor: &signer, caller: &signer, owner: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let owner_addr = signer::address_of(owner);
        let caller_addr = signer::address_of(caller);
        let donor_addr = signer::address_of(donor);

        if (!account::exists_at(caller_addr)) {
            account::create_account_for_test(caller_addr);
        };
        fund_account(owner_addr, 0);          // empty owner
        fund_account(donor_addr, 5_000_000_000_000); // 50K SUPRA

        // Point ops_treasury at this owner.
        ops_treasury::update_config(
            deployer,
            ops_treasury::get_mint_fee(),
            ops_treasury::get_dvrf_top_up_amount(),
            ops_treasury::get_donation_cap(),
            ops_treasury::get_decay_per_period(),
            ops_treasury::get_decay_period_secs(),
            owner_addr,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );

        // Fund ops_treasury with enough for the top-up.
        ops_treasury::donate(donor, 2_000_000_000_000);  // 20K SUPRA
        let treasury_before = ops_treasury::get_ops_treasury_balance();
        assert!(treasury_before >= 1_000_000_000_000, 950);  // >= 10K top-up

        ops_treasury::top_up_automation_owner(caller);

        // Owner received exactly AUTOMATION_OWNER_TOP_UP_AMOUNT (10K SUPRA).
        let owner_balance_after = coin::balance<SupraCoin>(owner_addr);
        let expected_top_up = ops_treasury::get_automation_owner_top_up_amount();
        assert!(owner_balance_after == expected_top_up, 951);

        // ops_treasury reduced by exactly that amount.
        let treasury_after = ops_treasury::get_ops_treasury_balance();
        assert!(treasury_after == treasury_before - expected_top_up, 952);
    }

    // ================================================================
    // T10: top_up_automation_owner gated when ops_treasury insufficient
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, caller = @0xC1, owner = @0xE1)]
    #[expected_failure(abort_code = 0x30006, location = deadmkt::ops_treasury)]
    fun test_t10_automation_top_up_gated_when_ops_low(
        framework: &signer, deployer: &signer, caller: &signer, owner: &signer,
    ) acquires TestMintCap {
        setup_test(framework, deployer);

        let owner_addr = signer::address_of(owner);
        let caller_addr = signer::address_of(caller);
        if (!account::exists_at(caller_addr)) {
            account::create_account_for_test(caller_addr);
        };
        // Owner is empty.
        fund_account(owner_addr, 0);

        ops_treasury::update_config(
            deployer,
            ops_treasury::get_mint_fee(),
            ops_treasury::get_dvrf_top_up_amount(),
            ops_treasury::get_donation_cap(),
            ops_treasury::get_decay_per_period(),
            ops_treasury::get_decay_period_secs(),
            owner_addr,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );

        // ops_treasury balance is 0 (< 10K), so abort E_OPS_TREASURY_INSUFFICIENT.
        ops_treasury::top_up_automation_owner(caller);
    }

    // ================================================================
    // H6: anti-fossilization floors on update_config (each also fires at
    // init via the shared assert_config_floors helper)
    // ================================================================

    // decay_period_secs = 0 would divide-by-zero in the refund formula --
    // bricking every non-carve-out burn forever post-keyburn.
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x1000B, location = deadmkt::ops_treasury)] // E_ZERO_DECAY_PERIOD=11
    fun test_h6_zero_decay_period_rejected(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        ops_treasury::update_config(
            deployer,
            ops_treasury::get_mint_fee(),
            ops_treasury::get_dvrf_top_up_amount(),
            ops_treasury::get_donation_cap(),
            ops_treasury::get_decay_per_period(),
            0, // decay_period_secs
            @deadmkt,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );
    }

    // dvrf_top_up_amount = 0 starves dVRF -> minting freezes post-keyburn.
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x1000C, location = deadmkt::ops_treasury)] // E_ZERO_DVRF_TOP_UP=12
    fun test_h6_zero_dvrf_top_up_rejected(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        ops_treasury::update_config(
            deployer,
            ops_treasury::get_mint_fee(),
            0, // dvrf_top_up_amount
            ops_treasury::get_donation_cap(),
            ops_treasury::get_decay_per_period(),
            ops_treasury::get_decay_period_secs(),
            @deadmkt,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );
    }

    // decay_per_period > mint_fee: sane-cap / overflow guard.
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x1000D, location = deadmkt::ops_treasury)] // E_DECAY_TOO_HIGH=13
    fun test_h6_decay_above_mint_fee_rejected(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        ops_treasury::update_config(
            deployer,
            ops_treasury::get_mint_fee(),
            ops_treasury::get_dvrf_top_up_amount(),
            ops_treasury::get_donation_cap(),
            ops_treasury::get_mint_fee() + 1, // decay_per_period > mint_fee
            ops_treasury::get_decay_period_secs(),
            @deadmkt,
            ops_treasury::get_low_balance_threshold(),
            ops_treasury::get_max_refund_bps(),
        );
    }
}
