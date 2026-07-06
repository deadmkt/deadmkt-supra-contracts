// tokens.move -- Unit Tests (TDD)
//
// Tests match the formal specification in tokens.spec.move.
// Written BEFORE implementation -- all tests fail until tokens.move exists.
// Run with: `supra move test --filter tokens_tests`
#[test_only]
module deadmkt::tokens_tests {

    use std::signer;
    use std::vector;
    use std::string;
    use std::option;

    use supra_framework::timestamp;
    use supra_framework::block;
    use supra_framework::account;
    use supra_framework::reconfiguration;
    use supra_framework::chain_id;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::object;
    use supra_framework::fungible_asset;

    use deadmkt::nft;
    use deadmkt::escrow;
    use deadmkt::pool_config;
    use deadmkt::tokens;
    use deadmkt::ops_treasury;
    use deadmkt::exits;

    // ================================================================
    // Constants
    // ================================================================

    const NFT_BOND: u64 = 1000000000000;   // 10_000 SUPRA (matches nft::DEFAULT_BOND_AMOUNT)
    const SUPRA_DECIMALS: u64 = 100000000;  // 10^8
    const TOKEN_DECIMALS: u64 = 100000;     // 10^5
    const SECONDS_PER_DAY: u64 = 86400;

    // 10 tokens per SUPRA = 1_000_000 token base units per 100_000_000 SUPRA quants
    // So 1 SUPRA = 10 * 100_000 = 1_000_000 token base units
    // Mint 330 tokens = 330 * 100_000 = 33_000_000 base units
    // Cost = 990 tokens / 10 = 99 SUPRA = 9_900_000_000 quants

    const EVEN_AMOUNT: u64 = 33000000;      // 330 tokens in base units (5 dec)
    const EVEN_SUPRA: u64 = 9900000000;     // 99 SUPRA for 990 tokens

    const RATIO_M: u64 = 30000000;          // 300 tokens
    const RATIO_K: u64 = 30000000;          // 300 tokens
    const RATIO_T: u64 = 40000000;          // 400 tokens
    const RATIO_SUPRA: u64 = 10000000000;   // 100 SUPRA for 1000 tokens

    // ================================================================
    // Test-only resources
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

    /// Full framework + all modules setup.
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

        // SupraCoin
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

        // Modules (dependency order)
        pool_config::init_for_test(deployer);
        ops_treasury::init_for_test(deployer);
        nft::init_for_test(deployer);
        escrow::init_for_test(deployer);
        tokens::init_for_test(deployer);

        // Configure testnet timing (production defaults are 8-day hold, etc.)
        // dvrf_enabled = false (tests use simulate_dvrf_callback_for_test)
        tokens::update_mint_config(deployer, 0, 100, 518400, 10800, false);
    }

    fun fund_supra(addr: address, amount: u64) acquires TestMintCap {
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

    /// Mint NFT pair, register trader, fund with SUPRA for minting.
    fun setup_registered_trader(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_addr: address,
        supra_amount: u64,
    ): u64 acquires TestMintCap {
        setup_full(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_supra(trustee_addr, NFT_BOND + supra_amount);
        fund_supra(beneficiary_addr, 0);
        nft::mint_trustee_nft(trustee, dummy_pubkey(0xAA), trustee_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        escrow::register_trader(trustee, nft_id, 30, true);
        nft_id
    }

    /// Setup a second registered trader (reuses existing framework/deployer).
    fun setup_second_trader(
        trustee: &signer, beneficiary_addr: address,
        supra_amount: u64,
    ): u64 acquires TestMintCap {
        let trustee_addr = signer::address_of(trustee);
        fund_supra(trustee_addr, NFT_BOND + supra_amount);
        fund_supra(beneficiary_addr, 0);
        nft::mint_trustee_nft(trustee, dummy_pubkey(0xBB), trustee_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        escrow::register_trader(trustee, nft_id, 30, true);
        nft_id
    }

    // ================================================================
    // T-TK-01: init_module defaults
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_tk_01_init_defaults(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);

        // Treasury starts empty
        assert!(tokens::get_treasury_balance() == 0, 101);

        // PendingMintEscrow starts empty
        assert!(tokens::get_pending_escrow_balance() == 0, 102);

        // GlobalMintState defaults
        let (state, period_end, hold_duration, block_end, rotation_idx) =
            tokens::get_mint_state();
        assert!(state == 0, 103);       // AWAITING_TRIGGER
        assert!(period_end == 0, 104);
        assert!(hold_duration == 0, 105);
        assert!(block_end == 0, 106);
        assert!(rotation_idx == 0, 107);

        // Circulating supply starts at zero
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(cm == 0, 108);
        assert!(ck == 0, 109);
        assert!(ct == 0, 110);

        // Total minted starts at zero
        let (tm, tk, tt) = tokens::get_total_minted();
        assert!(tm == 0, 111);
        assert!(tk == 0, 112);
        assert!(tt == 0, 113);

        // Minting is not open (AWAITING_TRIGGER != OPEN)
        assert!(tokens::is_minting_open() == false, 114);

        // Trigger fields default to zero/empty
        // (L145-146 in spec: trigger_address == 0x0, trigger_supra == 0)
        // Verified indirectly: pending_escrow == 0 implies no trigger SUPRA held
        // and state == AWAITING_TRIGGER implies no active trigger
        // For direct verification, we rely on get_mint_state returning
        // rotation_index == 0 (which shares GlobalMintState access)

        // LockConfig defaults (L155-156 in spec)
        // min_lock == 3600, max_lock == 2592000
        // Verified by: TK-27 fails at duration 1 (< 3600 min)
        // and TK-28 fails at duration 2678400 (> 2592000 max)
    }

    // ================================================================
    // T-TK-02: EMM, KAY, TEE registered with 5 decimals
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_tk_02_token_registration(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);

        // All three tokens have metadata addresses
        let emm_addr = tokens::get_metadata_address(0);
        let kay_addr = tokens::get_metadata_address(1);
        let tee_addr = tokens::get_metadata_address(2);

        // Addresses are valid (non-zero) and distinct
        assert!(emm_addr != @0x0, 201);
        assert!(kay_addr != @0x0, 202);
        assert!(tee_addr != @0x0, 203);
        assert!(emm_addr != kay_addr, 204);
        assert!(kay_addr != tee_addr, 205);
        assert!(emm_addr != tee_addr, 206);

        // Verify decimals via FA metadata
        let emm_obj = object::address_to_object<fungible_asset::Metadata>(emm_addr);
        let kay_obj = object::address_to_object<fungible_asset::Metadata>(kay_addr);
        let tee_obj = object::address_to_object<fungible_asset::Metadata>(tee_addr);
        assert!(fungible_asset::decimals(emm_obj) == 5, 207);
        assert!(fungible_asset::decimals(kay_obj) == 5, 208);
        assert!(fungible_asset::decimals(tee_obj) == 5, 209);
    }

    // ================================================================
    // T-TK-03 to T-TK-05: validate_amounts
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_03_validate_even_mint(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        // 330, 330, 330 -- perfectly even, should pass
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // Verify PendingMintEscrow received SUPRA
        assert!(tokens::get_pending_escrow_balance() == EVEN_SUPRA, 301);

        // Verify Treasury unchanged
        assert!(tokens::get_treasury_balance() == 0, 302);

        // Verify circulating unchanged (not minted yet)
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(cm == 0 && ck == 0 && ct == 0, 303);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_04_validate_334_ratio(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), RATIO_SUPRA);

        // 300, 300, 400 -- exact 3,3,4 boundary
        tokens::request_mint(trustee, RATIO_M, RATIO_K, RATIO_T);
        assert!(tokens::get_pending_escrow_balance() == RATIO_SUPRA, 401);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_BASE_RATIO_LIMIT_EXCEEDED or E_DELTA_RATIO_LIMIT_EXCEEDED
    fun test_tk_05_validate_reject_skewed(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), RATIO_SUPRA);

        // 200, 300, 500 -- too skewed, should fail
        tokens::request_mint(trustee, 20000000, 30000000, 50000000);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_TOTAL_NOT_DIVISIBLE_BY_10
    fun test_tk_05b_validate_reject_not_div_10(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), RATIO_SUPRA);

        // 333, 333, 333 = 999, not divisible by 10
        tokens::request_mint(trustee, 33300000, 33300000, 33300000);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_ZERO_AMOUNT
    fun test_tk_05c_validate_reject_zero(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), RATIO_SUPRA);

        // 0, 500, 500 -- zero amount
        tokens::request_mint(trustee, 0, 50000000, 50000000);
    }

    // ================================================================
    // T-TK-06 to T-TK-08: request_mint first mint path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_06_first_mint_creates_pending(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // NftMintState created with pending mint
        let trustee_addr = signer::address_of(trustee);
        let (first_completed, has_pending) = tokens::get_nft_mint_state(trustee_addr);
        assert!(first_completed == false, 601);  // not completed until claim
        assert!(has_pending == true, 602);

        // GlobalMintState unchanged (first mint skips DVRF)
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 0, 603);  // still AWAITING_TRIGGER
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_HAS_PENDING_MINT (hold still active)
    fun test_tk_07_reject_double_mint(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 2);

        // Set non-zero first mint hold so the pending is NOT auto-claimable
        tokens::update_mint_config(deployer, 86400, 100, 518400, 10800, false);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        // Second mint should fail -- hold still active, can't auto-claim
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF)]
    #[expected_failure] // E_NOT_REGISTERED
    fun test_tk_08_reject_unregistered(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        fund_supra(trustee_addr, EVEN_SUPRA);

        // Not registered -- should fail
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
    }

    // ================================================================
    // T-TK-09: First mint during BLOCKED state (Gap A)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt,
           trustee1 = @0xBEEF, ben1 = @0xCAFE,
           trustee2 = @0xDEAD, ben2 = @0xFACE)]
    fun test_tk_09_first_mint_bypasses_block(
        framework: &signer, deployer: &signer,
        trustee1: &signer, ben1: &signer,
        trustee2: &signer, ben2: &signer,
    ) acquires TestMintCap {
        // Setup first trader, complete first mint, trigger DVRF
        let _nft1 = setup_registered_trader(framework, deployer, trustee1,
            signer::address_of(ben1), EVEN_SUPRA * 3);
        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee1);  // testnet: instant claim (0 hold)

        // Now trigger DVRF and simulate a 7-roll (block)
        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(7);

        // System is now BLOCKED
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 3, 901);  // BLOCKED

        // Second trader registers -- their first mint should succeed even during block
        let _nft2 = setup_second_trader(trustee2, signer::address_of(ben2), EVEN_SUPRA);
        tokens::request_mint(trustee2, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        let (_, has_pending) = tokens::get_nft_mint_state(signer::address_of(trustee2));
        assert!(has_pending == true, 902);
    }

    // ================================================================
    // T-TK-10 to T-TK-12: DVRF trigger path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_10_trigger_dvrf_roll_3(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint + claim to become veteran
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Second mint triggers DVRF (state was AWAITING_TRIGGER)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // State should be DVRF_PENDING
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 1, 1001);  // DVRF_PENDING

        // Simulate DVRF callback with roll = 3
        tokens::simulate_dvrf_callback_for_test(3);

        // State should now be OPEN with 3-day hold
        let (state, period_end, hold_duration, _, _) = tokens::get_mint_state();
        assert!(state == 2, 1002);  // OPEN
        assert!(hold_duration == 3 * SECONDS_PER_DAY, 1003);
        assert!(period_end == timestamp::now_seconds() + 3 * SECONDS_PER_DAY, 1004);

        // Trigger minter should have a PendingMint
        let (_, has_pending) = tokens::get_nft_mint_state(signer::address_of(trustee));
        assert!(has_pending == true, 1005);

        // L405: trigger minter's PendingMint claimable_at == now + hold_duration
        let pending = tokens::get_pending_mint(signer::address_of(trustee));
        assert!(option::is_some(&pending), 1006);
        // Hold = 3 days, claimable_at should be now + 3*86400
        // We can't easily read claimable_at from the Option in test,
        // but we verify by trying to claim (should fail, hold active)
        // and then advancing time and claiming (should succeed).
        // This is tested end-to-end in TK-19.
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_11_trigger_dvrf_roll_7_refund(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint + claim
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let supra_before = coin::balance<SupraCoin>(signer::address_of(trustee));

        // Trigger DVRF
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        let pending_before = tokens::get_pending_escrow_balance();

        // Simulate roll 7 -- refund
        tokens::simulate_dvrf_callback_for_test(7);

        // State should be BLOCKED
        let (state, _, _, block_end, rotation_idx) = tokens::get_mint_state();
        assert!(state == 3, 1101);  // BLOCKED
        assert!(rotation_idx == 1, 1102);  // incremented
        assert!(block_end > timestamp::now_seconds(), 1103);

        // SUPRA refunded to minter
        let supra_after = coin::balance<SupraCoin>(signer::address_of(trustee));
        assert!(supra_after == supra_before, 1104);  // refunded

        // PendingMintEscrow decreased
        assert!(tokens::get_pending_escrow_balance() == pending_before - EVEN_SUPRA, 1105);

        // No pending mint for trigger minter
        let (_, has_pending) = tokens::get_nft_mint_state(signer::address_of(trustee));
        assert!(has_pending == false, 1106);
    }

    #[test(framework = @0x1, deployer = @deadmkt,
           trustee1 = @0xBEEF, ben1 = @0xCAFE,
           trustee2 = @0xDEAD, ben2 = @0xFACE)]
    #[expected_failure] // E_DVRF_PENDING
    fun test_tk_12_reject_during_dvrf_pending(
        framework: &signer, deployer: &signer,
        trustee1: &signer, ben1: &signer,
        trustee2: &signer, ben2: &signer,
    ) acquires TestMintCap {
        let _nft1 = setup_registered_trader(framework, deployer, trustee1,
            signer::address_of(ben1), EVEN_SUPRA * 3);

        // First mint + claim for trustee1
        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee1);

        // Trustee1 triggers DVRF
        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // Trustee2 (veteran) tries to mint during DVRF_PENDING -- should fail
        let _nft2 = setup_second_trader(trustee2, signer::address_of(ben2), EVEN_SUPRA * 2);
        tokens::request_mint(trustee2, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee2);
        tokens::request_mint(trustee2, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
    }

    // ================================================================
    // T-TK-13: Mint during OPEN period
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt,
           trustee1 = @0xBEEF, ben1 = @0xCAFE,
           trustee2 = @0xDEAD, ben2 = @0xFACE)]
    fun test_tk_13_mint_during_open(
        framework: &signer, deployer: &signer,
        trustee1: &signer, ben1: &signer,
        trustee2: &signer, ben2: &signer,
    ) acquires TestMintCap {
        let _nft1 = setup_registered_trader(framework, deployer, trustee1,
            signer::address_of(ben1), EVEN_SUPRA * 3);

        // Trustee1: first mint + claim + trigger + roll 3
        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee1);
        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(3);

        // Now OPEN. Trustee2 can mint (veteran after first mint)
        let _nft2 = setup_second_trader(trustee2, signer::address_of(ben2), EVEN_SUPRA * 2);
        tokens::request_mint(trustee2, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee2);  // first mint, instant on testnet

        // Trustee2's second mint uses the open period's hold
        tokens::request_mint(trustee2, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        let (_, has_pending) = tokens::get_nft_mint_state(signer::address_of(trustee2));
        assert!(has_pending == true, 1301);
    }

    // ================================================================
    // T-TK-14 to T-TK-15: cancel_pending_mint
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_14_cancel_after_timeout(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint + claim
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let supra_before = coin::balance<SupraCoin>(signer::address_of(trustee));

        // Trigger DVRF (no callback -- simulating DVRF outage)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 1, 1401);  // DVRF_PENDING

        // Advance past timeout (100 blocks)
        advance_blocks(framework, 101);

        // Cancel should succeed
        tokens::cancel_pending_mint(trustee);

        // State reset to AWAITING_TRIGGER
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 0, 1402);  // AWAITING_TRIGGER

        // SUPRA refunded
        let supra_after = coin::balance<SupraCoin>(signer::address_of(trustee));
        assert!(supra_after == supra_before, 1403);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_TIMEOUT_NOT_REACHED
    fun test_tk_15_cancel_too_early(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // Only advance 50 blocks (need 100)
        advance_blocks(framework, 50);

        // Cancel should fail -- too early
        tokens::cancel_pending_mint(trustee);
    }

    // ================================================================
    // T-TK-16 to T-TK-19: claim_mint
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_16_claim_first_mint_testnet(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // Testnet: hold = 0, claim immediately
        tokens::claim_mint(trustee);

        // C1: Tokens in escrow (not wallet) after claim_mint
        let trustee_addr = signer::address_of(trustee);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(0)) == EVEN_AMOUNT, 1601);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(1)) == EVEN_AMOUNT, 1602);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(2)) == EVEN_AMOUNT, 1603);

        // SUPRA moved PendingMintEscrow -> Treasury
        assert!(tokens::get_pending_escrow_balance() == 0, 1604);
        assert!(tokens::get_treasury_balance() == EVEN_SUPRA, 1605);

        // Circulating updated
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(cm == EVEN_AMOUNT, 1606);
        assert!(ck == EVEN_AMOUNT, 1607);
        assert!(ct == EVEN_AMOUNT, 1608);

        // Total minted updated
        let (tm, tk, tt) = tokens::get_total_minted();
        assert!(tm == EVEN_AMOUNT, 1609);
        assert!(tk == EVEN_AMOUNT, 1610);
        assert!(tt == EVEN_AMOUNT, 1611);

        // first_mint_completed = true, no pending
        let (first_completed, has_pending) = tokens::get_nft_mint_state(trustee_addr);
        assert!(first_completed == true, 1612);
        assert!(has_pending == false, 1613);

        // Treasury invariant: 9_900_000_000 == 99_000_000 * 100
        // (990 tokens total * 100 quants per base unit)
        assert!(tokens::get_treasury_balance() ==
            (cm + ck + ct) * 100, 1614);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_NO_PENDING_MINT
    fun test_tk_17_claim_no_pending(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        // No mint requested -- claim should fail
        tokens::claim_mint(trustee);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_18_claim_334_ratio(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), RATIO_SUPRA);

        tokens::request_mint(trustee, RATIO_M, RATIO_K, RATIO_T);
        tokens::claim_mint(trustee);

        // C1: Tokens in escrow after claim_mint
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(0)) == RATIO_M, 1801);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(1)) == RATIO_K, 1802);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(2)) == RATIO_T, 1803);

        // Treasury invariant with asymmetric mint
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(tokens::get_treasury_balance() == (cm + ck + ct) * 100, 1804);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_19_claim_after_second_mint(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint + claim
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger + roll 1
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(1);

        // Wait for 1-day hold
        advance_time(framework, SECONDS_PER_DAY + 1);
        tokens::claim_mint(trustee);

        // C1: Should have double the tokens in escrow
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(0)) == EVEN_AMOUNT * 2, 1901);

        // Treasury holds SUPRA for both mints
        assert!(tokens::get_treasury_balance() == EVEN_SUPRA * 2, 1902);
    }

    // ================================================================
    // T-TK-20 to T-TK-23: burn (burn_from_escrow in DMKT9)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_20_burn_even_triples(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let trustee_addr = signer::address_of(trustee);
        let supra_before = coin::balance<SupraCoin>(trustee_addr);

        // C2: Burn from escrow (replaces burn_mkt)
        tokens::burn_from_escrow(trustee, EVEN_AMOUNT);

        // Escrow empty
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(0)) == 0, 2001);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(1)) == 0, 2002);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(2)) == 0, 2003);

        // SUPRA returned from treasury
        let supra_after = coin::balance<SupraCoin>(trustee_addr);
        assert!(supra_after == supra_before + EVEN_SUPRA, 2004);

        // Treasury empty
        assert!(tokens::get_treasury_balance() == 0, 2005);

        // Circulating zero
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(cm == 0 && ck == 0 && ct == 0, 2006);

        // Total minted unchanged
        let (tm, tk, tt) = tokens::get_total_minted();
        assert!(tm == EVEN_AMOUNT, 2007);
        assert!(tk == EVEN_AMOUNT, 2008);
        assert!(tt == EVEN_AMOUNT, 2009);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_21_burn_partial(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // C2: Burn 100 triples from escrow (out of 330)
        let burn_amount: u64 = 10000000; // 100 tokens
        tokens::burn_from_escrow(trustee, burn_amount);

        let remaining = EVEN_AMOUNT - burn_amount;
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(0)) == remaining, 2101);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(1)) == remaining, 2102);
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(2)) == remaining, 2103);

        // Treasury invariant holds
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(tokens::get_treasury_balance() == (cm + ck + ct) * 100, 2104);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_INSUFFICIENT_TRIPLE_BALANCE (escrow min check)
    fun test_tk_22_burn_insufficient(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), RATIO_SUPRA);

        // Mint 300, 300, 400
        tokens::request_mint(trustee, RATIO_M, RATIO_K, RATIO_T);
        tokens::claim_mint(trustee);

        // Try to burn 400 triples -- only have 300 EMM and 300 KAY in escrow
        tokens::burn_from_escrow(trustee, RATIO_T);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_ZERO_AMOUNT
    fun test_tk_23_burn_zero(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        tokens::burn_from_escrow(trustee, 0);
    }

    // ================================================================
    // T-TK-24: Burn then claim sequence (Gap F)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_24_burn_then_claim(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint + claim
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger + roll 1 for second mint
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(1);

        // C2: Burn first batch from escrow BEFORE claiming second batch
        tokens::burn_from_escrow(trustee, EVEN_AMOUNT);

        // Treasury should be 0 (first batch burned, second not claimed)
        assert!(tokens::get_treasury_balance() == 0, 2401);
        // PendingMintEscrow should still hold second batch
        assert!(tokens::get_pending_escrow_balance() == EVEN_SUPRA, 2402);

        // Wait and claim second batch
        advance_time(framework, SECONDS_PER_DAY + 1);
        tokens::claim_mint(trustee);

        // Treasury refilled with second batch
        assert!(tokens::get_treasury_balance() == EVEN_SUPRA, 2403);

        // Invariant holds
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(tokens::get_treasury_balance() == (cm + ck + ct) * 100, 2404);
    }

    // ================================================================
    // T-TK-25 to T-TK-29: lock_tokens / unlock_tokens
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_25_lock_and_unlock(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let emm_meta = tokens::get_metadata_address(0);

        // Lock 100 EMM from escrow for 1 hour
        let lock_amount: u64 = 10000000; // 100 tokens
        let escrow_before = escrow::get_balance(nft_id, emm_meta);
        tokens::lock_from_escrow(trustee, 0, lock_amount, 3600);

        // Verify lock exists
        let trustee_addr = signer::address_of(trustee);
        let locks = tokens::get_vault_locks(trustee_addr);
        assert!(vector::length(&locks) == 1, 2501);

        // Verify escrow balance decreased
        assert!(escrow::get_balance(nft_id, emm_meta) == escrow_before - lock_amount, 2502);

        // Wait 1 hour
        advance_time(framework, 3601);

        // Unlock back to escrow
        tokens::unlock_to_escrow(trustee, 0);

        // Tokens returned to escrow
        assert!(escrow::get_balance(nft_id, emm_meta) == escrow_before, 2503);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_LOCK_PERIOD_ACTIVE
    fun test_tk_26_unlock_too_early(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        tokens::lock_from_escrow(trustee, 0, 10000000, 3600);

        // Try to unlock immediately -- should fail
        tokens::unlock_to_escrow(trustee, 0);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_LOCK_TOO_SHORT
    fun test_tk_27_lock_duration_too_short(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Lock for 1 second (minimum is 3600)
        tokens::lock_from_escrow(trustee, 0, 10000000, 1);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_LOCK_TOO_LONG
    fun test_tk_28_lock_duration_too_long(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Lock for 31 days (max is 30 days = 2592000)
        tokens::lock_from_escrow(trustee, 0, 10000000, 2678400);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_INVALID_SYMBOL
    fun test_tk_29_lock_invalid_symbol(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Symbol 3 doesn't exist
        tokens::lock_from_escrow(trustee, 3, 10000000, 3600);
    }

    // ================================================================
    // T-TK-30: Block rotation (7-roll timezone cycling)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_30_block_rotation(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 10);

        // First mint + claim
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger first 7 -- rotation_index 0
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(7);

        let (_, _, _, block_end_1, idx_1) = tokens::get_mint_state();
        assert!(idx_1 == 1, 3001);
        // block_end_1 = now + 6 days + ((0 % 8) + 1) * 3h = now + 6d3h
        let expected_1 = timestamp::now_seconds() + 518400 + 10800;
        assert!(block_end_1 == expected_1, 3002);

        // Wait for block to expire
        advance_time(framework, 518400 + 10801);

        // Trigger second 7 -- rotation_index 1
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(7);

        let (_, _, _, block_end_2, idx_2) = tokens::get_mint_state();
        assert!(idx_2 == 2, 3003);
        // block_end_2 = now + 6 days + ((1 % 8) + 1) * 3h = now + 6d6h
        let expected_2 = timestamp::now_seconds() + 518400 + 21600;
        assert!(block_end_2 == expected_2, 3004);
    }

    // ================================================================
    // T-TK-31: Burn symmetry invariant
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_31_burn_symmetry(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), RATIO_SUPRA);

        // Mint asymmetric: 300, 300, 400
        tokens::request_mint(trustee, RATIO_M, RATIO_K, RATIO_T);
        tokens::claim_mint(trustee);

        // C2: Burn 100 triples from escrow
        tokens::burn_from_escrow(trustee, 10000000);

        // Burn symmetry: total_minted - circulating is equal for all three
        let (tm, tk, tt) = tokens::get_total_minted();
        let (cm, ck, ct) = tokens::get_circulating_supply();
        let burned_m = tm - cm;
        let burned_k = tk - ck;
        let burned_t = tt - ct;
        assert!(burned_m == burned_k, 3101);
        assert!(burned_k == burned_t, 3102);

        // But circulating is asymmetric (minting created the imbalance)
        assert!(cm == 20000000, 3103);  // 300 - 100 = 200
        assert!(ck == 20000000, 3104);  // 300 - 100 = 200
        assert!(ct == 30000000, 3105);  // 400 - 100 = 300
    }

    // ================================================================
    // T-TK-32: Minting blocked rejects veteran minters
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_MINTING_BLOCKED
    fun test_tk_32_blocked_rejects_veteran(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint + claim
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger 7 -- blocked
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(7);

        // Try to mint during block -- should fail
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
    }

    // ================================================================
    // T-TK-33: View functions
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_33_view_functions(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        // Before any mint
        let trustee_addr = signer::address_of(trustee);
        let (first, has_p) = tokens::get_nft_mint_state(trustee_addr);
        assert!(first == false && has_p == false, 3301);

        // Metadata addresses exist
        let emm_addr = tokens::get_metadata_address(0);
        let kay_addr = tokens::get_metadata_address(1);
        let tee_addr = tokens::get_metadata_address(2);
        assert!(emm_addr != @0x0, 3302);
        assert!(kay_addr != @0x0, 3303);
        assert!(tee_addr != @0x0, 3304);
        // All different
        assert!(emm_addr != kay_addr, 3305);
        assert!(kay_addr != tee_addr, 3306);

        // No vault locks initially
        let locks = tokens::get_vault_locks(trustee_addr);
        assert!(vector::length(&locks) == 0, 3307);
    }

    // ================================================================
    // T-TK-34: update_lock_config (admin)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_tk_34_update_lock_config(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);

        // Admin updates lock bounds
        tokens::update_lock_config(deployer, 60, 604800); // 1 min to 7 days

        // Verify via lock attempt (would need a full trader setup)
        // For now just verify no abort
    }

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xDEAD)]
    #[expected_failure] // E_NOT_ADMIN
    fun test_tk_35_update_lock_config_not_admin(
        framework: &signer, deployer: &signer, rando: &signer,
    ) {
        setup_full(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        tokens::update_lock_config(rando, 60, 604800);
    }

    // ================================================================
    // T-TK-36: Validate exact boundary cases
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_36_validate_boundary_2999_3000_4001_fails(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        // This is a critical boundary: 2999,3000,4001 must FAIL
        // but we can't test with expected_failure AND success in one test.
        // So we test 3000,3000,4000 passes (boundary pass) and
        // 2999,3000,4001 fails (boundary fail) in separate tests.

        // 3000,3000,4000 MUST pass
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), 100000000000); // 1000 SUPRA for 10000 tokens
        tokens::request_mint(trustee, 300000000, 300000000, 400000000);
        // If we get here, it passed
        assert!(tokens::get_pending_escrow_balance() > 0, 3601);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_BASE_RATIO_LIMIT_EXCEEDED or E_DELTA_RATIO_LIMIT_EXCEEDED
    fun test_tk_37_validate_boundary_2999_3000_4001_rejected(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), 10000000000);
        // 2999,3000,4001 = 9999+1 digits... wait need base units
        // 2999 tokens = 299_900_000, 3000 = 300_000_000, 4001 = 400_100_000
        // total = 10000 tokens = 1_000_000_000 base units
        tokens::request_mint(trustee, 299900000, 300000000, 400100000);
    }

    // ================================================================
    // T-TK-38: Deregistration blocked with pending mint (Gap H)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_HAS_PENDING_MINT
    fun test_tk_38_deregister_blocked_pending_mint(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // Try to deregister while mint is pending -- should fail
        tokens::safe_deregister(trustee, nft_id);
    }

    // ================================================================
    // T-TK-39: E_IS_DVRF_TRIGGER -- trigger minter tries to mint again
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_IS_DVRF_TRIGGER
    fun test_tk_39_trigger_minter_blocked(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        // Trigger DVRF
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        // Try to mint again as trigger minter
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
    }

    // ================================================================
    // T-TK-40: E_NOT_DVRF_PENDING -- cancel when not pending
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_NOT_DVRF_PENDING
    fun test_tk_40_cancel_not_pending(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::cancel_pending_mint(trustee);
    }

    // ================================================================
    // T-TK-41: E_NOT_TRIGGER_MINTER -- wrong person cancels
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt,
           trustee1 = @0xBEEF, ben1 = @0xCAFE,
           trustee2 = @0xDEAD, ben2 = @0xFACE)]
    #[expected_failure] // E_NOT_TRIGGER_MINTER
    fun test_tk_41_cancel_wrong_person(
        framework: &signer, deployer: &signer,
        trustee1: &signer, ben1: &signer,
        trustee2: &signer, ben2: &signer,
    ) acquires TestMintCap {
        let _nft1 = setup_registered_trader(framework, deployer, trustee1,
            signer::address_of(ben1), EVEN_SUPRA * 3);
        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee1);
        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        let _nft2 = setup_second_trader(trustee2, signer::address_of(ben2), EVEN_SUPRA);
        advance_blocks(framework, 101);
        tokens::cancel_pending_mint(trustee2);
    }

    // ================================================================
    // T-TK-42: E_NO_MINT_STATE -- claim with no NftMintState
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_NO_MINT_STATE
    fun test_tk_42_claim_no_mint_state(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::claim_mint(trustee);
    }

    // ================================================================
    // T-TK-43: E_HOLD_PERIOD_ACTIVE -- claim before hold expires
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_HOLD_PERIOD_ACTIVE
    fun test_tk_43_claim_hold_active(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger + roll 6 (6-day hold)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(6);

        advance_time(framework, SECONDS_PER_DAY); // only 1 day, need 6
        tokens::claim_mint(trustee);
    }

    // ================================================================
    // T-TK-44: E_NO_VAULT -- unlock without vault
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_NO_VAULT
    fun test_tk_44_unlock_no_vault(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::unlock_to_escrow(trustee, 0);
    }

    // ================================================================
    // T-TK-45: E_INVALID_LOCK_INDEX -- bad index
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_INVALID_LOCK_INDEX
    fun test_tk_45_unlock_bad_index(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        tokens::lock_from_escrow(trustee, 0, 10000000, 3600);

        advance_time(framework, 3601);
        tokens::unlock_to_escrow(trustee, 5); // index 5 doesn't exist
    }

    // ================================================================
    // T-TK-46: E_LOCK_ALREADY_CLAIMED -- double unlock
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_LOCK_ALREADY_CLAIMED
    fun test_tk_46_double_unlock(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        tokens::lock_from_escrow(trustee, 0, 10000000, 3600);
        advance_time(framework, 3601);

        tokens::unlock_to_escrow(trustee, 0);
        tokens::unlock_to_escrow(trustee, 0); // already claimed
    }

    // ================================================================
    // T-TK-47: E_INVALID_LOCK_DURATION -- min < 1
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure] // E_INVALID_LOCK_DURATION
    fun test_tk_47_lock_config_min_zero(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);
        tokens::update_lock_config(deployer, 0, 604800);
    }

    // ================================================================
    // T-TK-48: E_INVALID_LOCK_DURATION -- max < min
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure] // E_INVALID_LOCK_DURATION
    fun test_tk_48_lock_config_max_lt_min(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);
        tokens::update_lock_config(deployer, 7200, 3600);
    }

    // ================================================================
    // T-TK-49: E_ZERO_AMOUNT -- lock zero tokens
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_ZERO_AMOUNT
    fun test_tk_49_lock_zero_amount(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        tokens::lock_from_escrow(trustee, 0, 0, 3600);
    }

    // ================================================================
    // T-TK-50: E_NOT_REGISTERED -- lock when unregistered
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF)]
    #[expected_failure] // E_NOT_REGISTERED
    fun test_tk_50_lock_unregistered(
        framework: &signer, deployer: &signer, trustee: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        fund_supra(signer::address_of(trustee), EVEN_SUPRA);
        tokens::lock_from_escrow(trustee, 0, 10000000, 3600);
    }

    // ================================================================
    // T-TK-51: Trigger fields populated during DVRF_PENDING
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_51_trigger_fields_populated(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        tokens::request_mint(trustee, RATIO_M, RATIO_K, RATIO_T);

        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 1, 5101); // DVRF_PENDING

        // No PendingMint yet (callback creates it)
        let (_, has_pending) = tokens::get_nft_mint_state(signer::address_of(trustee));
        assert!(has_pending == false, 5102);

        // SUPRA held in PendingMintEscrow
        assert!(tokens::get_pending_escrow_balance() == RATIO_SUPRA, 5103);
    }

    // ================================================================
    // T-TK-52: Trigger fields cleared after callback
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_52_trigger_cleared_after_callback(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        tokens::simulate_dvrf_callback_for_test(3);

        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 2, 5201); // OPEN

        // Treasury unchanged by callback (only first claim's SUPRA)
        assert!(tokens::get_treasury_balance() == EVEN_SUPRA, 5202);

        // Circulating unchanged by callback
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(cm == EVEN_AMOUNT, 5203);
        assert!(ck == EVEN_AMOUNT, 5204);
        assert!(ct == EVEN_AMOUNT, 5205);
    }

    // ================================================================
    // T-TK-53: Cancel clears trigger fields + treasury unchanged
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_53_cancel_clears_fields(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        advance_blocks(framework, 101);
        tokens::cancel_pending_mint(trustee);

        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 0, 5301); // AWAITING_TRIGGER

        // PendingMintEscrow empty (refunded)
        assert!(tokens::get_pending_escrow_balance() == 0, 5302);

        // Treasury unchanged by cancel
        assert!(tokens::get_treasury_balance() == EVEN_SUPRA, 5303);
    }

    // ================================================================
    // T-TK-54: LockConfig defaults in init
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_tk_54_lock_config_defaults(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);
        // Update to same defaults should succeed (proves they exist)
        tokens::update_lock_config(deployer, 3600, 2592000);
    }

    // ================================================================
    // T-TK-55: Expired OPEN period becomes trigger
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_55_expired_period_triggers(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 5);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger + roll 1 (1-day period)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(1);

        // Claim and advance past period
        advance_time(framework, SECONDS_PER_DAY + 1);
        tokens::claim_mint(trustee);
        advance_time(framework, SECONDS_PER_DAY);

        // Next mint should trigger new DVRF
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 1, 5501); // DVRF_PENDING
    }

    // ================================================================
    // T-TK-56: Expired BLOCKED becomes trigger
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_56_expired_block_triggers(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 5);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger + roll 7 (block)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(7);

        // Advance past block (6 days + 3 hours for rotation 0)
        advance_time(framework, 518400 + 10800 + 1);

        // Next mint triggers new DVRF
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 1, 5601); // DVRF_PENDING
    }

    // ================================================================
    // T-TK-57: Unlock returns tokens to wallet
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_57_lock_unlock_escrow_roundtrip(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let emm_meta = tokens::get_metadata_address(0);
        let escrow_before = escrow::get_balance(nft_id, emm_meta);

        let lock_amount: u64 = 10000000;
        tokens::lock_from_escrow(trustee, 0, lock_amount, 3600);

        // Escrow decreased
        assert!(escrow::get_balance(nft_id, emm_meta) == escrow_before - lock_amount, 5701);

        advance_time(framework, 3601);
        tokens::unlock_to_escrow(trustee, 0);

        // Escrow restored
        assert!(escrow::get_balance(nft_id, emm_meta) == escrow_before, 5702);
    }

    // ================================================================
    // T-TK-58: get_pending_mint view function
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_58_get_pending_mint(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        let trustee_addr = signer::address_of(trustee);

        let pending = tokens::get_pending_mint(trustee_addr);
        assert!(option::is_none(&pending), 5801);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        let pending = tokens::get_pending_mint(trustee_addr);
        assert!(option::is_some(&pending), 5802);

        tokens::claim_mint(trustee);
        let pending = tokens::get_pending_mint(trustee_addr);
        assert!(option::is_none(&pending), 5803);
    }

    // ================================================================
    // T-TK-59: Treasury invariant after lock/unlock cycle
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_59_invariant_after_lock_unlock(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Lock directly from escrow
        tokens::lock_from_escrow(trustee, 0, 10000000, 3600);

        // Treasury invariant holds during lock
        let (cm, ck, ct) = tokens::get_circulating_supply();
        assert!(tokens::get_treasury_balance() == (cm + ck + ct) * 100, 5901);

        advance_time(framework, 3601);
        tokens::unlock_to_escrow(trustee, 0);

        // Invariant still holds after unlock
        let (cm2, ck2, ct2) = tokens::get_circulating_supply();
        assert!(tokens::get_treasury_balance() == (cm2 + ck2 + ct2) * 100, 5902);
        assert!(cm == cm2 && ck == ck2 && ct == ct2, 5903);
    }

    // ================================================================
    // T-TK-59b: lock/unlock never puts tokens in wallet
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_59b_lock_unlock_no_wallet(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let trustee_addr = signer::address_of(trustee);

        // Wallet should be empty (C1: claim_mint deposits to escrow)
        assert!(tokens::get_token_balance(trustee_addr, 0) == 0, 5910);

        // Lock from escrow
        tokens::lock_from_escrow(trustee, 0, 10000000, 3600);

        // Wallet still empty after lock
        assert!(tokens::get_token_balance(trustee_addr, 0) == 0, 5911);

        advance_time(framework, 3601);
        tokens::unlock_to_escrow(trustee, 0);

        // Wallet still empty after unlock (tokens went back to escrow)
        assert!(tokens::get_token_balance(trustee_addr, 0) == 0, 5912);
    }

    // ================================================================
    // T-TK-60: Burn does not affect PendingMintEscrow
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_60_burn_pending_escrow_unchanged(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let pending_before = tokens::get_pending_escrow_balance();
        tokens::burn_from_escrow(trustee, 10000000);
        assert!(tokens::get_pending_escrow_balance() == pending_before, 6001);
    }

    // ================================================================
    // T-TK-61: update_lock_config valid boundary (max == min)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_tk_61_lock_config_max_equals_min(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);
        tokens::update_lock_config(deployer, 3600, 3600); // max == min is valid
    }

    // ================================================================
    // T-TK-62: Trigger minter's PendingMint uses rolled hold duration
    //          (L405 in spec: claimable_at == now + current_hold_duration)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_HOLD_PERIOD_ACTIVE
    fun test_tk_62_trigger_mint_hold_duration_enforced(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint + claim (testnet instant)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger DVRF, roll 5 (5-day hold)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(5);

        // Advance 4 days (not enough -- need 5)
        advance_time(framework, 4 * SECONDS_PER_DAY);

        // Claim should fail -- trigger minter's hold is 5 days, only 4 elapsed
        tokens::claim_mint(trustee);
    }

    // ================================================================
    // T-TK-63: Trigger minter can claim after exact hold duration
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_63_trigger_mint_claim_after_hold(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Trigger DVRF, roll 5 (5-day hold)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::simulate_dvrf_callback_for_test(5);

        // Advance exactly 5 days + 1 second
        advance_time(framework, 5 * SECONDS_PER_DAY + 1);

        // Claim should succeed now
        tokens::claim_mint(trustee);

        // C1: Both mints in escrow
        assert!(escrow::get_balance(nft_id, tokens::get_metadata_address(0)) == EVEN_AMOUNT * 2, 6301);

        // Treasury holds SUPRA for both mints
        assert!(tokens::get_treasury_balance() == EVEN_SUPRA * 2, 6302);
    }

    // ================================================================
    // Summary: 65 tests covering:
    //
    // init_module:          T-TK-01, T-TK-02, T-TK-54
    // validate_amounts:     T-TK-03, T-TK-04, T-TK-05, T-TK-05b, T-TK-05c,
    //                       T-TK-36, T-TK-37
    // request_mint:         T-TK-06, T-TK-07, T-TK-08, T-TK-09,
    //                       T-TK-10, T-TK-12, T-TK-13, T-TK-32,
    //                       T-TK-39, T-TK-51, T-TK-55, T-TK-56
    // dvrf_callback:        T-TK-10, T-TK-11, T-TK-30, T-TK-52
    // cancel_pending_mint:  T-TK-14, T-TK-15, T-TK-40, T-TK-41, T-TK-53
    // claim_mint:           T-TK-16, T-TK-17, T-TK-18, T-TK-19,
    //                       T-TK-42, T-TK-43, T-TK-58, T-TK-62, T-TK-63
    // burn_mkt:             T-TK-20, T-TK-21, T-TK-22, T-TK-23,
    //                       T-TK-24, T-TK-60
    // lock/unlock:          T-TK-25, T-TK-26, T-TK-27, T-TK-28, T-TK-29,
    //                       T-TK-44, T-TK-45, T-TK-46, T-TK-49, T-TK-50,
    //                       T-TK-57, T-TK-59
    // block rotation:       T-TK-30
    // invariants:           T-TK-31 (burn symmetry), T-TK-24 (Gap F),
    //                       T-TK-59 (lock/unlock invariant)
    // view functions:       T-TK-33, T-TK-58
    // admin:                T-TK-34, T-TK-35, T-TK-47, T-TK-48,
    //                       T-TK-54, T-TK-61
    // deregistration guard: T-TK-38
    // state transitions:    T-TK-55 (expired OPEN), T-TK-56 (expired BLOCKED)
    //
    // Abort paths tested (25 of 28 error codes):
    //   E_TOTAL_NOT_DIVISIBLE_BY_10    TK-05b
    //   E_BASE_RATIO_LIMIT_EXCEEDED   TK-05, TK-37
    //   E_DELTA_RATIO_LIMIT_EXCEEDED  TK-05
    //   E_ZERO_AMOUNT                 TK-05c, TK-23, TK-49
    //   E_NOT_REGISTERED              TK-08, TK-50
    //   E_HAS_PENDING_MINT            TK-07
    //   E_IS_DVRF_TRIGGER             TK-39
    //   E_DVRF_PENDING                TK-12
    //   E_MINTING_BLOCKED             TK-32
    //   E_NO_MINT_STATE               TK-42
    //   E_NO_PENDING_MINT             TK-17
    //   E_HOLD_PERIOD_ACTIVE          TK-43, TK-62
    //   E_NOT_DVRF_PENDING            TK-40
    //   E_NOT_TRIGGER_MINTER          TK-41
    //   E_TIMEOUT_NOT_REACHED         TK-15
    //   E_INVALID_SYMBOL              TK-29
    //   E_LOCK_TOO_SHORT              TK-27
    //   E_LOCK_TOO_LONG               TK-28
    //   E_NO_VAULT                    TK-44
    //   E_INVALID_LOCK_INDEX          TK-45
    //   E_LOCK_ALREADY_CLAIMED        TK-46
    //   E_LOCK_PERIOD_ACTIVE          TK-26
    //   E_INVALID_LOCK_DURATION       TK-47, TK-48
    //   E_NOT_ADMIN                   TK-35
    //   E_HAS_PENDING_MINT (deregister) TK-38
    //
    // Not tested (defensive / require internal bugs):
    //   E_INSUFFICIENT_PENDING_ESCROW
    //   E_INSUFFICIENT_TREASURY
    //   E_HAS_ACTIVE_LOCKS (deregister -- tested indirectly via Gap H)
    //
    // Not testable in Move unit tests:
    //   - DVRF actual callback (mocked via simulate_dvrf_callback_for_test)
    //   - Gap C race condition (sequential execution in tests)
    //   - WebSocket actions
    //   - Wizard flow
    // ================================================================

    // ================================================================
    // T-TK-67: cancel_expired_dvrf -- happy path (permissionless)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt,
           trustee = @0xBEEF, ben = @0xCAFE, rando = @0xDEAD)]
    fun test_tk_67_cancel_expired_dvrf_permissionless(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, rando: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);
        account::create_account_for_test(signer::address_of(rando));

        // First mint + claim to become veteran
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let supra_before = coin::balance<SupraCoin>(signer::address_of(trustee));

        // Trigger DVRF (no callback -- simulating outage)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 1, 6701);  // DVRF_PENDING

        // Advance past timeout
        advance_blocks(framework, 101);

        // Rando (not trustee, not admin) cancels -- permissionless
        tokens::cancel_expired_dvrf(rando);

        // State reset
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 0, 6702);  // AWAITING_TRIGGER

        // SUPRA refunded to TRUSTEE (not rando)
        let supra_after = coin::balance<SupraCoin>(signer::address_of(trustee));
        assert!(supra_after == supra_before, 6703);
    }

    // ================================================================
    // T-TK-68: cancel_expired_dvrf -- too early
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt,
           trustee = @0xBEEF, ben = @0xCAFE, rando = @0xDEAD)]
    #[expected_failure] // E_TIMEOUT_NOT_REACHED
    fun test_tk_68_cancel_expired_dvrf_too_early(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, rando: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);
        account::create_account_for_test(signer::address_of(rando));

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // Only 50 blocks (need 100)
        advance_blocks(framework, 50);

        // Should fail -- timeout not reached
        tokens::cancel_expired_dvrf(rando);
    }

    // ================================================================
    // T-TK-69: cancel_expired_dvrf -- not DVRF_PENDING
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt,
           trustee = @0xBEEF, ben = @0xCAFE, rando = @0xDEAD)]
    #[expected_failure] // E_NOT_DVRF_PENDING
    fun test_tk_69_cancel_expired_dvrf_not_pending(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, rando: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);
        account::create_account_for_test(signer::address_of(rando));

        // State is AWAITING_TRIGGER (no DVRF in progress)
        tokens::cancel_expired_dvrf(rando);
    }

    // ================================================================
    // T-TK-70: get_all_metadata_addresses -- returns correct addresses
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_70_get_all_metadata_addresses(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        let (emm, kay, tee) = tokens::get_all_metadata_addresses();
        assert!(emm == tokens::get_metadata_address(0), 7001);
        assert!(kay == tokens::get_metadata_address(1), 7002);
        assert!(tee == tokens::get_metadata_address(2), 7003);
        // All three should be different
        assert!(emm != kay, 7004);
        assert!(kay != tee, 7005);
        assert!(tee != emm, 7006);
    }

    // ================================================================
    // T-TK-64: request_mint auto-claims expired pending mint
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_64_request_mint_auto_claims_expired(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint (hold=0 in test config, claimable immediately)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // Second request_mint should auto-claim the first, then trigger dVRF
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);

        // The first mint should have been auto-claimed -- tokens in escrow
        let emm_meta = tokens::get_metadata_address(0);
        assert!(escrow::get_balance(nft_id, emm_meta) == EVEN_AMOUNT, 6401);

        // Treasury holds SUPRA from the auto-claimed first mint
        assert!(tokens::get_treasury_balance() == EVEN_SUPRA, 6403);

        // New dVRF should be pending (state == 1 = DVRF_PENDING)
        let (state, _, _, _, _) = tokens::get_mint_state();
        assert!(state == 1, 6402);
    }

    // ================================================================
    // T-TK-65: request_mint still rejects active hold (non-first mint)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_HAS_PENDING_MINT (hold still active)
    fun test_tk_65_request_mint_rejects_active_hold(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA * 3);

        // First mint + claim (hold=0 in test)
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Second mint: triggers dVRF
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        // Resolve with roll=1 (1-day hold)
        tokens::simulate_dvrf_callback_for_test(1);

        // Now has pending with 1-day hold -- NOT expired
        // Third mint should fail with E_HAS_PENDING_MINT
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
    }

    // ================================================================
    // T-TK-69: burn_for_profit sends SUPRA to the recipient
    // (DMKT14: trustee signs, profit SUPRA goes to per-call recipient)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_69_burn_for_profit(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        let ben_addr = signer::address_of(ben);
        let ben_supra_before = coin::balance<SupraCoin>(ben_addr);

        // Burn 100 triples from escrow, profit SUPRA to the recipient (ben_addr)
        let burn_amount: u64 = 10000000; // 100 tokens each
        tokens::burn_for_profit(trustee, burn_amount, ben_addr);

        // Recipient received SUPRA
        let supra_return = burn_amount * 3 * 100; // SUPRA_PER_TOKEN_UNIT = 100
        let ben_supra_after = coin::balance<SupraCoin>(ben_addr);
        assert!(ben_supra_after == ben_supra_before + supra_return, 6901);

        // Escrow decreased
        let emm_meta = tokens::get_metadata_address(0);
        assert!(escrow::get_balance(nft_id, emm_meta) == EVEN_AMOUNT - burn_amount, 6902);

        // Trustee wallet has no tokens (never touched wallet)
        let trustee_addr = signer::address_of(trustee);
        assert!(tokens::get_token_balance(trustee_addr, 0) == 0, 6903);
    }

    // ================================================================
    // T-TK-66: validate_amounts rejects mint below min_trade_quantity
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_AMOUNT_BELOW_TRADE_MIN
    fun test_tk_66_mint_below_trade_minimum(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        // Set min_trade_quantity to 10 tokens (1000000 raw)
        pool_config::update_min_trade_quantity(deployer, 1000000);

        // Try to mint 3/3/4 tokens (300000/300000/400000) -- below minimum
        tokens::request_mint(trustee, 300000, 300000, 400000);
    }

    // ================================================================
    // T-TK-67: validate_amounts passes when min_trade_quantity is 0
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_67_mint_with_zero_minimum(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        // min_trade_quantity defaults to 0 -- no constraint
        assert!(pool_config::get_min_trade_quantity() == 0, 6701);
        tokens::request_mint(trustee, 300000, 300000, 400000);
    }

    // ================================================================
    // T-TK-68: validate_amounts passes when amounts >= min_trade_quantity
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_68_mint_above_trade_minimum(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        // Set min to 10 tokens (1000000 raw)
        pool_config::update_min_trade_quantity(deployer, 1000000);

        // Mint 33/33/33 tokens (3300000 each) -- well above minimum
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
    }

    // ================================================================
    // T-TK-70: donate_dust happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt,
           trustee1 = @0xBEEF, ben1 = @0xCAFE,
           trustee2 = @0xFACE, ben2 = @0xDEAD)]
    fun test_tk_70_donate_dust(
        framework: &signer, deployer: &signer,
        trustee1: &signer, ben1: &signer,
        trustee2: &signer, ben2: &signer,
    ) acquires TestMintCap {
        let nft_id1 = setup_registered_trader(framework, deployer, trustee1,
            signer::address_of(ben1), EVEN_SUPRA);
        let nft_id2 = setup_second_trader(trustee2,
            signer::address_of(ben2), EVEN_SUPRA);

        tokens::request_mint(trustee1, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee1);

        tokens::request_mint(trustee2, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee2);

        // Set min_trade to 1000 tokens (100000000 raw)
        pool_config::update_min_trade_quantity(deployer, 100000000);

        // Donate 50 tokens of EMM (5000000 raw) -- below trade minimum
        let emm_meta = tokens::get_metadata_address(0);
        let before_1 = escrow::get_balance(nft_id1, emm_meta);
        let before_2 = escrow::get_balance(nft_id2, emm_meta);

        tokens::donate_dust(trustee1, nft_id2, 0, 5000000);

        assert!(escrow::get_balance(nft_id1, emm_meta) == before_1 - 5000000, 7001);
        assert!(escrow::get_balance(nft_id2, emm_meta) == before_2 + 5000000, 7002);
    }

    // ================================================================
    // T-TK-71: donate_dust fails if amount >= min_trade_quantity
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_DUST_TOO_LARGE
    fun test_tk_71_donate_dust_too_large(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let _nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Set min_trade to 100 tokens
        pool_config::update_min_trade_quantity(deployer, 10000000);

        // Try to donate 100 tokens (= min, not below) -- should fail
        tokens::donate_dust(trustee, 999, 0, 10000000);
    }

    // ================================================================
    // T-TK-72: donate_dust fails on self-donate
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure] // E_SELF_DONATE
    fun test_tk_72_donate_dust_self(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);

        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        pool_config::update_min_trade_quantity(deployer, 10000000);

        // Can't donate to yourself
        tokens::donate_dust(trustee, nft_id, 0, 5000000);
    }

    // ================================================================
    // T-TK-73: update_mint_config persists new values and emits event
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_tk_73_update_mint_config_persists_and_emits(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);

        // Apply a distinctive non-default config
        tokens::update_mint_config(
            deployer,
            12345,    // first_mint_hold_secs
            777,      // dvrf_timeout_blocks
            999999,   // block_base_duration_secs
            42,       // rotation_hour_step
            true,     // dvrf_enabled
        );

        // get_mint_config view should reflect the update
        let (h, t, b, r, e) = tokens::get_mint_config();
        assert!(h == 12345, 7301);
        assert!(t == 777, 7302);
        assert!(b == 999999, 7303);
        assert!(r == 42, 7304);
        assert!(e == true, 7305);

        // Event emission is implicit -- function returns Ok means emit ran.
        // (Codebase has no event::emitted_events test pattern; aligned with style.)
    }

    // ================================================================
    // C-NO-PT-WD (2026-05-19): SUPRA-only exit gate coverage.
    //
    // These tests preserve the gate-check coverage that escrow_tests had
    // for the now-removed escrow::execute_rushed_withdrawal and
    // escrow::claim_all. Each gate fires inside the public(friend)
    // authorize_* function in escrow.move, so abort `location` is
    // `deadmkt::escrow` (unchanged from the deleted tests).
    //
    // DMKT14: the beneficiary role was removed. The TRUSTEE now signs every
    // exit path and supplies a `recipient` address that receives the SUPRA
    // payout. Identity gates that used to assert E_NOT_BENEFICIARY now assert
    // E_NOT_TRUSTEE.
    //
    // Naming convention:
    //   test_tk_rushed_supra_*    -> tokens::rushed_withdrawal_as_supra
    //   test_tk_claim_all_supra_* -> tokens::claim_all_as_supra
    // ================================================================

    // -- rushed_withdrawal_as_supra: happy path
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_rushed_supra_happy(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        escrow::request_rushed_withdrawal(trustee, nft_id);
        advance_blocks(framework, 601); // past rushed_grace_batches=30 * 20 blocks
        let ben_addr = signer::address_of(ben);
        let ben_supra_before = coin::balance<SupraCoin>(ben_addr);

        tokens::rushed_withdrawal_as_supra(trustee, nft_id, ben_addr);

        // Recipient received SUPRA from the burn.
        let ben_supra_after = coin::balance<SupraCoin>(ben_addr);
        assert!(ben_supra_after > ben_supra_before, 8000);

        // Pending cleared.
        assert!(escrow::has_pending_rushed(nft_id) == false, 8001);
    }

    // -- rushed_withdrawal_as_supra: E_GRACE_NOT_MET
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure(abort_code = 327699, location = deadmkt::escrow)]
    fun test_tk_rushed_supra_grace_not_met(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        escrow::request_rushed_withdrawal(trustee, nft_id);
        // Don't advance blocks -- gate should fire.
        tokens::rushed_withdrawal_as_supra(trustee, nft_id, signer::address_of(ben));
    }

    // -- rushed_withdrawal_as_supra: E_NO_PENDING_WITHDRAWAL
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure(abort_code = 393230, location = deadmkt::escrow)]
    fun test_tk_rushed_supra_no_pending(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        // No request_rushed_withdrawal -- gate should fire.
        tokens::rushed_withdrawal_as_supra(trustee, nft_id, signer::address_of(ben));
    }

    // -- rushed_withdrawal_as_supra: E_NOT_TRUSTEE
    // DMKT14: caller must be the trustee. A non-trustee (rando) now trips
    // the trustee-identity gate (E_NOT_TRUSTEE = 1 -> permission_denied = 327681)
    // inside escrow::authorize_rushed_withdrawal.
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::escrow)]
    fun test_tk_rushed_supra_not_trustee(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, rando: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        escrow::request_rushed_withdrawal(trustee, nft_id);
        advance_blocks(framework, 601);
        account::create_account_for_test(signer::address_of(rando));
        tokens::rushed_withdrawal_as_supra(rando, nft_id, signer::address_of(ben));
    }

    // -- rushed_withdrawal_as_supra: E_BLOCKED_GRACE_PERIOD (R52)
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure(abort_code = 327700, location = deadmkt::escrow)]
    fun test_tk_rushed_supra_blocked_grace(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        escrow::request_rushed_withdrawal(trustee, nft_id);
        advance_blocks(framework, 601);
        pool_config::block_nft_for_test(nft_id, @0xDEAD, 9999);
        tokens::rushed_withdrawal_as_supra(trustee, nft_id, signer::address_of(ben));
    }

    // -- claim_all_as_supra: happy path via manual holding period
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_claim_all_supra_happy_manual(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        escrow::start_holding_period(trustee, nft_id);
        advance_time(framework, 31 * SECONDS_PER_DAY);
        let ben_addr = signer::address_of(ben);
        let ben_supra_before = coin::balance<SupraCoin>(ben_addr);

        tokens::claim_all_as_supra(trustee, nft_id, ben_addr);

        let ben_supra_after = coin::balance<SupraCoin>(ben_addr);
        assert!(ben_supra_after > ben_supra_before, 8100);
    }

    // -- claim_all_as_supra: happy path via inactivity
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    fun test_tk_claim_all_supra_happy_inactivity(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // No start_holding_period -- exit via inactivity.
        advance_time(framework, 31 * SECONDS_PER_DAY);
        let ben_addr = signer::address_of(ben);
        let ben_supra_before = coin::balance<SupraCoin>(ben_addr);

        tokens::claim_all_as_supra(trustee, nft_id, ben_addr);

        let ben_supra_after = coin::balance<SupraCoin>(ben_addr);
        assert!(ben_supra_after > ben_supra_before, 8110);
    }

    // -- claim_all_as_supra: E_HOLDING_PERIOD_NOT_EXPIRED
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure(abort_code = 327697, location = deadmkt::escrow)]
    fun test_tk_claim_all_supra_not_expired(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        // No holding period started, no inactivity. Gate should fire.
        tokens::claim_all_as_supra(trustee, nft_id, signer::address_of(ben));
    }

    // -- claim_all_as_supra: E_NOT_TRUSTEE
    // DMKT14: caller must be the trustee. A non-trustee (rando) now trips
    // the trustee-identity gate (E_NOT_TRUSTEE = 1 -> permission_denied = 327681)
    // inside escrow::authorize_claim_all.
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::escrow)]
    fun test_tk_claim_all_supra_not_trustee(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, rando: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        escrow::start_holding_period(trustee, nft_id);
        advance_time(framework, 31 * SECONDS_PER_DAY);
        account::create_account_for_test(signer::address_of(rando));
        tokens::claim_all_as_supra(rando, nft_id, signer::address_of(ben));
    }

    // -- claim_all_as_supra: E_BLOCKED_GRACE_PERIOD (R52)
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure(abort_code = 327700, location = deadmkt::escrow)]
    fun test_tk_claim_all_supra_blocked_grace(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);
        escrow::start_holding_period(trustee, nft_id);
        advance_time(framework, 31 * SECONDS_PER_DAY);
        pool_config::block_nft_for_test(nft_id, @0xDEAD, 9999);
        tokens::claim_all_as_supra(trustee, nft_id, signer::address_of(ben));
    }

    // ================================================================
    // T-TK-H4: resolve_inactive unlocks a dead trustee's EXPIRED lock
    // back into escrow (the F4 lock arm -- post-expiry unlock performed
    // permissionlessly, tokens handed to the exit conversion via escrow)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE, janitor = @0xFACE)]
    fun test_tk_h4_resolve_unlocks_expired_lock(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, janitor: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        let trustee_addr = signer::address_of(trustee);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Lock 0.1 EMM for 1 hour, then the trustee goes dark.
        let lock_amount = 10000000;
        tokens::lock_from_escrow(trustee, 0, lock_amount, 3600);
        let emm_meta = tokens::get_metadata_address(0);
        let escrow_emm_before = escrow::get_balance(nft_id, emm_meta);
        assert!(tokens::has_active_locks(trustee_addr), 9000);

        // Past holding period (30d) + REACTIVATE_GRACE (2d): abandoned; the
        // 1-hour lock expired long ago.
        advance_time(framework, 32 * SECONDS_PER_DAY + 1);
        assert!(exits::is_abandoned(nft_id), 9001);
        assert!(tokens::has_expired_unclaimed_locks(trustee_addr), 9002);

        account::create_account_for_test(signer::address_of(janitor));
        exits::resolve_inactive(janitor, nft_id);

        // Lock drained back into the trustee's escrow ledger; nothing
        // pending remains (H7 lemma b).
        assert!(escrow::get_balance(nft_id, emm_meta) == escrow_emm_before + lock_amount, 9003);
        assert!(!tokens::has_expired_unclaimed_locks(trustee_addr), 9004);
        assert!(!tokens::has_pending_state(trustee_addr), 9005);
    }

    // ================================================================
    // T-TK-H4b: resolve_inactive leaves an UNEXPIRED lock alone -- the F4
    // wait-out (a lock is a market supply signal; never broken, not even
    // for the dead). With only an unexpired lock pending, there is nothing
    // resolvable YET -> E_NOTHING_TO_RESOLVE.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE, janitor = @0xFACE)]
    #[expected_failure(abort_code = 0x3000D, location = deadmkt::exits)]
    fun test_tk_h4_resolve_waits_out_unexpired_lock(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, janitor: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        let trustee_addr = signer::address_of(trustee);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Lock for ~40 days: still unexpired when the trustee is already
        // abandoned at day 32 (max_lock_duration default is 30d; use the
        // admin path to widen it for the fixture).
        tokens::update_lock_config(deployer, 3600, 90 * SECONDS_PER_DAY);
        tokens::lock_from_escrow(trustee, 0, 10000000, 40 * SECONDS_PER_DAY);

        advance_time(framework, 32 * SECONDS_PER_DAY + 1);
        assert!(exits::is_abandoned(nft_id), 9100);
        assert!(tokens::has_active_locks(trustee_addr), 9101);
        assert!(!tokens::has_expired_unclaimed_locks(trustee_addr), 9102);

        account::create_account_for_test(signer::address_of(janitor));
        exits::resolve_inactive(janitor, nft_id);
    }

    // ================================================================
    // H6: tokens-side floors
    // ================================================================

    // max_lock_duration above the Exit-guarantee hard cap is rejected.
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x10023, location = deadmkt::tokens)] // E_LOCK_CAP_EXCEEDED=35
    fun test_h6_lock_duration_over_cap_rejected(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);
        // Cap is 180 days (placeholder pending AOE6 calibration).
        tokens::update_lock_config(deployer, 3600, 181 * SECONDS_PER_DAY);
    }

    // first_mint_hold > UNREGISTERED_GRACE is rejected (cross-module
    // relational floor: a living trustee can always claim before becoming
    // judgeable by third parties).
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x10024, location = deadmkt::tokens)] // E_HOLD_EXCEEDS_UNREGISTERED_GRACE=36
    fun test_h6_first_mint_hold_over_unregistered_grace_rejected(
        framework: &signer, deployer: &signer,
    ) {
        setup_full(framework, deployer);
        let over = nft::get_unregistered_grace_secs() + 1;
        tokens::update_mint_config(deployer, over, 100, 518400, 10800, false);
    }

    // ================================================================
    // T-TK-H5a: imbalanced-remainder burn converts EVERYTHING at the peg --
    // nothing stranded, exact conservation, terminal resources destroyed
    // (H7 lemma e)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, other = @0xCAFE, payout = @0xFACE)]
    fun test_tk_h5_imbalanced_remainder_full_conversion(
        framework: &signer, deployer: &signer,
        trustee: &signer, other: &signer, payout: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(other), EVEN_SUPRA);
        let trustee_addr = signer::address_of(trustee);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Second registered trader to receive dust (creates the imbalance).
        let other_nft = setup_second_trader(other, trustee_addr, 0);

        // Allow dust donations (min_trade must be > donated amount).
        pool_config::update_min_trade_quantity(deployer, 20000000);
        let dust = 10000000; // 0.1 EMM
        tokens::donate_dust(trustee, other_nft, 0, dust);

        // Trustee escrow now imbalanced: EMM = EVEN - dust, KAY/TEE = EVEN.
        let emm_meta = tokens::get_metadata_address(0);
        assert!(escrow::get_balance(nft_id, emm_meta) == EVEN_AMOUNT - dust, 9200);

        // Clear the bootstrap lockout, then trustee-path burn to `payout`.
        advance_time(framework, 86_401);
        let payout_addr = signer::address_of(payout);
        account::create_account_for_test(payout_addr);
        let payout_signer = account::create_signer_for_test(payout_addr);
        coin::register<SupraCoin>(&payout_signer);

        let treasury_before = tokens::get_treasury_balance();
        exits::burn_trustee_nft(trustee, nft_id, payout_addr);

        // FULL conversion: (3*EVEN - dust) units * SUPRA_PER_TOKEN_UNIT.
        // The old min-triple sweep would have paid only 3*(EVEN - dust) and
        // stranded 2*dust units in a ghost escrow.
        let expected_supra = (EVEN_AMOUNT * 3 - dust) * 100;
        assert!(coin::balance<SupraCoin>(payout_addr) == expected_supra, 9201);

        // Exact conservation: treasury paid out exactly the converted
        // backing; the donated dust's backing stays behind for `other`.
        assert!(tokens::get_treasury_balance() == treasury_before - expected_supra, 9202);
        assert!(tokens::get_treasury_balance() == dust * 100, 9203);

        // I5: circulating reflects only the dust still held by `other`.
        let (circ_m, circ_k, circ_t) = tokens::get_circulating_supply();
        assert!(circ_m == dust && circ_k == 0 && circ_t == 0, 9204);

        // Lemma (e): no member-keyed resource survives the burn.
        assert!(!escrow::escrow_exists_for_test(nft_id), 9205);
        assert!(!tokens::token_vault_exists_for_test(trustee_addr), 9206);
        assert!(!tokens::mint_state_exists_for_test(trustee_addr), 9207);
        assert!(nft::is_burned(nft_id), 9208);
    }

    // ================================================================
    // T-TK-H5b: an EXPIRED-but-unclaimed lock at burn time is drained into
    // the conversion; the emptied TokenVault is destroyed with the rest
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE, payout = @0xFACE)]
    fun test_tk_h5_expired_lock_drained_at_burn(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, payout: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        let trustee_addr = signer::address_of(trustee);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Lock 0.1 EMM for an hour and never unlock it.
        tokens::lock_from_escrow(trustee, 0, 10000000, 3600);
        assert!(tokens::has_active_locks(trustee_addr), 9300);

        // Past the lockout AND the lock expiry.
        advance_time(framework, 86_401);
        assert!(tokens::has_expired_unclaimed_locks(trustee_addr), 9301);

        let payout_addr = signer::address_of(payout);
        account::create_account_for_test(payout_addr);
        let payout_signer = account::create_signer_for_test(payout_addr);
        coin::register<SupraCoin>(&payout_signer);

        exits::burn_trustee_nft(trustee, nft_id, payout_addr);

        // The expired lock was drained back into escrow and converted with
        // everything else: the payout received the FULL original mint.
        assert!(coin::balance<SupraCoin>(payout_addr) == EVEN_AMOUNT * 3 * 100, 9302);
        assert!(tokens::get_treasury_balance() == 0, 9303);

        // Vault empty + destroyed; escrow + mint state gone (lemma e).
        assert!(!tokens::token_vault_exists_for_test(trustee_addr), 9304);
        assert!(!escrow::escrow_exists_for_test(nft_id), 9305);
        assert!(!tokens::mint_state_exists_for_test(trustee_addr), 9306);
    }

    // ================================================================
    // T-TK-H5c: an UNEXPIRED lock blocks the burn (F4 wait-out at the
    // terminal transition -- never break a live lock)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, ben = @0xCAFE)]
    #[expected_failure(abort_code = 0x3001B, location = deadmkt::tokens)]
    fun test_tk_h5_unexpired_lock_blocks_burn(
        framework: &signer, deployer: &signer, trustee: &signer, ben: &signer,
    ) acquires TestMintCap {
        let nft_id = setup_registered_trader(framework, deployer, trustee,
            signer::address_of(ben), EVEN_SUPRA);
        tokens::request_mint(trustee, EVEN_AMOUNT, EVEN_AMOUNT, EVEN_AMOUNT);
        tokens::claim_mint(trustee);

        // Lock for 40 days (config widened), then try to burn on day 1+.
        tokens::update_lock_config(deployer, 3600, 90 * SECONDS_PER_DAY);
        tokens::lock_from_escrow(trustee, 0, 10000000, 40 * SECONDS_PER_DAY);
        advance_time(framework, 86_401);

        // Expired-drain finds nothing; the trio gate aborts on the live
        // lock: tokens::E_HAS_ACTIVE_LOCKS (invalid_state(27) = 0x3001B).
        exits::burn_trustee_nft(trustee, nft_id, signer::address_of(ben));
    }
}
