// settlement.move -- Unit Tests
//
// Tests match the formal specification in settlement.spec.move.
// Covers admin functions, market management, view functions,
// settle_match, and report_commit_violation.
//
// Ed25519 fixtures generated offline with deterministic keypairs:
//   key1 = SigningKey(0xAA * 32) -> pubkey1 (buyer / accused)
//   key2 = SigningKey(0xBB * 32) -> pubkey2 (seller)
//
// Run with: `aptos move test --filter settlement_tests`
#[test_only]
module deadmkt::settlement_tests {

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

    use deadmkt::pool_config;
    use deadmkt::settlement;
    use deadmkt::nft;
    use deadmkt::escrow;
    use deadmkt::ops_treasury;

    // ================================================================
    // Test-only resources
    // ================================================================

    struct TestMintCap has key {
        mint_cap: coin::MintCapability<SupraCoin>,
    }

    struct TestFAMintRef has key {
        base_mint_ref: fungible_asset::MintRef,
        base_metadata_addr: address,
        quote_mint_ref: fungible_asset::MintRef,
        quote_metadata_addr: address,
    }

    // ================================================================
    // Constants
    // ================================================================

    const DEFAULT_BOND: u64 = 1000000000000; // 10_000 SUPRA

    // ================================================================
    // Test helpers
    // ================================================================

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

        pool_config::init_for_test(deployer);
        settlement::init_for_test(deployer);
    }

    /// Full setup with all modules + FA tokens for settle_match tests.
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

        // Modules
        pool_config::init_for_test(deployer);
        ops_treasury::init_for_test(deployer);
        nft::init_for_test(deployer);
        escrow::init_for_test(deployer);
        settlement::init_for_test(deployer);

        // Create base (BTC) + quote (USDC) FA tokens
        create_test_fa_tokens(deployer);
    }

    fun create_test_fa_tokens(deployer: &signer) {
        // Base token (BTC-like)
        let base_ref = object::create_named_object(deployer, b"test_btc");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &base_ref, option::none(),
            string::utf8(b"Test BTC"), string::utf8(b"BTC"), 8,
            string::utf8(b""), string::utf8(b""),
        );
        let base_mint = fungible_asset::generate_mint_ref(&base_ref);
        let base_addr = object::address_from_constructor_ref(&base_ref);

        // Quote token (USDC-like)
        let quote_ref = object::create_named_object(deployer, b"test_usdc");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &quote_ref, option::none(),
            string::utf8(b"Test USDC"), string::utf8(b"USDC"), 8,
            string::utf8(b""), string::utf8(b""),
        );
        let quote_mint = fungible_asset::generate_mint_ref(&quote_ref);
        let quote_addr = object::address_from_constructor_ref(&quote_ref);

        move_to(deployer, TestFAMintRef {
            base_mint_ref: base_mint,
            base_metadata_addr: base_addr,
            quote_mint_ref: quote_mint,
            quote_metadata_addr: quote_addr,
        });
    }

    fun get_base_addr(): address acquires TestFAMintRef {
        borrow_global<TestFAMintRef>(@deadmkt).base_metadata_addr
    }

    fun get_quote_addr(): address acquires TestFAMintRef {
        borrow_global<TestFAMintRef>(@deadmkt).quote_metadata_addr
    }

    fun mint_base_to(addr: address, amount: u64) acquires TestFAMintRef {
        let ref = borrow_global<TestFAMintRef>(@deadmkt);
        let fa = fungible_asset::mint(&ref.base_mint_ref, amount);
        primary_fungible_store::deposit(addr, fa);
    }

    fun mint_quote_to(addr: address, amount: u64) acquires TestFAMintRef {
        let ref = borrow_global<TestFAMintRef>(@deadmkt);
        let fa = fungible_asset::mint(&ref.quote_mint_ref, amount);
        primary_fungible_store::deposit(addr, fa);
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

    fun advance_blocks(_framework: &signer, n: u64) {
        let vm = account::create_signer_for_test(@0x0);
        let i = 0;
        while (i < n) {
            block::emit_writeset_block_event(&vm, @0x0);
            i = i + 1;
        };
    }

    // ================================================================
    // Ed25519 fixture pubkeys (deterministic: seed 0xAA*32 and 0xBB*32)
    // ================================================================

    fun pubkey1(): vector<u8> {
        x"e734ea6c2b6257de72355e472aa05a4c487e6b463c029ed306df2f01b5636b58"
    }

    fun pubkey2(): vector<u8> {
        x"7d59c5623dd40a74aa4d5a32ac645d3b3f95daeae4c22be25476dd6a486f7382"
    }

    // ================================================================
    // T1: Init values
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t1_init_values(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        assert!(settlement::get_total_trade_count() == 0, 100);
        assert!(settlement::is_paused() == false, 101);

        let symbols = settlement::get_all_market_symbols();
        assert!(vector::length(&symbols) == 0, 102);
    }

    // ================================================================
    // T2: Add market pair -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t2_add_market_pair(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        let symbol = b"BTC-USDC";
        settlement::add_market_pair(deployer, symbol, @0x111, @0x222, 1000);

        let symbols = settlement::get_all_market_symbols();
        assert!(vector::length(&symbols) == 1, 200);

        let market = settlement::get_market_pair(b"BTC-USDC");
        // MarketPair has copy+drop, so we can inspect fields via module's view
        // Just verify it doesn't abort = market exists
        let _ = market;
    }

    // ================================================================
    // T3: Add market pair -- duplicate
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 524313, location = deadmkt::settlement)]
    fun test_t3_add_market_duplicate(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000); // E_MARKET_EXISTS
    }

    // ================================================================
    // T4: Add market pair -- not admin
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::settlement)]
    fun test_t4_add_market_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        settlement::add_market_pair(rando, b"BTC-USDC", @0x111, @0x222, 1000); // E_NOT_ADMIN
    }

    // ================================================================
    // T5: Add market pair -- min_quantity = 0
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65562, location = deadmkt::settlement)]
    fun test_t5_add_market_zero_min(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 0); // E_INVALID_MIN_QUANTITY
    }

    // ================================================================
    // T6: Multiple market pairs
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t6_multiple_markets(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::add_market_pair(deployer, b"ETH-USDC", @0x333, @0x222, 500);
        settlement::add_market_pair(deployer, b"SOL-USDC", @0x444, @0x222, 100);

        let symbols = settlement::get_all_market_symbols();
        assert!(vector::length(&symbols) == 3, 600);
    }

    // ================================================================
    // T7: Deactivate market
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t7_deactivate_market(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::deactivate_market(deployer, b"BTC-USDC");

        // Market still in list but inactive (verify via reactivate succeeding)
        settlement::reactivate_market(deployer, b"BTC-USDC");
    }

    // ================================================================
    // T8: Deactivate -- not admin
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::settlement)]
    fun test_t8_deactivate_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::deactivate_market(rando, b"BTC-USDC"); // E_NOT_ADMIN
    }

    // ================================================================
    // T9: Deactivate -- market not found
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 393232, location = deadmkt::settlement)]
    fun test_t9_deactivate_not_found(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::deactivate_market(deployer, b"FAKE-USD"); // E_MARKET_NOT_FOUND
    }

    // ================================================================
    // T10: Reactivate -- not admin
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::settlement)]
    fun test_t10_reactivate_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::deactivate_market(deployer, b"BTC-USDC");
        settlement::reactivate_market(rando, b"BTC-USDC"); // E_NOT_ADMIN
    }

    // ================================================================
    // T11: Reactivate -- already active
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 196635, location = deadmkt::settlement)]
    fun test_t11_reactivate_already_active(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::reactivate_market(deployer, b"BTC-USDC"); // E_MARKET_ALREADY_ACTIVE
    }

    // ================================================================
    // T12: Reactivate -- not found
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 393232, location = deadmkt::settlement)]
    fun test_t12_reactivate_not_found(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::reactivate_market(deployer, b"FAKE-USD"); // E_MARKET_NOT_FOUND
    }

    // ================================================================
    // T13: Pause -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t13_pause(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        assert!(settlement::is_paused() == false, 1300);
        settlement::pause(deployer);
        assert!(settlement::is_paused() == true, 1301);
    }

    // ================================================================
    // T14: Unpause -- happy path
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t14_unpause(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        settlement::pause(deployer);
        assert!(settlement::is_paused() == true, 1400);

        settlement::unpause(deployer);
        assert!(settlement::is_paused() == false, 1401);
    }

    // ================================================================
    // T15: Pause -- not admin
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::settlement)]
    fun test_t15_pause_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        settlement::pause(rando); // E_NOT_ADMIN
    }

    // ================================================================
    // T16: Unpause -- not admin
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::settlement)]
    fun test_t16_unpause_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        settlement::pause(deployer);
        settlement::unpause(rando); // E_NOT_ADMIN
    }

    // ================================================================
    // T17: is_match_settled -- false for random hash
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t17_is_match_settled_false(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        let random_hash = b"0000000000000000000000000000000000000000000000000000000000000000";
        assert!(settlement::is_match_settled(random_hash) == false, 1700);
    }

    // ================================================================
    // T18: get_trade -- aborts on nonexistent trade_id
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure]
    fun test_t18_get_trade_nonexistent(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        let _trade = settlement::get_trade(b"nonexistent_trade_id"); // table::borrow fails
    }

    // ================================================================
    // T19: get_market_pair -- aborts on nonexistent symbol
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure]
    fun test_t19_get_market_pair_nonexistent(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        let _market = settlement::get_market_pair(b"FAKE-PAIR"); // table::borrow fails
    }

    // ================================================================
    // T20: get_order_fills -- returns (0, 0) for unknown order hash
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t20_get_order_fills_unknown(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        let (original, filled) = settlement::get_order_fills(b"unknown_hash");
        assert!(original == 0, 2000);
        assert!(filled == 0, 2001);
    }

    // ================================================================
    // T21: Deactivate then add same symbol -- still fails (exists in table)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 524313, location = deadmkt::settlement)]
    fun test_t21_deactivate_then_readd(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::deactivate_market(deployer, b"BTC-USDC");
        // Can't re-add -- entry still in table (deactivated, not removed)
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 2000); // E_MARKET_EXISTS
    }

    // ================================================================
    // T22: Pause then check batch anchoring
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t22_pause_batch_anchor(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Advance some blocks so batch > 0
        advance_blocks(framework, 21); // batch = (21-1)/20 = 1

        settlement::pause(deployer);
        assert!(settlement::is_paused() == true, 2200);

        // Unpause and verify
        settlement::unpause(deployer);
        assert!(settlement::is_paused() == false, 2201);
    }

    // ================================================================
    // T23: Total trade count stays 0 without settlements
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t23_trade_count_no_settlements(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::pause(deployer);
        settlement::unpause(deployer);

        // No settle_match calls -> count stays 0
        assert!(settlement::get_total_trade_count() == 0, 2300);
    }

    // ================================================================
    // NOTE: settle_match integration tests
    //
    // settle_match requires Ed25519 signatures which cannot be generated
    // in Move unit tests (the framework only has verify, not sign).
    //
    // To fully test the 9-step settlement pipeline:
    // 1. Generate Ed25519 keypair (Rust: ed25519-dalek)
    // 2. Mint NFT pair with the public key
    // 3. Register trader in escrow
    // 4. Deposit FA tokens
    // 5. Add market pair
    // 6. BCS-encode Order struct (MUST match field order in settlement.move)
    // 7. Ed25519-sign the encoded bytes
    // 8. Call settle_match with signatures
    // 9. Verify: escrow balances changed, trade_count incremented,
    //    is_match_settled returns true, get_trade returns record
    //
    // This requires a Rust harness using supra_framework::ed25519_dalek
    // or an equivalent off-chain signing approach.
    // ================================================================

    // ================================================================
    // Additional negative tests
    // ================================================================

    // Deactivate already-inactive market
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 196625, location = deadmkt::settlement)]
    fun test_deactivate_already_inactive(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::deactivate_market(deployer, b"BTC-USDC");
        settlement::deactivate_market(deployer, b"BTC-USDC"); // E_MARKET_NOT_ACTIVE
    }

    // ================================================================
    // update_min_quantity
    // ================================================================

    // TK-71: happy path -- admin updates min_quantity
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_update_min_quantity_happy(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        assert!(settlement::get_min_quantity(b"BTC-USDC") == 1000, 7100);

        settlement::update_min_quantity(deployer, b"BTC-USDC", 5000);
        assert!(settlement::get_min_quantity(b"BTC-USDC") == 5000, 7101);
    }

    // TK-72: not admin
    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::settlement)]
    fun test_update_min_quantity_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::update_min_quantity(rando, b"BTC-USDC", 5000); // E_NOT_ADMIN
    }

    // TK-73: market not found
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 393232, location = deadmkt::settlement)]
    fun test_update_min_quantity_not_found(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::update_min_quantity(deployer, b"NOPE", 5000); // E_MARKET_NOT_FOUND
    }

    // TK-74: min_quantity cannot be zero
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65562, location = deadmkt::settlement)]
    fun test_update_min_quantity_zero(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        settlement::add_market_pair(deployer, b"BTC-USDC", @0x111, @0x222, 1000);
        settlement::update_min_quantity(deployer, b"BTC-USDC", 0); // E_INVALID_MIN_QUANTITY
    }

    // ================================================================
    // R50: unblock_nft
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_unblock_nft_happy(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Block nft_id=42 with enforcement far in future
        pool_config::block_nft_for_test(42, @0xDEAD, 9999);
        assert!(pool_config::is_blocked(42) == true, 6000);

        // Admin unblocks
        settlement::unblock_nft(deployer, 42);
        assert!(pool_config::is_blocked(42) == false, 6001);
    }

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::settlement)] // E_NOT_ADMIN = 1, permission_denied
    fun test_unblock_nft_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        pool_config::block_nft_for_test(42, @0xDEAD, 9999);

        // Non-admin tries to unblock -- should abort E_NOT_ADMIN
        settlement::unblock_nft(rando, 42);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 393252, location = deadmkt::settlement)] // E_NOT_BLOCKED = 36, not_found
    fun test_unblock_nft_not_blocked(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Try to unblock an NFT that isn't blocked -- should abort E_NOT_BLOCKED
        settlement::unblock_nft(deployer, 42);
    }

    // ================================================================
    // R50: report_commit_violation
    //
    // Ed25519 fixtures: key1 pubkey signs commit hashes for batch_id=0, pool_id=0.
    // 4 hashes > commits_per_batch (3) satisfies threshold.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, reporter = @0xFACE)]
    fun test_report_commit_violation_happy(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
        reporter: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        let trustee_addr = signer::address_of(trustee);
        let beneficiary_addr = signer::address_of(beneficiary_acct);
        fund_supra(trustee_addr, DEFAULT_BOND);
        fund_supra(beneficiary_addr, 0);
        fund_supra(signer::address_of(reporter), 0);

        // Mint NFT with known pubkey (nft_id = 1)
        nft::mint_trustee_nft(trustee, pubkey1(), signer::address_of(trustee));
        let (_, accused_nft_id) = nft::get_trustee_nft_id(trustee_addr);
        assert!(accused_nft_id == 1, 7000);

        // Build 4 commit hashes and signatures
        let hashes = vector::empty<vector<u8>>();
        let sigs = vector::empty<vector<u8>>();

        vector::push_back(&mut hashes, x"0101010101010101010101010101010101010101010101010101010101010101");
        vector::push_back(&mut sigs,   x"dfb446ac2cef473730329fe0c4a3b060fdcf713a2a4dd454e9cc73029fc6f7d22469444d6daa57c45c62df3ef427c413c05cfd72e8173dab1fc597e6d0b9790e");

        vector::push_back(&mut hashes, x"0202020202020202020202020202020202020202020202020202020202020202");
        vector::push_back(&mut sigs,   x"301c0cf224b27be14d5e34fdbce84237b9b107307dacac17e6ac3ea2ff3161a6cd43dfcb17eb000f559b24e2e4f5fecd90955fe0b75d7a9be248234ebc509e0d");

        vector::push_back(&mut hashes, x"0303030303030303030303030303030303030303030303030303030303030303");
        vector::push_back(&mut sigs,   x"283b8a5150e0cc69e50445decd696ad9f48f56fb0b8a0758a203a92edae59a3e33e5b4e0b129606dcc1b96cbbb967d4b0dae289e719d4fba6f1ac5c46336440c");

        vector::push_back(&mut hashes, x"0404040404040404040404040404040404040404040404040404040404040404");
        vector::push_back(&mut sigs,   x"8e114ffd8ac07d7efc6ce3524c2655b4c49fc188705d1c5785000f402b18e2a33b9e759874393f4a2433277441236198455ebfb0415c06f7c1bf67ec87024d09");

        assert!(pool_config::is_blocked(accused_nft_id) == false, 7001);

        settlement::report_commit_violation(
            reporter,
            accused_nft_id,
            0,  // batch_id
            0,  // pool_id
            hashes,
            sigs,
        );

        assert!(pool_config::is_blocked(accused_nft_id) == true, 7002);
    }

    #[test(framework = @0x1, deployer = @deadmkt, reporter = @0xFACE)]
    #[expected_failure(abort_code = 65565, location = deadmkt::settlement)] // E_LENGTH_MISMATCH = 29, invalid_argument
    fun test_report_violation_length_mismatch(
        framework: &signer, deployer: &signer, reporter: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        fund_supra(signer::address_of(reporter), 0);

        // 2 hashes but 1 sig
        let hashes = vector::empty<vector<u8>>();
        let sigs = vector::empty<vector<u8>>();
        vector::push_back(&mut hashes, x"0101010101010101010101010101010101010101010101010101010101010101");
        vector::push_back(&mut hashes, x"0202020202020202020202020202020202020202020202020202020202020202");
        vector::push_back(&mut sigs,   x"dfb446ac2cef473730329fe0c4a3b060fdcf713a2a4dd454e9cc73029fc6f7d22469444d6daa57c45c62df3ef427c413c05cfd72e8173dab1fc597e6d0b9790e");

        settlement::report_commit_violation(reporter, 1, 0, 0, hashes, sigs);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, reporter = @0xFACE)]
    #[expected_failure(abort_code = 65566, location = deadmkt::settlement)] // E_INSUFFICIENT_EVIDENCE = 30, invalid_argument
    fun test_report_violation_insufficient_evidence(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
        reporter: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        fund_supra(signer::address_of(trustee), DEFAULT_BOND);
        fund_supra(signer::address_of(beneficiary_acct), 0);
        fund_supra(signer::address_of(reporter), 0);
        nft::mint_trustee_nft(trustee, pubkey1(), signer::address_of(trustee));

        // Only 3 hashes -- not > commits_per_batch (3), must be strictly greater
        let hashes = vector::empty<vector<u8>>();
        let sigs = vector::empty<vector<u8>>();
        vector::push_back(&mut hashes, x"0101010101010101010101010101010101010101010101010101010101010101");
        vector::push_back(&mut sigs,   x"dfb446ac2cef473730329fe0c4a3b060fdcf713a2a4dd454e9cc73029fc6f7d22469444d6daa57c45c62df3ef427c413c05cfd72e8173dab1fc597e6d0b9790e");
        vector::push_back(&mut hashes, x"0202020202020202020202020202020202020202020202020202020202020202");
        vector::push_back(&mut sigs,   x"301c0cf224b27be14d5e34fdbce84237b9b107307dacac17e6ac3ea2ff3161a6cd43dfcb17eb000f559b24e2e4f5fecd90955fe0b75d7a9be248234ebc509e0d");
        vector::push_back(&mut hashes, x"0303030303030303030303030303030303030303030303030303030303030303");
        vector::push_back(&mut sigs,   x"283b8a5150e0cc69e50445decd696ad9f48f56fb0b8a0758a203a92edae59a3e33e5b4e0b129606dcc1b96cbbb967d4b0dae289e719d4fba6f1ac5c46336440c");

        settlement::report_commit_violation(reporter, 1, 0, 0, hashes, sigs);
    }

    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, reporter = @0xFACE)]
    #[expected_failure(abort_code = 524321, location = deadmkt::settlement)] // E_ALREADY_BLOCKED = 33, already_exists
    fun test_report_violation_already_blocked(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
        reporter: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        fund_supra(signer::address_of(trustee), DEFAULT_BOND);
        fund_supra(signer::address_of(beneficiary_acct), 0);
        fund_supra(signer::address_of(reporter), 0);
        nft::mint_trustee_nft(trustee, pubkey1(), signer::address_of(trustee));

        // Block the NFT first
        pool_config::block_nft_for_test(1, @0xDEAD, 9999);

        let hashes = vector::empty<vector<u8>>();
        let sigs = vector::empty<vector<u8>>();
        vector::push_back(&mut hashes, x"0101010101010101010101010101010101010101010101010101010101010101");
        vector::push_back(&mut sigs,   x"dfb446ac2cef473730329fe0c4a3b060fdcf713a2a4dd454e9cc73029fc6f7d22469444d6daa57c45c62df3ef427c413c05cfd72e8173dab1fc597e6d0b9790e");
        vector::push_back(&mut hashes, x"0202020202020202020202020202020202020202020202020202020202020202");
        vector::push_back(&mut sigs,   x"301c0cf224b27be14d5e34fdbce84237b9b107307dacac17e6ac3ea2ff3161a6cd43dfcb17eb000f559b24e2e4f5fecd90955fe0b75d7a9be248234ebc509e0d");
        vector::push_back(&mut hashes, x"0303030303030303030303030303030303030303030303030303030303030303");
        vector::push_back(&mut sigs,   x"283b8a5150e0cc69e50445decd696ad9f48f56fb0b8a0758a203a92edae59a3e33e5b4e0b129606dcc1b96cbbb967d4b0dae289e719d4fba6f1ac5c46336440c");
        vector::push_back(&mut hashes, x"0404040404040404040404040404040404040404040404040404040404040404");
        vector::push_back(&mut sigs,   x"8e114ffd8ac07d7efc6ce3524c2655b4c49fc188705d1c5785000f402b18e2a33b9e759874393f4a2433277441236198455ebfb0415c06f7c1bf67ec87024d09");

        settlement::report_commit_violation(reporter, 1, 0, 0, hashes, sigs);
    }

    /// The key1 commit-violation fixture: 4 hashes/sigs for batch_id=0,
    /// pool_id=0 (> commits_per_batch=3). Shared by the H2 report-window
    /// boundary tests.
    fun fixture_commit_evidence(): (vector<vector<u8>>, vector<vector<u8>>) {
        let hashes = vector::empty<vector<u8>>();
        let sigs = vector::empty<vector<u8>>();
        vector::push_back(&mut hashes, x"0101010101010101010101010101010101010101010101010101010101010101");
        vector::push_back(&mut sigs,   x"dfb446ac2cef473730329fe0c4a3b060fdcf713a2a4dd454e9cc73029fc6f7d22469444d6daa57c45c62df3ef427c413c05cfd72e8173dab1fc597e6d0b9790e");
        vector::push_back(&mut hashes, x"0202020202020202020202020202020202020202020202020202020202020202");
        vector::push_back(&mut sigs,   x"301c0cf224b27be14d5e34fdbce84237b9b107307dacac17e6ac3ea2ff3161a6cd43dfcb17eb000f559b24e2e4f5fecd90955fe0b75d7a9be248234ebc509e0d");
        vector::push_back(&mut hashes, x"0303030303030303030303030303030303030303030303030303030303030303");
        vector::push_back(&mut sigs,   x"283b8a5150e0cc69e50445decd696ad9f48f56fb0b8a0758a203a92edae59a3e33e5b4e0b129606dcc1b96cbbb967d4b0dae289e719d4fba6f1ac5c46336440c");
        vector::push_back(&mut hashes, x"0404040404040404040404040404040404040404040404040404040404040404");
        vector::push_back(&mut sigs,   x"8e114ffd8ac07d7efc6ce3524c2655b4c49fc188705d1c5785000f402b18e2a33b9e759874393f4a2433277441236198455ebfb0415c06f7c1bf67ec87024d09");
        (hashes, sigs)
    }

    // H2: the report-age bound now reads REPORT_WINDOW_BATCHES (the ONE
    // constant shared with the exits quiet gate), no longer
    // settlement_max_age. W3 partition, report side: at current ==
    // batch_id + K the report is REJECTED... see the boundary-accept test
    // below for the K case. exits_tests carries the matching burn-side pair
    // (burn aborts at stamp + K, proceeds at stamp + K + 1).
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, reporter = @0xFACE)]
    #[expected_failure(abort_code = 196645, location = deadmkt::settlement)] // E_REPORT_TOO_OLD = 37, invalid_state
    fun test_report_violation_stale_batch(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
        reporter: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        fund_supra(signer::address_of(trustee), DEFAULT_BOND);
        fund_supra(signer::address_of(beneficiary_acct), 0);
        fund_supra(signer::address_of(reporter), 0);
        nft::mint_trustee_nft(trustee, pubkey1(), signer::address_of(trustee));

        // Jump to batch K+1: evidence for batch_id=0 is one batch past the
        // report window (INCLUSIVE-ABORT: at exactly K it is still accepted).
        let report_window = pool_config::get_report_window_batches();
        pool_config::set_batch_id_for_test(report_window + 1);

        let (hashes, sigs) = fixture_commit_evidence();
        settlement::report_commit_violation(reporter, 1, 0, 0, hashes, sigs);
    }

    // H2 / W3 partition, report side at the boundary: at current == batch_id
    // + K the report is still ACCEPTED (and, per the exits_tests pair, a
    // burn by the accused at that same batch still aborts E_NOT_QUIET).
    #[test(framework = @0x1, deployer = @deadmkt, trustee = @0xBEEF, beneficiary_acct = @0xCAFE, reporter = @0xFACE)]
    fun test_report_accepted_at_window_boundary(
        framework: &signer, deployer: &signer,
        trustee: &signer, beneficiary_acct: &signer,
        reporter: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        fund_supra(signer::address_of(trustee), DEFAULT_BOND);
        fund_supra(signer::address_of(beneficiary_acct), 0);
        fund_supra(signer::address_of(reporter), 0);
        nft::mint_trustee_nft(trustee, pubkey1(), signer::address_of(trustee));

        // Jump to batch exactly K: evidence for batch_id=0 is at the edge of
        // the window and must still be accepted.
        let report_window = pool_config::get_report_window_batches();
        pool_config::set_batch_id_for_test(report_window);

        let (hashes, sigs) = fixture_commit_evidence();
        settlement::report_commit_violation(reporter, 1, 0, 0, hashes, sigs);

        assert!(pool_config::is_blocked(1), 7100);
    }

    // H7 pinning test: the report-window constant's floor (0 < K). The cap
    // half is calibrated at AOE5-M and pinned in the spec pass (H7).
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_report_window_constant_pin(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        assert!(pool_config::get_report_window_batches() > 0, 7200);
    }

    // ================================================================
    // H1: settlement keyburn (this module has NO transfer machinery --
    // burn_admin is the only way the admin field ever changes)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x50026, location = deadmkt::settlement)] // E_ADMIN_BURNED=38, permission_denied
    fun test_h1_settlement_admin_entry_after_burn_aborts(
        framework: &signer, deployer: &signer,
    ) {
        setup_test(framework, deployer);
        assert!(!settlement::is_admin_burned(), 7300);
        settlement::burn_admin(deployer);
        assert!(settlement::is_admin_burned(), 7301);
        // Any admin entry now aborts E_ADMIN_BURNED -- pause() included,
        // which is why AOE6 gates burns on "both pause states false" first.
        settlement::pause(deployer);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x50026, location = deadmkt::settlement)]
    fun test_h1_settlement_double_burn_aborts(
        framework: &signer, deployer: &signer,
    ) {
        setup_test(framework, deployer);
        settlement::burn_admin(deployer);
        settlement::burn_admin(deployer);
    }

    // ================================================================
    // settle_match
    //
    // Fixtures: buyer=nft_id 1 (pubkey1), seller=nft_id 2 (pubkey2).
    // Order: symbol=BTC-USDC, price=5000000000000, qty=100000000,
    //   batch_id=0, buyer_nonce=x"0001", seller_nonce=x"0002".
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt,
           buyer_trustee = @0xBEEF, buyer_ben = @0xCAFE,
           seller_trustee = @0xDEAD, seller_ben = @0xFACE,
           submitter = @0xABCD)]
    fun test_settle_match_happy(
        framework: &signer, deployer: &signer,
        buyer_trustee: &signer, buyer_ben: &signer,
        seller_trustee: &signer, seller_ben: &signer,
        submitter: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        setup_full(framework, deployer);

        let buyer_trustee_addr = signer::address_of(buyer_trustee);
        let buyer_ben_addr = signer::address_of(buyer_ben);
        let seller_trustee_addr = signer::address_of(seller_trustee);
        let seller_ben_addr = signer::address_of(seller_ben);
        fund_supra(buyer_trustee_addr, DEFAULT_BOND);
        fund_supra(buyer_ben_addr, 0);
        fund_supra(seller_trustee_addr, DEFAULT_BOND);
        fund_supra(seller_ben_addr, 0);
        fund_supra(signer::address_of(submitter), 0);

        // Mint NFT pair 1 (buyer, pubkey1) and pair 2 (seller, pubkey2)
        nft::mint_trustee_nft(buyer_trustee, pubkey1(), signer::address_of(buyer_trustee));
        nft::mint_trustee_nft(seller_trustee, pubkey2(), signer::address_of(seller_trustee));

        let (_, buyer_nft_id) = nft::get_trustee_nft_id(buyer_trustee_addr);
        let (_, seller_nft_id) = nft::get_trustee_nft_id(seller_trustee_addr);
        assert!(buyer_nft_id == 1, 8000);
        assert!(seller_nft_id == 2, 8001);

        // Register both in escrow
        escrow::register_trader(buyer_trustee, buyer_nft_id, 30, true);
        escrow::register_trader(seller_trustee, seller_nft_id, 30, true);

        let base_addr = get_base_addr();
        let quote_addr = get_quote_addr();

        // Deposit: seller gets base tokens (BTC), buyer gets quote tokens (USDC)
        // Settlement: price=50000*10^8, qty=1*10^8
        // quote_amount = qty * price / 10^8 = 10^8 * 5*10^12 / 10^8 = 5*10^12
        mint_base_to(seller_trustee_addr, 100000000);       // 1.0 BTC
        mint_quote_to(buyer_trustee_addr, 5000000000000);    // 50000.0 USDC
        escrow::deposit(seller_trustee, base_addr, 100000000);
        escrow::deposit(buyer_trustee, quote_addr, 5000000000000);

        // Add market pair
        settlement::add_market_pair(deployer, b"BTC-USDC", base_addr, quote_addr, 1);

        // Pre-computed Ed25519 signatures (SIDE_BUY=1, SIDE_SELL=0)
        let buyer_sig  = x"aa0d06b32530024fd2d6c063ef7b064201207e7802041c7698894ebcc470b5e773eee78fcd4435af602dd77c98eebb1c70b6c66edfc0be75126ee0de84f75a06";
        let seller_sig = x"f228ffdca42fd2cb688adc09beb923fad022c0f5e75cf1e8b05982bf1208d39ae70765f349b69bd485330380076e6a3e69d1befdd07f7f9313dc9e936f685a0b";

        settlement::settle_match(
            submitter,
            0,                     // batch_id
            0,                     // pool_id
            // Buyer
            1,                     // buyer_nft_id
            1,                     // buyer_side (BUY=1)
            5000000000000,         // buyer_price
            100000000,             // buyer_quantity
            0,                     // buyer_batch_id
            x"0001",              // buyer_nonce
            buyer_sig,
            // Seller
            2,                     // seller_nft_id
            0,                     // seller_side (SELL=0)
            5000000000000,         // seller_price
            100000000,             // seller_quantity
            0,                     // seller_batch_id
            x"0002",              // seller_nonce
            seller_sig,
            // Match
            b"BTC-USDC",          // symbol
            100000000,             // fill_quantity
        );

        // Verify state after settlement
        assert!(settlement::get_total_trade_count() == 1, 8010);

        // Escrow balances: base moved seller->buyer, quote moved buyer->seller
        assert!(escrow::get_balance(buyer_nft_id, base_addr) == 100000000, 8011);
        assert!(escrow::get_balance(seller_nft_id, base_addr) == 0, 8012);
        assert!(escrow::get_balance(buyer_nft_id, quote_addr) == 0, 8013);
        assert!(escrow::get_balance(seller_nft_id, quote_addr) == 5000000000000, 8014);

        // H2: settle_match stamped the quiet clock for BOTH parties at the
        // settle-time batch, so neither is quiet inside the K window.
        let current_batch = pool_config::get_current_batch_id();
        let (buyer_stamped, buyer_batch) = pool_config::get_last_settled_batch(buyer_nft_id);
        let (seller_stamped, seller_batch) = pool_config::get_last_settled_batch(seller_nft_id);
        assert!(buyer_stamped && buyer_batch == current_batch, 8015);
        assert!(seller_stamped && seller_batch == current_batch, 8016);
        assert!(!pool_config::is_quiet(buyer_nft_id), 8017);
        assert!(!pool_config::is_quiet(seller_nft_id), 8018);
    }

    // Self-trade: buyer_nft_id == seller_nft_id
    #[test(framework = @0x1, deployer = @deadmkt,
           trustee = @0xBEEF, ben = @0xCAFE, submitter = @0xABCD)]
    #[expected_failure(abort_code = 65544, location = deadmkt::settlement)] // E_SELF_TRADE = 8, invalid_argument
    fun test_settle_match_self_trade(
        framework: &signer, deployer: &signer,
        trustee: &signer, ben: &signer, submitter: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        fund_supra(signer::address_of(trustee), DEFAULT_BOND);
        fund_supra(signer::address_of(ben), 0);
        fund_supra(signer::address_of(submitter), 0);
        nft::mint_trustee_nft(trustee, pubkey1(), signer::address_of(trustee));

        settlement::settle_match(
            submitter, 0, 0,
            1, 1, 100, 100, 0, x"01", x"00",   // buyer side=1 (BUY)
            1, 0, 100, 100, 0, x"02", x"00",   // same nft_id, side=0 (SELL)
            b"BTC-USDC", 100,
        );
    }

    // Buyer price < seller price
    #[test(framework = @0x1, deployer = @deadmkt,
           t1 = @0xBEEF, b1 = @0xCAFE,
           t2 = @0xDEAD, b2 = @0xFACE, sub = @0xABCD)]
    #[expected_failure(abort_code = 65545, location = deadmkt::settlement)] // E_BUYER_PRICE_TOO_LOW = 9, invalid_argument
    fun test_settle_match_price_mismatch(
        framework: &signer, deployer: &signer,
        t1: &signer, b1: &signer,
        t2: &signer, b2: &signer, sub: &signer,
    ) acquires TestMintCap {
        setup_full(framework, deployer);
        fund_supra(signer::address_of(t1), DEFAULT_BOND);
        fund_supra(signer::address_of(b1), 0);
        fund_supra(signer::address_of(t2), DEFAULT_BOND);
        fund_supra(signer::address_of(b2), 0);
        fund_supra(signer::address_of(sub), 0);
        nft::mint_trustee_nft(t1, pubkey1(), signer::address_of(t1));
        nft::mint_trustee_nft(t2, pubkey2(), signer::address_of(t2));

        settlement::settle_match(
            sub, 0, 0,
            1, 1, 50, 100, 0, x"01", x"00",    // buyer side=1, price=50
            2, 0, 100, 100, 0, x"02", x"00",   // seller side=0, price=100 (> buyer)
            b"BTC-USDC", 100,
        );
    }

    // ================================================================
    // SET-5: settle_match guard-branch coverage
    //
    // Closes the coverage gap flagged by the 2026-06-07 treatment recon for
    // the 9-step verification chain. These REUSE the committed happy-path
    // signed vectors (no new signing harness): the Order params are the EXACT
    // signed values from test_settle_match_happy (buyer nft 1 / pubkey1,
    // seller nft 2 / pubkey2, price 5e12, qty 1e8, batch 0, nonces 0001/0002,
    // symbol BTC-USDC). Only the surrounding state, fill_quantity, or one
    // signature is varied so the targeted abort is the first divergence from
    // the happy path. quote-overflow (E_QUOTE_AMOUNT_ZERO/OVERFLOW) needs a
    // fresh sub-1.0-price signed vector -> deferred to the post-deploy harness.
    // ================================================================

    #[test_only]
    fun valid_buyer_sig(): vector<u8> {
        x"aa0d06b32530024fd2d6c063ef7b064201207e7802041c7698894ebcc470b5e773eee78fcd4435af602dd77c98eebb1c70b6c66edfc0be75126ee0de84f75a06"
    }

    #[test_only]
    fun valid_seller_sig(): vector<u8> {
        x"f228ffdca42fd2cb688adc09beb923fad022c0f5e75cf1e8b05982bf1208d39ae70765f349b69bd485330380076e6a3e69d1befdd07f7f9313dc9e936f685a0b"
    }

    // Full happy-path fixture: mints nft 1/2 with pubkey1/2, registers escrow,
    // deposits FA (seller 1.0 base, buyer 50000.0 quote), adds the BTC-USDC market.
    #[test_only]
    fun setup_settle_fixture(
        framework: &signer, deployer: &signer,
        buyer_trustee: &signer, buyer_ben: &signer,
        seller_trustee: &signer, seller_ben: &signer,
        submitter: &signer,
    ) acquires TestMintCap, TestFAMintRef {
        setup_full(framework, deployer);
        let buyer_trustee_addr = signer::address_of(buyer_trustee);
        let seller_trustee_addr = signer::address_of(seller_trustee);
        fund_supra(buyer_trustee_addr, DEFAULT_BOND);
        fund_supra(signer::address_of(buyer_ben), 0);
        fund_supra(seller_trustee_addr, DEFAULT_BOND);
        fund_supra(signer::address_of(seller_ben), 0);
        fund_supra(signer::address_of(submitter), 0);

        nft::mint_trustee_nft(buyer_trustee, pubkey1(), buyer_trustee_addr);
        nft::mint_trustee_nft(seller_trustee, pubkey2(), seller_trustee_addr);
        // mint order is deterministic: buyer = nft 1, seller = nft 2 (asserted in test_settle_match_happy)

        escrow::register_trader(buyer_trustee, 1, 30, true);
        escrow::register_trader(seller_trustee, 2, 30, true);

        let base_addr = get_base_addr();
        let quote_addr = get_quote_addr();
        mint_base_to(seller_trustee_addr, 100000000);
        mint_quote_to(buyer_trustee_addr, 5000000000000);
        escrow::deposit(seller_trustee, base_addr, 100000000);
        escrow::deposit(buyer_trustee, quote_addr, 5000000000000);

        settlement::add_market_pair(deployer, b"BTC-USDC", base_addr, quote_addr, 1);
    }

    // SET5-1: invalid buyer signature rejected (sig verify, step 4)
    #[test(framework = @0x1, deployer = @deadmkt, buyer_trustee = @0xBEEF, buyer_ben = @0xCAFE, seller_trustee = @0xDEAD, seller_ben = @0xFACE, submitter = @0xABCD)]
    #[expected_failure(abort_code = 65547, location = deadmkt::settlement)] // E_INVALID_BUYER_SIG = 11, invalid_argument
    fun test_settle_bad_buyer_sig(framework: &signer, deployer: &signer, buyer_trustee: &signer, buyer_ben: &signer, seller_trustee: &signer, seller_ben: &signer, submitter: &signer) acquires TestMintCap, TestFAMintRef {
        setup_settle_fixture(framework, deployer, buyer_trustee, buyer_ben, seller_trustee, seller_ben, submitter);
        settlement::settle_match(
            submitter, 0, 0,
            1, 1, 5000000000000, 100000000, 0, x"0001",
            x"00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000", // 64 zero bytes -> invalid sig
            2, 0, 5000000000000, 100000000, 0, x"0002", valid_seller_sig(),
            b"BTC-USDC", 100000000,
        );
    }

    // SET5-2: fill_quantity exceeds the signed order quantity (overfill, step 5)
    #[test(framework = @0x1, deployer = @deadmkt, buyer_trustee = @0xBEEF, buyer_ben = @0xCAFE, seller_trustee = @0xDEAD, seller_ben = @0xFACE, submitter = @0xABCD)]
    #[expected_failure(abort_code = 196629, location = deadmkt::settlement)] // E_BUYER_OVERFILL = 21, invalid_state
    fun test_settle_overfill(framework: &signer, deployer: &signer, buyer_trustee: &signer, buyer_ben: &signer, seller_trustee: &signer, seller_ben: &signer, submitter: &signer) acquires TestMintCap, TestFAMintRef {
        setup_settle_fixture(framework, deployer, buyer_trustee, buyer_ben, seller_trustee, seller_ben, submitter);
        settlement::settle_match(
            submitter, 0, 0,
            1, 1, 5000000000000, 100000000, 0, x"0001", valid_buyer_sig(),
            2, 0, 5000000000000, 100000000, 0, x"0002", valid_seller_sig(),
            b"BTC-USDC", 100000001, // > signed quantity 100000000
        );
    }

    // SET5-3: identical match re-submitted -> idempotency reject (step 6).
    // Uses HALF fills so the overfill check (step 5) passes on resubmit
    // (50M + 50M <= 100M), isolating E_ALREADY_SETTLED.
    #[test(framework = @0x1, deployer = @deadmkt, buyer_trustee = @0xBEEF, buyer_ben = @0xCAFE, seller_trustee = @0xDEAD, seller_ben = @0xFACE, submitter = @0xABCD)]
    #[expected_failure(abort_code = 524303, location = deadmkt::settlement)] // E_ALREADY_SETTLED = 15, already_exists
    fun test_settle_idempotency(framework: &signer, deployer: &signer, buyer_trustee: &signer, buyer_ben: &signer, seller_trustee: &signer, seller_ben: &signer, submitter: &signer) acquires TestMintCap, TestFAMintRef {
        setup_settle_fixture(framework, deployer, buyer_trustee, buyer_ben, seller_trustee, seller_ben, submitter);
        // First half-fill settles cleanly
        settlement::settle_match(
            submitter, 0, 0,
            1, 1, 5000000000000, 100000000, 0, x"0001", valid_buyer_sig(),
            2, 0, 5000000000000, 100000000, 0, x"0002", valid_seller_sig(),
            b"BTC-USDC", 50000000,
        );
        // Identical resubmit -> same match_hash -> E_ALREADY_SETTLED
        settlement::settle_match(
            submitter, 0, 0,
            1, 1, 5000000000000, 100000000, 0, x"0001", valid_buyer_sig(),
            2, 0, 5000000000000, 100000000, 0, x"0002", valid_seller_sig(),
            b"BTC-USDC", 50000000,
        );
    }

    // SET5-4: batch older than settlement_max_age (staleness, step 1)
    #[test(framework = @0x1, deployer = @deadmkt, buyer_trustee = @0xBEEF, buyer_ben = @0xCAFE, seller_trustee = @0xDEAD, seller_ben = @0xFACE, submitter = @0xABCD)]
    #[expected_failure(abort_code = 196608, location = deadmkt::settlement)] // E_BATCH_TOO_OLD = 0, invalid_state
    fun test_settle_stale_batch(framework: &signer, deployer: &signer, buyer_trustee: &signer, buyer_ben: &signer, seller_trustee: &signer, seller_ben: &signer, submitter: &signer) acquires TestMintCap, TestFAMintRef {
        setup_settle_fixture(framework, deployer, buyer_trustee, buyer_ben, seller_trustee, seller_ben, submitter);
        advance_blocks(framework, 1000); // ~50 batches >> settlement_max_age (30)
        settlement::settle_match(
            submitter, 0, 0, // batch_id = 0, now far in the past
            1, 1, 5000000000000, 100000000, 0, x"0001", valid_buyer_sig(),
            2, 0, 5000000000000, 100000000, 0, x"0002", valid_seller_sig(),
            b"BTC-USDC", 100000000,
        );
    }

    // SET5-5: settling against a deactivated market (market active, step 7)
    #[test(framework = @0x1, deployer = @deadmkt, buyer_trustee = @0xBEEF, buyer_ben = @0xCAFE, seller_trustee = @0xDEAD, seller_ben = @0xFACE, submitter = @0xABCD)]
    #[expected_failure(abort_code = 196625, location = deadmkt::settlement)] // E_MARKET_NOT_ACTIVE = 17, invalid_state
    fun test_settle_market_inactive(framework: &signer, deployer: &signer, buyer_trustee: &signer, buyer_ben: &signer, seller_trustee: &signer, seller_ben: &signer, submitter: &signer) acquires TestMintCap, TestFAMintRef {
        setup_settle_fixture(framework, deployer, buyer_trustee, buyer_ben, seller_trustee, seller_ben, submitter);
        settlement::deactivate_market(deployer, b"BTC-USDC");
        settlement::settle_match(
            submitter, 0, 0,
            1, 1, 5000000000000, 100000000, 0, x"0001", valid_buyer_sig(),
            2, 0, 5000000000000, 100000000, 0, x"0002", valid_seller_sig(),
            b"BTC-USDC", 100000000,
        );
    }

    // SET5-6: blocked NFT past the enforcement grace window (blocked-grace, step 3).
    // enforcement_at_batch = 0 -> enforcement active at batch 0 (no grace remaining).
    #[test(framework = @0x1, deployer = @deadmkt, buyer_trustee = @0xBEEF, buyer_ben = @0xCAFE, seller_trustee = @0xDEAD, seller_ben = @0xFACE, submitter = @0xABCD)]
    #[expected_failure(abort_code = 327708, location = deadmkt::settlement)] // E_NFT_BLOCKED = 28, permission_denied
    fun test_settle_blocked_past_grace(framework: &signer, deployer: &signer, buyer_trustee: &signer, buyer_ben: &signer, seller_trustee: &signer, seller_ben: &signer, submitter: &signer) acquires TestMintCap, TestFAMintRef {
        setup_settle_fixture(framework, deployer, buyer_trustee, buyer_ben, seller_trustee, seller_ben, submitter);
        pool_config::block_nft_for_test(1, @0xDEAD, 0); // block buyer, enforcement active now
        settlement::settle_match(
            submitter, 0, 0,
            1, 1, 5000000000000, 100000000, 0, x"0001", valid_buyer_sig(),
            2, 0, 5000000000000, 100000000, 0, x"0002", valid_seller_sig(),
            b"BTC-USDC", 100000000,
        );
    }
}
