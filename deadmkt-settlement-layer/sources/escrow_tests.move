// escrow.move -- Unit Tests
//
// Tests match the formal specification in escrow.spec.move.
// Uses real NFT minting (with SupraCoin bond) and FA token creation
// to exercise the full escrow lifecycle.
// Run with: `aptos move test --filter escrow_tests`
#[test_only]
module deadmkt::escrow_tests {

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
    use supra_framework::primary_fungible_store;

    use deadmkt::nft;
    use deadmkt::escrow;
    use deadmkt::pool_config;

    // ================================================================
    // Constants
    // ================================================================

    const DEFAULT_BOND: u64 = 1000000000000; // 10_000 SUPRA
    const DEFAULT_LOCK: u64 = 2592000;       // 30 days
    const FA_AMOUNT: u64 = 500000000;        // 5 tokens (8 decimals)
    const SECONDS_PER_DAY: u64 = 86400;

    // ================================================================
    // Test-only resources
    // ================================================================

    struct TestMintCap has key {
        mint_cap: coin::MintCapability<SupraCoin>,
    }

    struct TestFAMintRef has key {
        mint_ref: fungible_asset::MintRef,
        metadata_addr: address,
    }

    /// Three FA tokens for testing withdraw_triples_to_wallet.
    struct TestTripleMintRefs has key {
        mint_ref_a: fungible_asset::MintRef,
        mint_ref_b: fungible_asset::MintRef,
        mint_ref_c: fungible_asset::MintRef,
        addr_a: address,
        addr_b: address,
        addr_c: address,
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
    /// Init order: account -> chain_id -> timestamp -> reconfiguration -> block
    ///             -> SupraCoin -> pool_config -> nft -> escrow -> FA token
    fun setup_full(framework: &signer, deployer: &signer) {
        // Framework infrastructure
        account::create_account_for_test(signer::address_of(framework));
        chain_id::initialize_for_test(framework, 4);
        timestamp::set_time_has_started_for_testing(framework);
        reconfiguration::initialize_for_test(framework);
        block::initialize_for_test(framework, 1000);

        let deployer_addr = signer::address_of(deployer);
        if (!account::exists_at(deployer_addr)) {
            account::create_account_for_test(deployer_addr);
        };

        // SupraCoin -- keep mint_cap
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
        nft::init_for_test(deployer);
        escrow::init_for_test(deployer);

        // Create test FA token -- store MintRef for later use
        create_test_fa_token(deployer);
    }

    /// Create a test fungible asset (USDC-like) and store MintRef.
    fun create_test_fa_token(deployer: &signer) {
        let constructor_ref = object::create_named_object(deployer, b"test_usdc");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &constructor_ref,
            option::none(),          // no max supply
            string::utf8(b"Test USDC"),
            string::utf8(b"USDC"),
            8,
            string::utf8(b""),
            string::utf8(b""),
        );
        let mint_ref = fungible_asset::generate_mint_ref(&constructor_ref);
        let metadata_addr = object::address_from_constructor_ref(&constructor_ref);
        move_to(deployer, TestFAMintRef { mint_ref, metadata_addr });
    }

    /// Get the test FA token metadata address.
    fun get_test_token_addr(): address acquires TestFAMintRef {
        borrow_global<TestFAMintRef>(@deadmkt).metadata_addr
    }

    /// Mint FA tokens to an account's primary store.
    fun mint_fa_to(addr: address, amount: u64) acquires TestFAMintRef {
        let ref = borrow_global<TestFAMintRef>(@deadmkt);
        let fa = fungible_asset::mint(&ref.mint_ref, amount);
        primary_fungible_store::deposit(addr, fa);
    }

    /// Create 3 FA tokens (simulating EMM/KAY/TEE) for withdraw_triples_to_wallet tests.
    fun create_triple_fa_tokens(deployer: &signer) {
        let cons_a = object::create_named_object(deployer, b"test_emm");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &cons_a, option::none(), string::utf8(b"Test EMM"), string::utf8(b"EMM"),
            5, string::utf8(b""), string::utf8(b""),
        );
        let mint_ref_a = fungible_asset::generate_mint_ref(&cons_a);
        let addr_a = object::address_from_constructor_ref(&cons_a);

        let cons_b = object::create_named_object(deployer, b"test_kay");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &cons_b, option::none(), string::utf8(b"Test KAY"), string::utf8(b"KAY"),
            5, string::utf8(b""), string::utf8(b""),
        );
        let mint_ref_b = fungible_asset::generate_mint_ref(&cons_b);
        let addr_b = object::address_from_constructor_ref(&cons_b);

        let cons_c = object::create_named_object(deployer, b"test_tee");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &cons_c, option::none(), string::utf8(b"Test TEE"), string::utf8(b"TEE"),
            5, string::utf8(b""), string::utf8(b""),
        );
        let mint_ref_c = fungible_asset::generate_mint_ref(&cons_c);
        let addr_c = object::address_from_constructor_ref(&cons_c);

        move_to(deployer, TestTripleMintRefs {
            mint_ref_a, mint_ref_b, mint_ref_c,
            addr_a, addr_b, addr_c,
        });
    }

    /// Mint triple FA tokens to an address.
    fun mint_triples_to(addr: address, amount: u64) acquires TestTripleMintRefs {
        let refs = borrow_global<TestTripleMintRefs>(@deadmkt);
        primary_fungible_store::deposit(addr, fungible_asset::mint(&refs.mint_ref_a, amount));
        primary_fungible_store::deposit(addr, fungible_asset::mint(&refs.mint_ref_b, amount));
        primary_fungible_store::deposit(addr, fungible_asset::mint(&refs.mint_ref_c, amount));
    }

    /// Get triple token addresses.
    fun get_triple_addrs(): (address, address, address) acquires TestTripleMintRefs {
        let refs = borrow_global<TestTripleMintRefs>(@deadmkt);
        (refs.addr_a, refs.addr_b, refs.addr_c)
    }

    /// Full setup with 3 tokens: mint NFT + register + deposit all 3 tokens to escrow.
    fun setup_registered_triple_trader(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_addr: address,
        amount_per_token: u64,
    ): u64 acquires TestMintCap, TestTripleMintRefs {
        setup_full(framework, deployer);
        create_triple_fa_tokens(deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xBB);
        escrow::register_trader(trustee, nft_id, 30, true);
        let trustee_addr = signer::address_of(trustee);
        mint_triples_to(trustee_addr, amount_per_token);
        let (addr_a, addr_b, addr_c) = get_triple_addrs();
        escrow::deposit(trustee, addr_a, amount_per_token);
        escrow::deposit(trustee, addr_b, amount_per_token);
        escrow::deposit(trustee, addr_c, amount_per_token);
        nft_id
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

    /// Mint NFT pair (funds trustee with SUPRA, creates NFT, returns nft_id).
    fun mint_nft_pair(
        trustee: &signer, beneficiary_addr: address, pubkey_seed: u8,
    ): u64 acquires TestMintCap {
        let trustee_addr = signer::address_of(trustee);
        fund_supra(trustee_addr, DEFAULT_BOND);
        fund_supra(beneficiary_addr, 0);
        nft::mint_pair(trustee, dummy_pubkey(pubkey_seed), beneficiary_addr);
        let (_, nft_id) = nft::get_trustee_nft_id(trustee_addr);
        nft_id
    }

    /// Full setup: mint NFT + register trader + fund FA tokens.
    fun setup_registered_trader(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_addr: address,
    ): u64 acquires TestMintCap, TestFAMintRef {
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);
        // Fund trustee with FA tokens for deposit tests
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        nft_id
    }

    // ================================================================
    // T1: Init values
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t1_init_values(framework: &signer, deployer: &signer) {
        setup_full(framework, deployer);
        let vault_addr = escrow::get_vault_address();
        assert!(vault_addr != @0x0, 100);
    }

    // ================================================================
    // T2: Register trader -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t2_register_trader_happy(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);

        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);

        // Not registered yet
        assert!(escrow::is_registered(trustee_addr) == false, 200);

        // Register
        escrow::register_trader(trustee, nft_id, 30, true);

        // Now registered
        assert!(escrow::is_registered(trustee_addr) == true, 201);

        // Live count NOT incremented -- node not counted until first heartbeat
        assert!(pool_config::get_live_nft_count() == 0, 202);

        // Withdrawal config set
        let (cfg_nft_id, days, rushed_enabled, holding_started, _, _) =
            escrow::get_withdrawal_config(nft_id);
        assert!(cfg_nft_id == nft_id, 203);
        assert!(days == 30, 204);
        assert!(rushed_enabled == true, 205);
        assert!(holding_started == false, 206);
    }

    // ================================================================
    // T3: Register trader -- not a trustee (no TrusteeNFT)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::escrow)]
    fun test_t3_register_not_trustee(
        framework: &signer, deployer: &signer, rando: &signer,
    ) {
        setup_full(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        escrow::register_trader(rando, 1, 30, true); // E_NOT_TRUSTEE
    }

    // ================================================================
    // T4: Register trader -- already registered
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 524291, location = deadmkt::escrow)]
    fun test_t4_register_already_registered(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, signer::address_of(beneficiary_acct), 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);
        escrow::register_trader(trustee, nft_id, 30, true); // E_ALREADY_REGISTERED
    }

    // ================================================================
    // T5: Register trader -- invalid holding period
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 65554, location = deadmkt::escrow)]
    fun test_t5_register_bad_holding_period(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, signer::address_of(beneficiary_acct), 0xAA);
        escrow::register_trader(trustee, nft_id, 0, true); // E_INVALID_HOLDING_PERIOD (0 days)
    }

    // ================================================================
    // T6: Deposit -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t6_deposit_happy(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );

        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        let balance = escrow::get_balance(nft_id, token_addr);
        assert!(balance == FA_AMOUNT, 600);
    }

    // ================================================================
    // T7: Deposit -- zero amount
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 65545, location = deadmkt::escrow)]
    fun test_t7_deposit_zero(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, 0); // E_ZERO_AMOUNT
    }

    // ================================================================
    // T8: Deposit -- not registered
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 393220, location = deadmkt::escrow)]
    fun test_t8_deposit_not_registered(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        setup_full(framework, deployer);
        let _nft_id = mint_nft_pair(trustee, signer::address_of(beneficiary_acct), 0xAA);
        // DON'T register
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT); // E_NOT_REGISTERED
    }

    // ================================================================
    // T9: Transfer to beneficiary -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t9_transfer_to_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();

        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        assert!(escrow::get_balance(nft_id, token_addr) == FA_AMOUNT, 900);

        let transfer_amount = FA_AMOUNT / 2;
        escrow::transfer_to_beneficiary(trustee, nft_id, token_addr, transfer_amount);

        // Escrow balance decreased
        assert!(escrow::get_balance(nft_id, token_addr) == FA_AMOUNT - transfer_amount, 901);

        // Beneficiary received FA tokens
        let metadata_obj = object::address_to_object<fungible_asset::Metadata>(token_addr);
        let ben_balance = primary_fungible_store::balance(beneficiary_addr, metadata_obj);
        assert!(ben_balance == transfer_amount, 902);
    }

    // ================================================================
    // T10: Transfer to beneficiary -- insufficient balance
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196618, location = deadmkt::escrow)]
    fun test_t10_transfer_insufficient(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Try to transfer more than balance
        escrow::transfer_to_beneficiary(trustee, nft_id, token_addr, FA_AMOUNT + 1); // E_INSUFFICIENT_BALANCE
    }

    // ================================================================
    // T11: Request rushed withdrawal -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t11_rushed_withdrawal_request(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);

        assert!(escrow::has_pending_rushed(nft_id) == true, 1100);
    }

    // ================================================================
    // T12: Cancel rushed withdrawal
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t12_cancel_rushed_withdrawal(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);
        assert!(escrow::has_pending_rushed(nft_id) == true, 1200);

        escrow::cancel_rushed_withdrawal(beneficiary_acct, nft_id);
        assert!(escrow::has_pending_rushed(nft_id) == false, 1201);
    }

    // ================================================================
    // T13: Execute rushed withdrawal after grace
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t13_execute_rushed_withdrawal(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);

        // Advance past grace period (30 batches * 20 blocks/batch + fencepost)
        advance_blocks(framework, 601);

        escrow::execute_rushed_withdrawal(beneficiary_acct, nft_id);

        // Escrow balance zeroed
        assert!(escrow::get_balance(nft_id, token_addr) == 0, 1300);

        // Beneficiary received FA tokens
        let metadata_obj = object::address_to_object<fungible_asset::Metadata>(token_addr);
        let ben_balance = primary_fungible_store::balance(beneficiary_addr, metadata_obj);
        assert!(ben_balance == FA_AMOUNT, 1301);

        // Pending cleared
        assert!(escrow::has_pending_rushed(nft_id) == false, 1302);
    }

    // ================================================================
    // T14: Execute rushed -- grace not met
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327699, location = deadmkt::escrow)]
    fun test_t14_rushed_grace_not_met(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);
        // Don't advance blocks
        escrow::execute_rushed_withdrawal(beneficiary_acct, nft_id); // E_GRACE_NOT_MET
    }

    // ================================================================
    // T15: Rushed -- not enabled
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196619, location = deadmkt::escrow)]
    fun test_t15_rushed_not_enabled(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, signer::address_of(beneficiary_acct), 0xAA);
        // Register with rushed disabled
        escrow::register_trader(trustee, nft_id, 30, false);

        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT); // E_RUSHED_NOT_ENABLED
    }

    // ================================================================
    // T16: Start holding period -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t16_start_holding_period(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );

        escrow::start_holding_period(beneficiary_acct, nft_id);

        let (_, _, _, holding_started, _, trigger) = escrow::get_withdrawal_config(nft_id);
        assert!(holding_started == true, 1600);
        assert!(trigger == 1, 1601); // TRIGGER_MANUAL = 1
    }

    // ================================================================
    // T17: Mutual exclusion -- holding blocks rushed
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196621, location = deadmkt::escrow)]
    fun test_t17_holding_blocks_rushed(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::start_holding_period(beneficiary_acct, nft_id);
        // Rushed blocked while holding period active
        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT); // E_HOLDING_PERIOD_ACTIVE
    }

    // ================================================================
    // T18: Mutual exclusion -- rushed blocks holding
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196616, location = deadmkt::escrow)]
    fun test_t18_rushed_blocks_holding(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);
        // Holding blocked while rushed pending
        escrow::start_holding_period(beneficiary_acct, nft_id); // E_PENDING_WITHDRAWAL
    }

    // ================================================================
    // T19: Cancel holding period
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t19_cancel_holding_period(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );

        escrow::start_holding_period(beneficiary_acct, nft_id);
        escrow::cancel_holding_period(beneficiary_acct, nft_id);

        let (_, _, _, holding_started, _, trigger) = escrow::get_withdrawal_config(nft_id);
        assert!(holding_started == false, 1900);
        assert!(trigger == 0, 1901); // TRIGGER_NONE = 0
    }

    // ================================================================
    // T20: Claim all after holding period expires
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t20_claim_all_after_holding(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Start holding period
        escrow::start_holding_period(beneficiary_acct, nft_id);

        // Advance past holding period (30 days)
        advance_time(framework, 30 * SECONDS_PER_DAY + 1);

        escrow::claim_all(beneficiary_acct, nft_id);

        // Escrow empty
        assert!(escrow::get_balance(nft_id, token_addr) == 0, 2000);

        // Beneficiary received
        let metadata_obj = object::address_to_object<fungible_asset::Metadata>(token_addr);
        let ben_balance = primary_fungible_store::balance(beneficiary_addr, metadata_obj);
        assert!(ben_balance == FA_AMOUNT, 2001);
    }

    // ================================================================
    // T21: Claim all via inactivity
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t21_claim_all_via_inactivity(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // NO holding period started -- just go inactive
        advance_time(framework, 30 * SECONDS_PER_DAY + 1);

        escrow::claim_all(beneficiary_acct, nft_id);

        assert!(escrow::get_balance(nft_id, token_addr) == 0, 2100);
    }

    // ================================================================
    // T22: Claim all -- holding period not expired yet
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327697, location = deadmkt::escrow)]
    fun test_t22_claim_all_not_expired(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Active trader, no holding period -- claim should fail
        escrow::claim_all(beneficiary_acct, nft_id); // E_HOLDING_PERIOD_NOT_EXPIRED
    }

    // ================================================================
    // T23: Deregister trader -- happy path (empty balances)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t23_deregister_happy(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );

        // Don't deposit anything -- balances are zero
        assert!(escrow::is_registered(signer::address_of(trustee)) == true, 2300);

        escrow::deregister_trader(beneficiary_acct, nft_id);

        assert!(escrow::is_registered(signer::address_of(trustee)) == false, 2301);
        assert!(pool_config::get_live_nft_count() == 0, 2302);
    }

    // ================================================================
    // T24: Deregister -- non-empty escrow
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196615, location = deadmkt::escrow)]
    fun test_t24_deregister_not_empty(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::deregister_trader(beneficiary_acct, nft_id); // E_ESCROW_NOT_EMPTY
    }

    // ================================================================
    // T25: Transfer to beneficiary -- not trustee
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::escrow)]
    fun test_t25_transfer_not_trustee(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        account::create_account_for_test(signer::address_of(rando));
        escrow::transfer_to_beneficiary(rando, nft_id, token_addr, 1); // E_NOT_TRUSTEE
    }

    // ================================================================
    // T26: is_active -- freshly registered = active
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t26_is_active_fresh(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        assert!(escrow::is_active(nft_id) == true, 2600);
    }

    // ================================================================
    // T27: is_active -- inactive after holding expiry
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t27_is_active_after_holding_expiry(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        escrow::start_holding_period(beneficiary_acct, nft_id);
        advance_time(framework, 30 * SECONDS_PER_DAY + 1);

        assert!(escrow::is_active(nft_id) == false, 2700);
    }

    // ================================================================
    // T28: get_balance -- returns 0 for unknown token
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t28_balance_unknown_token(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        // Query for a token never deposited
        let balance = escrow::get_balance(nft_id, @0xDEAD);
        assert!(balance == 0, 2800);
    }

    // ================================================================
    // T29: Duplicate rushed request
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 524300, location = deadmkt::escrow)]
    fun test_t29_duplicate_rushed(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT / 2);
        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT / 2); // E_WITHDRAWAL_ALREADY_PENDING
    }

    // ================================================================
    // T30: Re-register after deregister (ghost Escrow reuse)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t30_reregister_after_deregister(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );

        // Deregister (empty balances)
        escrow::deregister_trader(beneficiary_acct, nft_id);
        assert!(escrow::is_registered(trustee_addr) == false, 3000);
        assert!(pool_config::get_live_nft_count() == 0, 3001);

        // Re-register (reuses ghost Escrow)
        escrow::register_trader(trustee, nft_id, 14, false);
        assert!(escrow::is_registered(trustee_addr) == true, 3002);
        // live_nft_count stays 0 -- not counted until first heartbeat
        assert!(pool_config::get_live_nft_count() == 0, 3003);

        // New config values
        let (_, days, rushed, _, _, _) = escrow::get_withdrawal_config(nft_id);
        assert!(days == 14, 3004);
        assert!(rushed == false, 3005);
    }

    // ================================================================
    // PRIORITY 2: Beneficiary permission tests
    // Every beneficiary-side entry point needs a wrong-caller test.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327685, location = deadmkt::escrow)]
    fun test_deregister_not_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        account::create_account_for_test(signer::address_of(rando));
        escrow::deregister_trader(rando, nft_id); // E_NOT_BENEFICIARY
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327685, location = deadmkt::escrow)]
    fun test_request_rushed_not_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        account::create_account_for_test(signer::address_of(rando));
        escrow::request_rushed_withdrawal(rando, nft_id, token_addr, FA_AMOUNT); // E_NOT_BENEFICIARY
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327685, location = deadmkt::escrow)]
    fun test_execute_rushed_not_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);
        advance_blocks(framework, 31);
        account::create_account_for_test(signer::address_of(rando));
        escrow::execute_rushed_withdrawal(rando, nft_id); // E_NOT_BENEFICIARY
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327685, location = deadmkt::escrow)]
    fun test_cancel_rushed_not_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);
        account::create_account_for_test(signer::address_of(rando));
        escrow::cancel_rushed_withdrawal(rando, nft_id); // E_NOT_BENEFICIARY
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327685, location = deadmkt::escrow)]
    fun test_start_holding_not_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        account::create_account_for_test(signer::address_of(rando));
        escrow::start_holding_period(rando, nft_id); // E_NOT_BENEFICIARY
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327685, location = deadmkt::escrow)]
    fun test_cancel_holding_not_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        escrow::start_holding_period(beneficiary_acct, nft_id);
        account::create_account_for_test(signer::address_of(rando));
        escrow::cancel_holding_period(rando, nft_id); // E_NOT_BENEFICIARY
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xBAD)]
    #[expected_failure(abort_code = 327685, location = deadmkt::escrow)]
    fun test_claim_all_not_beneficiary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, rando: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::start_holding_period(beneficiary_acct, nft_id);
        advance_time(framework, 30 * SECONDS_PER_DAY + 1);
        account::create_account_for_test(signer::address_of(rando));
        escrow::claim_all(rando, nft_id); // E_NOT_BENEFICIARY
    }

    // ================================================================
    // PRIORITY 3: Missing negative tests
    // ================================================================

    // Cancel holding when none started
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196623, location = deadmkt::escrow)]
    fun test_cancel_holding_none_started(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        escrow::cancel_holding_period(beneficiary_acct, nft_id); // E_NO_HOLDING_PERIOD
    }

    // Cancel holding after expiry
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196624, location = deadmkt::escrow)]
    fun test_cancel_holding_after_expiry(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        escrow::start_holding_period(beneficiary_acct, nft_id);
        advance_time(framework, 30 * SECONDS_PER_DAY + 1);
        escrow::cancel_holding_period(beneficiary_acct, nft_id); // E_ALREADY_EXPIRED
    }

    // Execute rushed with no pending
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 393230, location = deadmkt::escrow)]
    fun test_execute_rushed_no_pending(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        escrow::execute_rushed_withdrawal(beneficiary_acct, nft_id); // E_NO_PENDING_WITHDRAWAL
    }

    // Cancel rushed with no pending
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 393230, location = deadmkt::escrow)]
    fun test_cancel_rushed_no_pending(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        escrow::cancel_rushed_withdrawal(beneficiary_acct, nft_id); // E_NO_PENDING_WITHDRAWAL
    }

    // Deregister with pending rushed
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196616, location = deadmkt::escrow)]
    fun test_deregister_pending_rushed(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        // Don't deposit -- rushed request doesn't check balance.
        // This way escrow is empty and the pending_rushed check fires.
        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);
        escrow::deregister_trader(beneficiary_acct, nft_id); // E_PENDING_WITHDRAWAL
    }

    // Register with wrong nft_id
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, trustee2 = @0xFACE)]
    #[expected_failure(abort_code = 65538, location = deadmkt::escrow)]
    fun test_register_wrong_nft_id(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer, trustee2: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let _nft_id1 = mint_nft_pair(trustee, signer::address_of(beneficiary_acct), 0xAA);
        fund_supra(signer::address_of(trustee2), DEFAULT_BOND);
        fund_supra(@0xDEAF, 0);
        nft::mint_pair(trustee2, dummy_pubkey(0xBB), @0xDEAF);
        let (_, nft_id2) = nft::get_trustee_nft_id(signer::address_of(trustee2));
        // trustee tries to register with trustee2's nft_id
        escrow::register_trader(trustee, nft_id2, 30, true); // E_NFT_MISMATCH
    }

    // Transfer to beneficiary while inactive (holding period expired)
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196614, location = deadmkt::escrow)]
    fun test_transfer_while_inactive(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, signer::address_of(beneficiary_acct),
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Go inactive
        advance_time(framework, 30 * SECONDS_PER_DAY + 1);
        escrow::transfer_to_beneficiary(trustee, nft_id, token_addr, 1); // E_NOT_ACTIVE
    }

    // ================================================================
    // PRIORITY 3b: Positive verification gaps
    // ================================================================

    // Claim all with multiple token types
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_claim_all_multi_token(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token1_addr = get_test_token_addr();

        // Create second FA token
        let constructor_ref2 = object::create_named_object(deployer, b"test_weth");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &constructor_ref2,
            option::none(),
            string::utf8(b"Test WETH"),
            string::utf8(b"WETH"),
            8,
            string::utf8(b""),
            string::utf8(b""),
        );
        let mint_ref2 = fungible_asset::generate_mint_ref(&constructor_ref2);
        let token2_addr = object::address_from_constructor_ref(&constructor_ref2);

        // Fund trustee with both tokens
        escrow::deposit(trustee, token1_addr, FA_AMOUNT);

        let fa2 = fungible_asset::mint(&mint_ref2, FA_AMOUNT * 2);
        primary_fungible_store::deposit(signer::address_of(trustee), fa2);
        escrow::deposit(trustee, token2_addr, FA_AMOUNT * 2);

        // Verify both deposited
        assert!(escrow::get_balance(nft_id, token1_addr) == FA_AMOUNT, 4000);
        assert!(escrow::get_balance(nft_id, token2_addr) == FA_AMOUNT * 2, 4001);

        // Start holding + expire
        escrow::start_holding_period(beneficiary_acct, nft_id);
        advance_time(framework, 30 * SECONDS_PER_DAY + 1);

        // Claim all -- both tokens in one tx
        escrow::claim_all(beneficiary_acct, nft_id);

        // Both balances zeroed
        assert!(escrow::get_balance(nft_id, token1_addr) == 0, 4002);
        assert!(escrow::get_balance(nft_id, token2_addr) == 0, 4003);

        // Beneficiary received both
        let meta1 = object::address_to_object<fungible_asset::Metadata>(token1_addr);
        let meta2 = object::address_to_object<fungible_asset::Metadata>(token2_addr);
        assert!(primary_fungible_store::balance(beneficiary_addr, meta1) == FA_AMOUNT, 4004);
        assert!(primary_fungible_store::balance(beneficiary_addr, meta2) == FA_AMOUNT * 2, 4005);
    }

    // Rushed withdrawal: partial amount (available < requested)
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_rushed_partial_amount(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Request MORE than deposited
        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT * 10);

        // During grace, trustee withdraws some via transfer_to_beneficiary
        let withdraw_amount = FA_AMOUNT / 2;
        escrow::transfer_to_beneficiary(trustee, nft_id, token_addr, withdraw_amount);
        let _remaining = FA_AMOUNT - withdraw_amount;

        // Advance past grace (30 batches * 20 blocks/batch + fencepost)
        advance_blocks(framework, 601);

        // Execute -- should get min(requested, available) = remaining
        escrow::execute_rushed_withdrawal(beneficiary_acct, nft_id);

        assert!(escrow::get_balance(nft_id, token_addr) == 0, 4100);

        // Beneficiary got both: withdraw_amount + remaining = FA_AMOUNT
        let metadata_obj = object::address_to_object<fungible_asset::Metadata>(token_addr);
        let ben_balance = primary_fungible_store::balance(beneficiary_addr, metadata_obj);
        assert!(ben_balance == FA_AMOUNT, 4101);
    }

    // Verify get_withdrawal_config after re-registration reflects new values
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_withdrawal_config_after_reregister(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );

        // First registration: 30 days, rushed enabled
        let (_, days, rushed, _, _, _) = escrow::get_withdrawal_config(nft_id);
        assert!(days == 30, 4200);
        assert!(rushed == true, 4201);

        escrow::deregister_trader(beneficiary_acct, nft_id);
        // Re-register with different config
        escrow::register_trader(trustee, nft_id, 7, false);

        let (_, days2, rushed2, holding_started, _, trigger) = escrow::get_withdrawal_config(nft_id);
        assert!(days2 == 7, 4202);
        assert!(rushed2 == false, 4203);
        assert!(holding_started == false, 4204);
        assert!(trigger == 0, 4205); // TRIGGER_NONE
    }

    // ================================================================
    // R50: Blocked NFT -- register and deposit rejected
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327701, location = deadmkt::escrow)] // E_NFT_BLOCKED = 21, permission_denied
    fun test_r50_register_blocked_nft(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, signer::address_of(beneficiary_acct), 0xAA);

        // Block the NFT (enforcement far in the future = still in grace)
        pool_config::block_nft_for_test(nft_id, @0xDEAD, 9999);

        // Try to register -- should abort E_NFT_BLOCKED
        escrow::register_trader(trustee, nft_id, 30, true);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327701, location = deadmkt::escrow)] // E_NFT_BLOCKED = 21, permission_denied
    fun test_r50_deposit_blocked_nft(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();

        // Block the NFT after registration
        pool_config::block_nft_for_test(nft_id, @0xDEAD, 9999);

        // Try to deposit -- should abort E_NFT_BLOCKED
        escrow::deposit(trustee, token_addr, 100);
    }

    // ================================================================
    // R52: Grace period freeze -- withdrawals blocked during grace
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327700, location = deadmkt::escrow)] // E_BLOCKED_GRACE_PERIOD = 20, permission_denied
    fun test_r52_transfer_during_grace(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();

        // Deposit funds
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Block NFT with enforcement far in the future (grace active)
        pool_config::block_nft_for_test(nft_id, @0xDEAD, 9999);

        // Try transfer_to_beneficiary during grace -- should abort E_BLOCKED_GRACE_PERIOD
        escrow::transfer_to_beneficiary(trustee, nft_id, token_addr, 100);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327700, location = deadmkt::escrow)] // E_BLOCKED_GRACE_PERIOD = 20, permission_denied
    fun test_r52_execute_rushed_during_grace(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();

        // Deposit funds
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Request rushed withdrawal
        escrow::request_rushed_withdrawal(beneficiary_acct, nft_id, token_addr, FA_AMOUNT);

        // Advance past rushed grace period (rushed_grace_batches=30, blocks_per_batch=20)
        advance_blocks(framework, 601);

        // Block NFT with enforcement far in the future (grace active)
        pool_config::block_nft_for_test(nft_id, @0xDEAD, 9999);

        // Try execute_rushed during grace -- should abort E_BLOCKED_GRACE_PERIOD
        escrow::execute_rushed_withdrawal(beneficiary_acct, nft_id);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 327700, location = deadmkt::escrow)] // E_BLOCKED_GRACE_PERIOD = 20, permission_denied
    fun test_r52_claim_all_during_grace(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_trader(
            framework, deployer, trustee, beneficiary_addr,
        );
        let token_addr = get_test_token_addr();

        // Deposit funds
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Start holding period and wait for expiry (30 days)
        escrow::start_holding_period(beneficiary_acct, nft_id);
        advance_time(framework, 31 * SECONDS_PER_DAY);

        // Block NFT with enforcement far in the future (grace active)
        pool_config::block_nft_for_test(nft_id, @0xDEAD, 9999);

        // Try claim_all during grace -- should abort E_BLOCKED_GRACE_PERIOD
        escrow::claim_all(beneficiary_acct, nft_id);
    }

    // ================================================================
    // HEARTBEAT TESTS
    //
    // Tests T-HB-01 through T-HB-29 from HEARTBEAT_SCOPE.md
    // These test the full heartbeat lifecycle across escrow + pool_config.
    //
    // NOTE: When heartbeat is implemented, existing tests T2 (line 225),
    // T-deregister (line 686), and T-reregister (lines 816/821) must be
    // updated to reflect that register_trader no longer increments
    // live_nft_count. The heartbeat is the sole path to increment.
    // ================================================================

    // T-HB-01: register_trader does NOT increment live_nft_count
    // T-HB-02: register_trader with no heartbeat: live_nft_count stays 0
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_01_register_no_count(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);

        // Register trader
        escrow::register_trader(trustee, nft_id, 30, true);

        // live_nft_count must be 0 -- registration no longer increments
        assert!(pool_config::get_live_nft_count() == 0, 10001);
        assert!(pool_config::get_active_heartbeat_count() == 0, 10002);
    }

    // T-HB-03: first heartbeat after register + deposit increments count
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_03_first_heartbeat(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        // Deposit tokens
        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // Still not counted (no heartbeat yet)
        assert!(pool_config::get_live_nft_count() == 0, 10101);

        // First heartbeat
        escrow::heartbeat(trustee);

        // Now counted
        assert!(pool_config::get_live_nft_count() == 1, 10102);
        assert!(pool_config::get_active_heartbeat_count() == 1, 10103);
        assert!(pool_config::is_heartbeat_alive(nft_id) == true, 10104);
    }

    // T-HB-04: subsequent heartbeat updates timestamp, count unchanged
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_04_subsequent_heartbeat(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        escrow::deposit(trustee, token_addr, FA_AMOUNT);

        // First heartbeat
        escrow::heartbeat(trustee);
        let first_batch = pool_config::get_last_heartbeat(nft_id);
        assert!(pool_config::get_live_nft_count() == 1, 10201);

        // Advance some blocks
        advance_blocks(framework, 21); // past one batch

        // Second heartbeat
        escrow::heartbeat(trustee);
        let second_batch = pool_config::get_last_heartbeat(nft_id);

        // Count unchanged, timestamp updated
        assert!(pool_config::get_live_nft_count() == 1, 10202);
        assert!(second_batch >= first_batch, 10203);
    }

    // T-HB-05: non-registered address rejected
    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xDEAD)]
    #[expected_failure] // E_NOT_REGISTERED
    fun test_hb_05_not_registered(
        framework: &signer, deployer: &signer, rando: &signer,
    ) {
        setup_full(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        escrow::heartbeat(rando);
    }

    // T-HB-06: heartbeat with zero escrow balance rejected
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure] // E_INSUFFICIENT_ESCROW
    fun test_hb_06_zero_balance(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        // Registered but no deposit -- heartbeat should fail
        escrow::heartbeat(trustee);
    }

    // T-HB-07: heartbeat with 1 token of any type succeeds
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_07_minimum_balance(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        // Deposit exactly 1 unit
        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), 1);
        escrow::deposit(trustee, token_addr, 1);

        // Heartbeat should succeed with 1 unit
        escrow::heartbeat(trustee);
        assert!(pool_config::get_live_nft_count() == 1, 10401);
    }

    // T-HB-11: deregister_trader calls remove_heartbeat, decrements count
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_11_deregister_decrements(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        // Deposit + heartbeat to become alive
        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::heartbeat(trustee);
        assert!(pool_config::get_live_nft_count() == 1, 10501);

        // Withdraw all so we can deregister (requires zero balance)
        // Use claim_all via beneficiary after holding period
        escrow::start_holding_period(beneficiary_acct, nft_id);
        advance_time(framework, 31 * SECONDS_PER_DAY);
        escrow::claim_all(beneficiary_acct, nft_id);

        // Deregister
        escrow::deregister_trader(beneficiary_acct, nft_id);

        // Count decremented via remove_heartbeat
        assert!(pool_config::get_live_nft_count() == 0, 10502);
        assert!(pool_config::get_active_heartbeat_count() == 0, 10503);
    }

    // T-HB-12: deregister after reap is no-op for count
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_12_deregister_after_reap(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        // Deposit + heartbeat
        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::heartbeat(trustee);
        assert!(pool_config::get_live_nft_count() == 1, 10601);

        // Simulate reap: advance past timeout, trigger sweep
        // Lower interval first (cross-validation: timeout >= 2 * interval)
        pool_config::update_heartbeat_interval(deployer, 2);
        pool_config::update_heartbeat_timeout(deployer, 5);
        advance_blocks(framework, 121); // advance past 5 batches (5 * 20 = 100 blocks + margin)
        pool_config::auto_adjust_pools();

        // Node should be reaped
        assert!(pool_config::get_live_nft_count() == 0, 10602);
        assert!(pool_config::get_active_heartbeat_count() == 0, 10603);

        // Drain escrow so we can deregister
        escrow::start_holding_period(beneficiary_acct, nft_id);
        advance_time(framework, 31 * SECONDS_PER_DAY);
        escrow::claim_all(beneficiary_acct, nft_id);

        // Deregister -- remove_heartbeat is no-op (already reaped)
        escrow::deregister_trader(beneficiary_acct, nft_id);

        // Count still 0, no double decrement
        assert!(pool_config::get_live_nft_count() == 0, 10604);
    }

    // T-HB-08: sweep expires dead heartbeats
    // T-HB-09: sweep decrements live_nft_count
    // T-HB-10: sweep emits HeartbeatExpired event
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_08_09_sweep_reaps(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        // Deposit + heartbeat
        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::heartbeat(trustee);
        assert!(pool_config::get_live_nft_count() == 1, 10701);
        assert!(pool_config::is_heartbeat_alive(nft_id) == true, 10702);

        // Set short timeout for test (must satisfy 2x interval)
        pool_config::update_heartbeat_interval(deployer, 2);
        pool_config::update_heartbeat_timeout(deployer, 5);

        // Advance past timeout
        advance_blocks(framework, 121);

        // Sweep via auto_adjust_pools
        pool_config::auto_adjust_pools();

        // Reaped
        assert!(pool_config::get_live_nft_count() == 0, 10703);
        assert!(pool_config::get_active_heartbeat_count() == 0, 10704);
        assert!(pool_config::is_heartbeat_alive(nft_id) == false, 10705);
    }

    // T-HB-18: re-animation -- reaped node deposits + heartbeats, re-added
    // T-HB-19: re-animation increments live_nft_count
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_18_19_reanimation(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        // Deposit + heartbeat
        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::heartbeat(trustee);
        assert!(pool_config::get_live_nft_count() == 1, 10801);

        // Get reaped
        pool_config::update_heartbeat_interval(deployer, 2);
        pool_config::update_heartbeat_timeout(deployer, 5);
        advance_blocks(framework, 121);
        pool_config::auto_adjust_pools();
        assert!(pool_config::get_live_nft_count() == 0, 10802);

        // Re-animate: escrow still has tokens (wasn't drained), send heartbeat
        escrow::heartbeat(trustee);

        // Back alive
        assert!(pool_config::get_live_nft_count() == 1, 10803);
        assert!(pool_config::get_active_heartbeat_count() == 1, 10804);
        assert!(pool_config::is_heartbeat_alive(nft_id) == true, 10805);
    }

    // T-HB-20: re-animation with zero escrow fails
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure] // E_INSUFFICIENT_ESCROW
    fun test_hb_20_reanimate_no_escrow(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        // Deposit + heartbeat
        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::heartbeat(trustee);

        // Get reaped
        pool_config::update_heartbeat_interval(deployer, 2);
        pool_config::update_heartbeat_timeout(deployer, 5);
        advance_blocks(framework, 121);
        pool_config::auto_adjust_pools();

        // Drain escrow via claim_all
        escrow::start_holding_period(beneficiary_acct, nft_id);
        advance_time(framework, 31 * SECONDS_PER_DAY);
        escrow::claim_all(beneficiary_acct, nft_id);

        // Try heartbeat with zero escrow -- should fail
        escrow::heartbeat(trustee);
    }

    // T-HB-28: invariant -- live_nft_count == active_heartbeat_count
    #[test(framework = @0x1, deployer = @deadmkt,
           trustee1 = @0xBEEF, trustee2 = @0xDEAD,
           beneficiary_acct = @0xCAFE)]
    fun test_hb_28_invariant(
        framework: &signer, deployer: &signer,
        trustee1: &signer, trustee2: &signer,
        beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);

        // Mint two NFTs
        let nft_id1 = mint_nft_pair(trustee1, beneficiary_addr, 0xAA);
        let nft_id2 = mint_nft_pair(trustee2, beneficiary_addr, 0xBB);

        // Register both
        escrow::register_trader(trustee1, nft_id1, 30, true);
        escrow::register_trader(trustee2, nft_id2, 30, true);

        // Invariant holds: both 0
        assert!(pool_config::get_live_nft_count() == pool_config::get_active_heartbeat_count(), 10901);
        assert!(pool_config::get_live_nft_count() == 0, 10902);

        // Deposit + heartbeat first
        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee1), FA_AMOUNT);
        escrow::deposit(trustee1, token_addr, FA_AMOUNT);
        escrow::heartbeat(trustee1);

        // Invariant holds: both 1
        assert!(pool_config::get_live_nft_count() == pool_config::get_active_heartbeat_count(), 10903);
        assert!(pool_config::get_live_nft_count() == 1, 10904);

        // Deposit + heartbeat second
        mint_fa_to(signer::address_of(trustee2), FA_AMOUNT);
        escrow::deposit(trustee2, token_addr, FA_AMOUNT);
        escrow::heartbeat(trustee2);

        // Invariant holds: both 2
        assert!(pool_config::get_live_nft_count() == pool_config::get_active_heartbeat_count(), 10905);
        assert!(pool_config::get_live_nft_count() == 2, 10906);
    }

    // T-HB-16/18: sweep_cursor wraps and partial sweep respects batch_size
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_hb_16_18_sweep_cursor(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        setup_full(framework, deployer);
        let nft_id = mint_nft_pair(trustee, beneficiary_addr, 0xAA);
        escrow::register_trader(trustee, nft_id, 30, true);

        let token_addr = get_test_token_addr();
        mint_fa_to(signer::address_of(trustee), FA_AMOUNT);
        escrow::deposit(trustee, token_addr, FA_AMOUNT);
        escrow::heartbeat(trustee);

        // Set sweep_batch_size to 1 so we can observe cursor advancing
        pool_config::update_sweep_batch_size(deployer, 1);

        // Run sweep -- should check 1 entry, advance cursor
        pool_config::auto_adjust_pools();
        let cursor_after = pool_config::get_sweep_cursor();

        // With 1 alive entry and batch_size 1, cursor should advance past it
        // (or wrap to 0 if only 1 entry and it's alive)
        assert!(pool_config::get_active_heartbeat_count() == 1, 11001);
        // Cursor should be 1 (past the single entry) or 0 (wrapped)
        assert!(cursor_after <= 1, 11002);
    }

    // ================================================================
    // T67: withdraw_triples_to_wallet -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t67_withdraw_triples_happy(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestTripleMintRefs {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let trustee_addr = signer::address_of(trustee);
        let deposit_amount: u64 = 10000000; // 100.00000 (5 decimals)
        let nft_id = setup_registered_triple_trader(
            framework, deployer, trustee, beneficiary_addr, deposit_amount,
        );
        let (addr_a, addr_b, addr_c) = get_triple_addrs();

        // Verify escrow balances
        assert!(escrow::get_balance(nft_id, addr_a) == deposit_amount, 67001);
        assert!(escrow::get_balance(nft_id, addr_b) == deposit_amount, 67002);
        assert!(escrow::get_balance(nft_id, addr_c) == deposit_amount, 67003);

        // Withdraw half from each
        let withdraw_amount = deposit_amount / 2;
        escrow::withdraw_triples_to_wallet(trustee, nft_id, withdraw_amount);

        // Escrow balances decreased equally
        assert!(escrow::get_balance(nft_id, addr_a) == deposit_amount - withdraw_amount, 67004);
        assert!(escrow::get_balance(nft_id, addr_b) == deposit_amount - withdraw_amount, 67005);
        assert!(escrow::get_balance(nft_id, addr_c) == deposit_amount - withdraw_amount, 67006);

        // Trustee wallet received tokens
        let meta_a = object::address_to_object<fungible_asset::Metadata>(addr_a);
        let meta_b = object::address_to_object<fungible_asset::Metadata>(addr_b);
        let meta_c = object::address_to_object<fungible_asset::Metadata>(addr_c);
        assert!(primary_fungible_store::balance(trustee_addr, meta_a) == withdraw_amount, 67007);
        assert!(primary_fungible_store::balance(trustee_addr, meta_b) == withdraw_amount, 67008);
        assert!(primary_fungible_store::balance(trustee_addr, meta_c) == withdraw_amount, 67009);
    }

    // ================================================================
    // T68: withdraw_triples_to_wallet -- exact full balance
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    fun test_t68_withdraw_triples_full_balance(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestTripleMintRefs {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let deposit_amount: u64 = 5000000;
        let nft_id = setup_registered_triple_trader(
            framework, deployer, trustee, beneficiary_addr, deposit_amount,
        );
        let (addr_a, addr_b, addr_c) = get_triple_addrs();

        // Withdraw entire balance
        escrow::withdraw_triples_to_wallet(trustee, nft_id, deposit_amount);

        assert!(escrow::get_balance(nft_id, addr_a) == 0, 68001);
        assert!(escrow::get_balance(nft_id, addr_b) == 0, 68002);
        assert!(escrow::get_balance(nft_id, addr_c) == 0, 68003);
    }

    // ================================================================
    // T69: withdraw_triples_to_wallet -- insufficient balance (one token short)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 196631, location = deadmkt::escrow)]
    fun test_t69_withdraw_triples_insufficient(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestTripleMintRefs {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let deposit_amount: u64 = 5000000;
        let nft_id = setup_registered_triple_trader(
            framework, deployer, trustee, beneficiary_addr, deposit_amount,
        );

        // Try to withdraw more than deposited -- E_INSUFFICIENT_TRIPLE_BALANCE
        escrow::withdraw_triples_to_wallet(trustee, nft_id, deposit_amount + 1);
    }

    // ================================================================
    // T70: withdraw_triples_to_wallet -- zero amount
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 65545, location = deadmkt::escrow)]
    fun test_t70_withdraw_triples_zero(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestTripleMintRefs {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_triple_trader(
            framework, deployer, trustee, beneficiary_addr, 5000000,
        );

        // Zero amount -- E_ZERO_AMOUNT
        escrow::withdraw_triples_to_wallet(trustee, nft_id, 0);
    }

    // ================================================================
    // T71: withdraw_triples_to_wallet -- not trustee
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, rando = @0xDEAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::escrow)]
    fun test_t71_withdraw_triples_not_trustee(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
        rando: &signer,
    ) acquires TestMintCap, TestTripleMintRefs {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_triple_trader(
            framework, deployer, trustee, beneficiary_addr, 5000000,
        );
        account::create_account_for_test(signer::address_of(rando));

        // Rando tries to withdraw -- E_NOT_TRUSTEE
        escrow::withdraw_triples_to_wallet(rando, nft_id, 1000);
    }

    // ================================================================
    // T72: withdraw_triples_to_wallet -- not registered
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, trustee2 = @0xFACE)]
    #[expected_failure(abort_code = 393220, location = deadmkt::escrow)]
    fun test_t72_withdraw_triples_not_registered(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
        trustee2: &signer,
    ) acquires TestMintCap, TestTripleMintRefs {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let _nft_id = setup_registered_triple_trader(
            framework, deployer, trustee, beneficiary_addr, 5000000,
        );

        // trustee2 has an NFT but is not registered with escrow
        let nft_id2 = mint_nft_pair(trustee2, beneficiary_addr, 0xCC);

        // Not registered -- E_NOT_REGISTERED
        escrow::withdraw_triples_to_wallet(trustee2, nft_id2, 1000);
    }

    // ================================================================
    // T73: withdraw_triples_to_wallet -- wrong nft_id
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE)]
    #[expected_failure(abort_code = 65538, location = deadmkt::escrow)]
    fun test_t73_withdraw_triples_wrong_nft(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
    ) acquires TestMintCap, TestTripleMintRefs {
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        let nft_id = setup_registered_triple_trader(
            framework, deployer, trustee, beneficiary_addr, 5000000,
        );

        // Wrong nft_id -- E_NFT_MISMATCH
        escrow::withdraw_triples_to_wallet(trustee, nft_id + 99, 1000);
    }
}
