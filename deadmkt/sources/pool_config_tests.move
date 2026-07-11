// pool_config.move -- Unit Tests
//
// Covers T1-T30 from build/contracts/pool_config/TESTS.md
// Tests match the formal specification in pool_config.spec.move
// Run with: `aptos move test --filter pool_config`
#[test_only]
module deadmkt::pool_config_tests {

    use std::signer;

    use supra_framework::timestamp;
    use supra_framework::block;
    use supra_framework::account;
    use supra_framework::reconfiguration;
    use supra_framework::chain_id;

    use deadmkt::pool_config;

    // ================================================================
    // Test helpers
    // ================================================================

    /// Standard setup: deploy module, init framework test infra.
    /// Framework init order: account -> chain_id -> timestamp -> reconfiguration -> block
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
    }

    /// Advance the block height by `n` blocks.
    /// emit_writeset_block_event requires the VM signer (@0x0).
    /// NOTE: First emit in a test is a setup cost (no height increment).
    /// To advance height by H, call advance_blocks(framework, H+1) on first call.
    /// Subsequent calls are 1:1.
    fun advance_blocks(_framework: &signer, n: u64) {
        let vm = account::create_signer_for_test(@0x0);
        let i = 0;
        while (i < n) {
            block::emit_writeset_block_event(&vm, @0x0);
            i = i + 1;
        };
    }

    // ================================================================
    // T1: Init values -- spec: init_module postconditions
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t1_init_values(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Batch params defaults
        assert!(pool_config::get_settlement_max_age() == 30, 100);
        assert!(pool_config::get_rushed_grace_batches() == 30, 101);

        // Pool state defaults
        assert!(pool_config::get_num_pools() == 1, 102);
        assert!(pool_config::get_live_nft_count() == 0, 103);
        assert!(pool_config::get_target_pool_size() == 320, 104);  // PC1 default

        // Pause state
        assert!(pool_config::is_paused() == false, 105);
        assert!(pool_config::should_start_next_batch() == true, 106);

        // Admin is deployer
        assert!(pool_config::get_admin() == @deadmkt, 107);

        // No pending param update at admin's address
        // Spec: ensures !exists<PendingParamUpdate>(deployer_addr)
        let (has_pending, _, _) = pool_config::get_pending_params();
        assert!(has_pending == false, 108);

        // Batch epoch anchored at 0
        let (_, batch_id) = pool_config::get_batch_epoch();
        assert!(batch_id == 0, 109);
    }

    // ================================================================
    // T2: Batch ID computation
    // First emit has fencepost: advance H blocks = H+1 total emits for first call.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t2_batch_id_computation(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // At anchor, batch_id should be 0
        let batch_id = pool_config::get_current_batch_id();
        assert!(batch_id == 0, 200);

        // Advance 10 blocks: still batch 0 (blocks_per_batch = 20)
        advance_blocks(framework, 10);
        let batch_id = pool_config::get_current_batch_id();
        assert!(batch_id == 0, 201);

        // Advance 11 more (total 21 emits from anchor): batch 1
        // First call's fencepost means 21 emits = 20 effective height increase
        advance_blocks(framework, 11);
        let batch_id = pool_config::get_current_batch_id();
        assert!(batch_id == 1, 202);

        // Advance 180 more (total 201 emits from anchor): batch 10
        advance_blocks(framework, 180);
        let batch_id = pool_config::get_current_batch_id();
        assert!(batch_id == 10, 203);
    }

    // ================================================================
    // T4: Pool assignment -- deterministic
    // Spec: num_pools <= 1 ==> result == 0
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t4_pool_assignment_deterministic(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // With 1 pool, always returns 0
        let assignment = pool_config::get_pool_assignment(42, 100);
        assert!(assignment == 0, 400);

        // Same inputs, same result (deterministic)
        let assignment2 = pool_config::get_pool_assignment(42, 100);
        assert!(assignment == assignment2, 401);

        // Different inputs, still 0 (single pool)
        let assignment3 = pool_config::get_pool_assignment(99, 200);
        assert!(assignment3 == 0, 402);
    }

    // ================================================================
    // T5: Pause / unpause -- happy path
    // Spec: pause_all ensures is_paused == true, paused_by == admin_addr
    // Spec: unpause_all ensures is_paused == false
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t5_pause_unpause_happy(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::pause_all(deployer);
        assert!(pool_config::is_paused() == true, 500);

        pool_config::unpause_all(deployer);
        assert!(pool_config::is_paused() == false, 501);
        assert!(pool_config::should_start_next_batch() == true, 502);
    }

    // ================================================================
    // T6: Pause -- already paused
    // Spec: aborts_if pause.is_paused with E_ALREADY_PAUSED
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 196610, location = deadmkt::pool_config)]
    fun test_t6_pause_already_paused(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::pause_all(deployer);
        pool_config::pause_all(deployer); // E_ALREADY_PAUSED
    }

    // ================================================================
    // T7: Unpause -- not paused
    // Spec: aborts_if !pause.is_paused with E_NOT_PAUSED
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 196611, location = deadmkt::pool_config)]
    fun test_t7_unpause_not_paused(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::unpause_all(deployer); // E_NOT_PAUSED
    }

    // ================================================================
    // T8: Pause -- not admin
    // Spec: aborts_if admin_addr != config.admin_address with E_NOT_ADMIN
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::pool_config)]
    fun test_t8_pause_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));

        pool_config::pause_all(rando); // E_NOT_ADMIN
    }

    // ================================================================
    // T9: Queue param update -- happy path
    // Spec: ensures exists<PendingParamUpdate>(admin_addr)
    // Spec: ensures BatchParams unchanged (old values preserved)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t9_queue_param_update_happy(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Advance to batch ~5 so effective_at_batch=7 is valid (>=current+2)
        advance_blocks(framework, 50);

        let current_batch = pool_config::get_current_batch_id();
        let effective = current_batch + 2;

        // Queue valid params: 12 = 5 + 3 + 2 + 2
        pool_config::queue_param_update(
            deployer,
            12,   // blocks_per_batch
            5,    // commit
            3,    // reveal
            2,    // match
            2,    // swap
            3,    // commits_per_batch
            100,  // settlement_max_age
            100,  // rushed_grace_batches (R54: must >= settlement_max_age)
            effective,
        );

        // Verify pending exists at admin's address
        let _admin = pool_config::get_admin();
        let (has_pending, _, pending_batch) = pool_config::get_pending_params();
        assert!(has_pending == true, 900);
        assert!(pending_batch == effective, 901);

        // Old params still active (spec: BatchParams unchanged)
        assert!(pool_config::get_settlement_max_age() == 30, 902);
    }

    // ================================================================
    // T9b: Param update APPLICATION -- auto_adjust_pools triggers apply
    //
    // Spec: maybe_apply_pending_params applies when
    //   current_batch >= pending.effective_at_batch
    // Verifies params actually change after the effective batch.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t9b_param_update_applied(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Advance to batch 5 (101 emits: 1 fencepost + 100 effective, bpb=20)
        advance_blocks(framework, 101);
        let current_batch = pool_config::get_current_batch_id();
        assert!(current_batch == 5, 910);

        let effective = current_batch + 2; // batch 7

        // Queue: new settlement_max_age = 100 (currently 30)
        pool_config::queue_param_update(
            deployer,
            12,   // blocks_per_batch
            5,    // commit
            3,    // reveal
            2,    // match
            2,    // swap
            3,    // commits_per_batch
            100,  // settlement_max_age (changed from 10)
            100,  // rushed_grace_batches (R54: must >= settlement_max_age)
            effective,
        );

        // Confirm old params still in effect
        assert!(pool_config::get_settlement_max_age() == 30, 911);

        // Advance to batch 7: need 40 more effective blocks from current height
        // height is at anchor+100, batch 7 = anchor+140, need 40 more emits
        advance_blocks(framework, 40);

        // Trigger maybe_apply_pending_params via auto_adjust_pools
        pool_config::auto_adjust_pools();

        // Params should now be applied
        assert!(pool_config::get_settlement_max_age() == 100, 912);

        // Pending should be cleared
        let _admin = pool_config::get_admin();
        let (has_pending, _, _) = pool_config::get_pending_params();
        assert!(has_pending == false, 913);
    }

    // ================================================================
    // T9c: Param update after admin transfer -- REGRESSION TEST
    //
    // Validates that maybe_apply_pending_params looks up admin_addr
    // via AdminConfig (not hardcoded @deadmkt). After admin transfer
    // to @0xACE, PendingParamUpdate lives at @0xACE and must be
    // found and applied correctly.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE)]
    fun test_t9c_param_update_after_admin_transfer(
        framework: &signer, deployer: &signer, new_admin: &signer
    ) {
        setup_test(framework, deployer);
        let new_admin_addr = signer::address_of(new_admin);
        account::create_account_for_test(new_admin_addr);

        // Transfer admin: propose -> advance past delay -> confirm
        pool_config::propose_admin_transfer(deployer, new_admin_addr);
        advance_blocks(framework, 201); // past ADMIN_TRANSFER_DELAY_BATCHES (10 * bpb=20 = 200)
        pool_config::confirm_admin_transfer(new_admin);
        assert!(pool_config::get_admin() == new_admin_addr, 920);

        // Now queue param update as new admin
        let current_batch = pool_config::get_current_batch_id();
        let effective = current_batch + 2;

        pool_config::queue_param_update(
            new_admin,
            12, 5, 3, 2, 2,
            3, 100, 100, // settlement_max_age = 100, rushed_grace = 100
            effective,
        );

        // Pending should be at new_admin_addr
        let (has_pending, _, _) = pool_config::get_pending_params();
        assert!(has_pending == true, 921);

        // Advance past effective batch (need 2 batches worth of blocks)
        advance_blocks(framework, 40);

        // Trigger apply
        pool_config::auto_adjust_pools();

        // CORRECT behavior: params applied (settlement_max_age == 100)
        // BUG behavior: params NOT applied (settlement_max_age still 30)
        // Assert correct behavior -- this aborts with 914 due to the bug
        assert!(pool_config::get_settlement_max_age() == 100, 914);
    }

    // ================================================================
    // T10: Queue param update -- phase sum mismatch
    // Spec: aborts_if sum != blocks_per_batch with E_PHASE_SUM_MISMATCH
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65545, location = deadmkt::pool_config)]
    fun test_t10_phase_sum_mismatch(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;

        // Sum = 5+3+2+3 = 13, not 12
        pool_config::queue_param_update(deployer, 12, 5, 3, 2, 3, 1, 10, 10, effective);
    }

    // ================================================================
    // T11: Queue param update -- effective too soon
    // Spec: effective_at_batch must be >= current_batch + 2
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65543, location = deadmkt::pool_config)]
    fun test_t11_effective_too_soon(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let current_batch = pool_config::get_current_batch_id();

        // effective = current + 1 (must be >= current + 2)
        pool_config::queue_param_update(deployer, 8, 3, 2, 1, 2, 1, 10, 10, current_batch + 1);
    }

    // ================================================================
    // T12: Queue param update -- already pending
    // Spec: aborts_if exists<PendingParamUpdate>(admin_addr)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 524292, location = deadmkt::pool_config)]
    fun test_t12_already_pending(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;

        pool_config::queue_param_update(deployer, 8, 3, 2, 1, 2, 1, 10, 10, effective);
        pool_config::queue_param_update(deployer, 8, 3, 2, 1, 2, 1, 10, 10, effective + 2);
    }

    // ================================================================
    // T13: Cancel param update -- happy path
    // Spec: ensures !exists<PendingParamUpdate>(admin_addr)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t13_cancel_param_update(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;

        pool_config::queue_param_update(deployer, 8, 3, 2, 1, 2, 1, 10, 10, effective);

        let _admin = pool_config::get_admin();
        let (has_pending, _, _) = pool_config::get_pending_params();
        assert!(has_pending == true, 1300);

        pool_config::cancel_param_update(deployer);

        let (has_pending, _, _) = pool_config::get_pending_params();
        assert!(has_pending == false, 1301);

        // Params unchanged
        assert!(pool_config::get_settlement_max_age() == 30, 1302);
    }

    // ================================================================
    // T14: Cancel param update -- nothing pending
    // Spec: aborts_if !exists<PendingParamUpdate>(admin_addr) with E_NO_PENDING_UPDATE
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 393221, location = deadmkt::pool_config)]
    fun test_t14_cancel_nothing_pending(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::cancel_param_update(deployer);
    }

    // ================================================================
    // T15a-e: Queue param update -- minimum value enforcement
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65544, location = deadmkt::pool_config)]
    fun test_t15a_blocks_too_low(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;
        pool_config::queue_param_update(deployer, 3, 1, 1, 1, 0, 1, 10, 10, effective);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65546, location = deadmkt::pool_config)]
    fun test_t15b_commit_too_short(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;
        pool_config::queue_param_update(deployer, 4, 0, 2, 1, 1, 1, 10, 10, effective);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65547, location = deadmkt::pool_config)]
    fun test_t15c_commits_too_low(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;
        pool_config::queue_param_update(deployer, 4, 1, 1, 1, 1, 0, 10, 10, effective);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65548, location = deadmkt::pool_config)]
    fun test_t15d_settlement_age_too_low(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;
        pool_config::queue_param_update(deployer, 4, 1, 1, 1, 1, 1, 5, 1, effective);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65549, location = deadmkt::pool_config)]
    fun test_t15e_grace_too_low(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;
        pool_config::queue_param_update(deployer, 4, 1, 1, 1, 1, 1, 10, 0, effective);
    }

    // ================================================================
    // T17: auto_adjust_pools -- no-op within band
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t17_auto_adjust_noop(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        let pools_before = pool_config::get_num_pools();
        pool_config::auto_adjust_pools();
        assert!(pool_config::get_num_pools() == pools_before, 1700);
    }

    // ================================================================
    // T22: auto_adjust_pools -- paused system no-op
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t22_auto_adjust_paused(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::pause_all(deployer);
        let pools_before = pool_config::get_num_pools();

        pool_config::auto_adjust_pools();

        assert!(pool_config::get_num_pools() == pools_before, 2200);
    }

    // ================================================================
    // T23: auto_adjust_pools -- floor at num_pools = 1
    // Spec: invariant num_pools >= 1
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t23_auto_adjust_floor(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // live_nft_count = 0, below merge threshold, but floor holds
        pool_config::auto_adjust_pools();
        assert!(pool_config::get_num_pools() == 1, 2300);
    }

    // ================================================================
    // T25: Reset batch epoch -- must be paused
    // Spec: ensures anchor_batch_id == 0
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t25_reset_batch_epoch(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::pause_all(deployer);
        pool_config::reset_batch_epoch(deployer);

        let (_, batch_id) = pool_config::get_batch_epoch();
        assert!(batch_id == 0, 2500);
    }

    // ================================================================
    // T26: Reset batch epoch -- not paused
    // Spec: aborts_if !pause.is_paused with E_NOT_PAUSED
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 196611, location = deadmkt::pool_config)]
    fun test_t26_reset_epoch_not_paused(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::reset_batch_epoch(deployer);
    }

    // ================================================================
    // T27: Admin transfer -- two-step with delay
    // Spec: propose ensures admin unchanged, confirm ensures admin == new
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE)]
    fun test_t27_admin_transfer_happy(framework: &signer, deployer: &signer, new_admin: &signer) {
        setup_test(framework, deployer);
        let new_admin_addr = signer::address_of(new_admin);
        account::create_account_for_test(new_admin_addr);

        assert!(pool_config::get_admin() == @deadmkt, 2700);

        pool_config::propose_admin_transfer(deployer, new_admin_addr);
        assert!(pool_config::get_admin() == @deadmkt, 2701);

        // Advance past delay (ADMIN_TRANSFER_DELAY_BATCHES=10 * blocks_per_batch=20)
        advance_blocks(framework, 201);

        pool_config::confirm_admin_transfer(new_admin);
        assert!(pool_config::get_admin() == new_admin_addr, 2702);
    }

    // ================================================================
    // T27b: Admin transfer -- delay not met
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE)]
    #[expected_failure(abort_code = 327697, location = deadmkt::pool_config)]
    fun test_t27b_admin_transfer_too_early(framework: &signer, deployer: &signer, new_admin: &signer) {
        setup_test(framework, deployer);
        let new_admin_addr = signer::address_of(new_admin);
        account::create_account_for_test(new_admin_addr);

        pool_config::propose_admin_transfer(deployer, new_admin_addr);
        advance_blocks(framework, 5);
        pool_config::confirm_admin_transfer(new_admin); // E_TRANSFER_DELAY_NOT_MET
    }

    // ================================================================
    // T27c: Cancel admin transfer
    // Spec: ensures admin unchanged, !exists<PendingAdminTransfer>
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xACE)]
    fun test_t27c_cancel_admin_transfer(framework: &signer, deployer: &signer, new_admin: &signer) {
        setup_test(framework, deployer);
        let new_admin_addr = signer::address_of(new_admin);
        account::create_account_for_test(new_admin_addr);

        pool_config::propose_admin_transfer(deployer, new_admin_addr);
        pool_config::cancel_admin_transfer(deployer);

        assert!(pool_config::get_admin() == @deadmkt, 2720);
    }

    // ================================================================
    // T27d: Propose admin transfer -- duplicate
    // Spec: aborts_if exists<PendingAdminTransfer>(admin_addr)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt, new1 = @0xACE, new2 = @0xABCD)]
    #[expected_failure(abort_code = 524306, location = deadmkt::pool_config)]
    fun test_t27d_duplicate_proposal(
        framework: &signer, deployer: &signer, new1: &signer, new2: &signer
    ) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(new1));
        account::create_account_for_test(signer::address_of(new2));

        pool_config::propose_admin_transfer(deployer, signer::address_of(new1));
        pool_config::propose_admin_transfer(deployer, signer::address_of(new2));
    }

    // ================================================================
    // T27e: Propose admin transfer -- to @0x0
    // Spec: aborts_if new_admin == @0x0 with E_INVALID_NEW_ADMIN
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65550, location = deadmkt::pool_config)]
    fun test_t27e_propose_zero_address(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::propose_admin_transfer(deployer, @0x0);
    }

    // ================================================================
    // T27f: Propose admin transfer -- to self (current admin)
    // Spec: aborts_if new_admin == config.admin_address
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 65550, location = deadmkt::pool_config)]
    fun test_t27f_propose_self(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::propose_admin_transfer(deployer, @deadmkt);
    }

    // ================================================================
    // T28: Pool assignment -- single pool always returns 0
    // Spec: num_pools <= 1 ==> result == 0
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_t28_pool_assignment_single_pool(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        let a1 = pool_config::get_pool_assignment(42, 100);
        let a2 = pool_config::get_pool_assignment(99, 100);
        let a3 = pool_config::get_pool_assignment(42, 200);
        assert!(a1 == 0, 2800);
        assert!(a2 == 0, 2801);
        assert!(a3 == 0, 2802);
    }

    // ================================================================
    // T5b: should_start_next_batch when paused
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_should_start_batch_paused(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::pause_all(deployer);

        // At current batch (equals pause_after_batch), should still work
        let should = pool_config::should_start_next_batch();
        assert!(should == true, 550);

        // Advance past the paused batch (need >20 blocks to reach batch 1, bpb=20)
        advance_blocks(framework, 25);
        let should = pool_config::should_start_next_batch();
        assert!(should == false, 551);
    }

    // ================================================================
    // T: View function -- get_pause_after_batch
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_get_pause_after_batch(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Advance to batch 3 then pause
        advance_blocks(framework, 31);
        let batch_before_pause = pool_config::get_current_batch_id();

        pool_config::pause_all(deployer);
        let pause_batch = pool_config::get_pause_after_batch();
        assert!(pause_batch == batch_before_pause, 560);
    }

    // ================================================================
    // cancel_pool_adjustment tests
    //
    // Happy path requires auto_adjust_pools to have queued a pending
    // adjustment (needs avg_per_pool > split_threshold = 1800), which
    // is impractical in unit tests. Tested here: abort paths only.
    // Full test requires Rust integration harness or a test_only setter.
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 393222, location = deadmkt::pool_config)]
    fun test_cancel_pool_adj_nothing_pending(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        pool_config::cancel_pool_adjustment(deployer); // E_NO_PENDING_POOL_ADJUSTMENT
    }

    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure(abort_code = 327681, location = deadmkt::pool_config)]
    fun test_cancel_pool_adj_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        pool_config::cancel_pool_adjustment(rando); // E_NOT_ADMIN
    }

    // ================================================================
    // R57: Batch-based enforcement delay
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_r57_enforcement_delay(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Block nft_id=42 with enforcement at batch 5
        pool_config::block_nft_for_test(42, @0xDEAD, 5);

        // Should be blocked
        assert!(pool_config::is_blocked(42) == true, 6000);

        // At batch 0: enforcement NOT active (current_batch < enforcement_at_batch)
        assert!(pool_config::is_enforcement_active(42) == false, 6001);

        // Advance to batch 4 (blocks_per_batch=20, +1 for anchor offset)
        advance_blocks(framework, 81);
        assert!(pool_config::is_enforcement_active(42) == false, 6002);

        // Advance to batch 5 (20 more blocks)
        advance_blocks(framework, 20);
        assert!(pool_config::is_enforcement_active(42) == true, 6003);

        // Still active at batch 10
        advance_blocks(framework, 100);
        assert!(pool_config::is_enforcement_active(42) == true, 6004);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_r57_not_blocked_returns_false(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // NFT not in BlockedRegistry -- is_enforcement_active returns false
        assert!(pool_config::is_enforcement_active(99) == false, 6010);
    }

    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_r57_block_record_fields(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::block_nft_for_test(42, @0xDEAD, 100);

        let (reporter, _batch_id, _pool_id, _blocked_at, enforcement_at, commit_count)
            = pool_config::get_block_record(42);
        assert!(reporter == @0xDEAD, 6020);
        assert!(enforcement_at == 100, 6021);
        assert!(commit_count == 1, 6022);
    }

    // T32: UPG-2 -- protocol version view returns expected value
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_protocol_version(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        assert!(pool_config::get_protocol_version() == 1, 7001);
    }

    // T33: update_pool_sizing -- admin can update thresholds
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_update_pool_sizing(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // Verify defaults (PC1 production targets, 2026-05-22)
        assert!(pool_config::get_target_pool_size() == 320, 8001);
        assert!(pool_config::get_split_threshold() == 440, 8002);
        assert!(pool_config::get_merge_threshold() == 200, 8003);
        assert!(pool_config::get_adjustment_cooldown() == 2, 8004);

        // Update to test values
        pool_config::update_pool_sizing(deployer, 3, 5, 2, 2);

        assert!(pool_config::get_target_pool_size() == 3, 8005);
        assert!(pool_config::get_split_threshold() == 5, 8006);
        assert!(pool_config::get_merge_threshold() == 2, 8007);
        assert!(pool_config::get_adjustment_cooldown() == 2, 8008);
    }

    // T34: update_pool_sizing -- non-admin rejected
    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xCAFE)]
    #[expected_failure(abort_code = 327681, location = deadmkt::pool_config)] // E_NOT_ADMIN
    fun test_update_pool_sizing_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        pool_config::update_pool_sizing(rando, 3, 5, 2, 2);
    }

    // T35: update_pool_sizing -- split must exceed target
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure]
    fun test_update_pool_sizing_bad_split(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        pool_config::update_pool_sizing(deployer, 5, 3, 2, 2); // split < target
    }

    // T36: update_pool_sizing -- merge must be below target
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure]
    fun test_update_pool_sizing_bad_merge(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        pool_config::update_pool_sizing(deployer, 3, 5, 4, 2); // merge > target
    }

    // ================================================================
    // Heartbeat: init_module defaults (T-HB-34)
    // ================================================================

    // T-HB-34: init_module defaults pass cross-validation (500 >= 2 * 10).
    // Defaults bumped in PC1 (2026-05-22): timeout 50 -> 500 to match the
    // production-target heartbeat window. recommended_interval stays at 10.
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_init_defaults(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        assert!(pool_config::get_heartbeat_timeout() == 500, 9001);
        assert!(pool_config::get_recommended_heartbeat_interval() == 10, 9002);
        assert!(pool_config::get_sweep_batch_size() == 50, 9003);
        assert!(pool_config::get_sweep_cursor() == 0, 9004);
        assert!(pool_config::get_active_heartbeat_count() == 0, 9005);

        // Cross-validation invariant: timeout >= 2 * interval
        let timeout = pool_config::get_heartbeat_timeout();
        let interval = pool_config::get_recommended_heartbeat_interval();
        assert!(timeout >= 2 * interval, 9006);
    }

    // ================================================================
    // Heartbeat: Admin functions (T-HB-11 to T-HB-15, T-HB-30 to T-HB-33)
    // ================================================================

    // T-HB-11: update_heartbeat_timeout -- admin happy path
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_update_timeout(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::update_heartbeat_timeout(deployer, 100);
        assert!(pool_config::get_heartbeat_timeout() == 100, 9101);

        // Interval and sweep unchanged
        assert!(pool_config::get_recommended_heartbeat_interval() == 10, 9102);
        assert!(pool_config::get_sweep_batch_size() == 50, 9103);
    }

    // T-HB-13: update_heartbeat_timeout -- non-admin rejected
    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xCAFE)]
    #[expected_failure(abort_code = 327681, location = deadmkt::pool_config)] // E_NOT_ADMIN
    fun test_hb_update_timeout_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        pool_config::update_heartbeat_timeout(rando, 100);
    }

    // T-HB-30: update_heartbeat_timeout rejects timeout < 2 * interval
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure] // E_TIMEOUT_TOO_SHORT
    fun test_hb_timeout_too_short(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        // Default interval is 10, so timeout must be >= 20
        pool_config::update_heartbeat_timeout(deployer, 15);
    }

    // T-HB-32: update_heartbeat_timeout accepts timeout == 2 * interval (boundary)
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_timeout_exact_boundary(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        // Default interval is 10, so timeout = 20 is exactly 2x
        pool_config::update_heartbeat_timeout(deployer, 20);
        assert!(pool_config::get_heartbeat_timeout() == 20, 9201);
    }

    // T-HB-12: update_heartbeat_interval -- admin happy path
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_update_interval(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        // PC1 default timeout is 500, so interval can be up to 250
        pool_config::update_heartbeat_interval(deployer, 5);
        assert!(pool_config::get_recommended_heartbeat_interval() == 5, 9301);

        // Timeout and sweep unchanged
        assert!(pool_config::get_heartbeat_timeout() == 500, 9302);
        assert!(pool_config::get_sweep_batch_size() == 50, 9303);
    }

    // T-HB-14: update_heartbeat_interval -- non-admin rejected
    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xCAFE)]
    #[expected_failure(abort_code = 327681, location = deadmkt::pool_config)] // E_NOT_ADMIN
    fun test_hb_update_interval_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        pool_config::update_heartbeat_interval(rando, 5);
    }

    // T-HB-31: update_heartbeat_interval rejects interval > timeout / 2
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure] // E_INTERVAL_TOO_HIGH
    fun test_hb_interval_too_high(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        // PC1 default timeout is 500, so interval must be <= 250
        pool_config::update_heartbeat_interval(deployer, 260);
    }

    // T-HB-33: update_heartbeat_interval accepts interval == timeout / 2 (boundary)
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_interval_exact_boundary(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        // PC1 default timeout is 500, so interval = 250 is exactly timeout/2
        pool_config::update_heartbeat_interval(deployer, 250);
        assert!(pool_config::get_recommended_heartbeat_interval() == 250, 9401);
    }

    // T-HB-15: update_sweep_batch_size -- admin happy path
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_update_sweep_batch_size(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);

        pool_config::update_sweep_batch_size(deployer, 200);
        assert!(pool_config::get_sweep_batch_size() == 200, 9501);

        // Timeout and interval unchanged (PC1 defaults)
        assert!(pool_config::get_heartbeat_timeout() == 500, 9502);
        assert!(pool_config::get_recommended_heartbeat_interval() == 10, 9503);
    }

    // T-HB-15b: update_sweep_batch_size -- non-admin rejected
    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xCAFE)]
    #[expected_failure(abort_code = 327681, location = deadmkt::pool_config)] // E_NOT_ADMIN
    fun test_hb_update_sweep_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        account::create_account_for_test(signer::address_of(rando));
        pool_config::update_sweep_batch_size(rando, 200);
    }

    // ================================================================
    // Heartbeat: View functions (T-HB-16, T-HB-17)
    // ================================================================

    // T-HB-16: get_last_heartbeat returns 0 for unknown NFT
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_last_heartbeat_unknown(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        assert!(pool_config::get_last_heartbeat(999) == 0, 9601);
    }

    // T-HB-17: is_heartbeat_alive returns false for unknown NFT
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_alive_unknown(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        assert!(pool_config::is_heartbeat_alive(999) == false, 9701);
    }

    // ================================================================
    // Heartbeat: auto_tune_sweep (T-HB-21 to T-HB-25)
    // ================================================================

    // T-HB-25: auto_tune_sweep -- no-op on empty registry
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_auto_tune_empty(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        // No active NFTs, target = ceil(0/200) = 0, clamped to 10
        pool_config::auto_tune_sweep();
        assert!(pool_config::get_sweep_batch_size() == 10, 9801);
    }

    // T-HB-23: auto_tune_sweep -- no-op when size unchanged
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_hb_auto_tune_no_change(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        // Default is 50. With 0 active NFTs, auto_tune sets to 10.
        pool_config::auto_tune_sweep();
        let after_first = pool_config::get_sweep_batch_size();
        assert!(after_first == 10, 9901);

        // Call again -- should be no-op (still 10)
        pool_config::auto_tune_sweep();
        assert!(pool_config::get_sweep_batch_size() == 10, 9902);
    }

    // ================================================================
    // TradeConfig: min_trade_quantity (T-TC-01 to T-TC-03)
    // ================================================================

    // T-TC-01: default is 0, admin can update, view reads back
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_tc_01_min_trade_quantity_default_and_update(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        assert!(pool_config::get_min_trade_quantity() == 0, 10001);

        pool_config::update_min_trade_quantity(deployer, 10000000);
        assert!(pool_config::get_min_trade_quantity() == 10000000, 10002);

        // Can set back to 0 (disable)
        pool_config::update_min_trade_quantity(deployer, 0);
        assert!(pool_config::get_min_trade_quantity() == 0, 10003);
    }

    // T-TC-02: non-admin rejected
    #[test(framework = @0x1, deployer = @deadmkt, rando = @0xBAD)]
    #[expected_failure]
    fun test_tc_02_min_trade_quantity_not_admin(framework: &signer, deployer: &signer, rando: &signer) {
        setup_test(framework, deployer);
        pool_config::update_min_trade_quantity(rando, 100000);
    }

    // ================================================================
    // PC-1: Heartbeat sweep/reap + split + merge + underflow guard
    //
    // Closes the coverage gap flagged by the 2026-06-07 treatment recon:
    // the prior auto_adjust tests all ran on an empty registry, so the
    // sweep/reap engine, split/merge apply path, and the E_LIVE_COUNT_UNDERFLOW
    // guard (which first ships with DMKT13) had zero coverage. Uses small test
    // sizing via update_pool_sizing + the new set_pool_state_for_test primitive.
    // ================================================================

    // PC1-1: sweep reaps dead heartbeats and decrements live_nft_count
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_pc1_sweep_reaps_dead(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        pool_config::update_heartbeat_timeout(deployer, 20); // interval=10 -> min 20

        pool_config::record_heartbeat_for_test(1);
        pool_config::record_heartbeat_for_test(2);
        pool_config::record_heartbeat_for_test(3);
        assert!(pool_config::get_live_nft_count() == 3, 11000);
        assert!(pool_config::get_active_heartbeat_count() == 3, 11001);

        // Advance to batch 21 (> last(0) + timeout(20)); first call has +1 fencepost
        advance_blocks(framework, 421);
        assert!(pool_config::get_current_batch_id() == 21, 11002);

        pool_config::auto_adjust_pools();

        assert!(pool_config::get_active_heartbeat_count() == 0, 11003);
        assert!(pool_config::get_live_nft_count() == 0, 11004);
        assert!(pool_config::get_num_pools() == 1, 11005);
    }

    // PC1-2: sweep_batch_size caps reaps per call; next call resumes
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_pc1_sweep_batch_size_caps(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        pool_config::update_heartbeat_timeout(deployer, 20);
        pool_config::update_sweep_batch_size(deployer, 2);

        pool_config::record_heartbeat_for_test(1);
        pool_config::record_heartbeat_for_test(2);
        pool_config::record_heartbeat_for_test(3);

        advance_blocks(framework, 421); // batch 21 -> all 3 dead

        // First sweep: only 2 of 3 reaped (batch size cap)
        pool_config::auto_adjust_pools();
        assert!(pool_config::get_active_heartbeat_count() == 1, 11100);
        assert!(pool_config::get_live_nft_count() == 1, 11101);

        // Second sweep: the last one reaped
        pool_config::auto_adjust_pools();
        assert!(pool_config::get_active_heartbeat_count() == 0, 11102);
        assert!(pool_config::get_live_nft_count() == 0, 11103);
    }

    // PC1-3: split queues an adjustment and applies it at the effective batch
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_pc1_split_queues_and_applies(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        // small sizing: target=4, split=5, merge=2, cooldown=2
        pool_config::update_pool_sizing(deployer, 4, 5, 2, 2);
        // 1 pool, 6 live -> avg 6 > split 5 -> target round((6+2)/4)=2
        pool_config::set_pool_state_for_test(1, 6);

        advance_blocks(framework, 41); // batch 2 (>= cooldown)
        assert!(pool_config::get_current_batch_id() == 2, 11200);

        pool_config::auto_adjust_pools();
        let (has, new_num, eff, _snap) = pool_config::get_pending_pool_adjustment();
        assert!(has == true, 11201);
        assert!(new_num == 2, 11202);
        assert!(eff == 4, 11203);

        // Advance to effective batch 4 and apply
        advance_blocks(framework, 40); // batch 4
        pool_config::auto_adjust_pools();
        assert!(pool_config::get_num_pools() == 2, 11204);
        let (has2, _, _, _) = pool_config::get_pending_pool_adjustment();
        assert!(has2 == false, 11205);
    }

    // PC1-4: merge queues an adjustment (num>1, avg<merge) and applies it
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_pc1_merge_queues_and_applies(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        pool_config::update_pool_sizing(deployer, 4, 5, 2, 2);
        // 2 pools, 2 live -> avg 1 < merge 2, num>1 -> target round((2+2)/4)=1
        pool_config::set_pool_state_for_test(2, 2);

        advance_blocks(framework, 41); // batch 2
        pool_config::auto_adjust_pools();
        let (has, new_num, _eff, _snap) = pool_config::get_pending_pool_adjustment();
        assert!(has == true, 11300);
        assert!(new_num == 1, 11301);

        advance_blocks(framework, 40); // batch 4
        pool_config::auto_adjust_pools();
        assert!(pool_config::get_num_pools() == 1, 11302);
    }

    // PC1-5: sweep underflow guard -- dead_count > live_nft_count aborts
    // (the E_LIVE_COUNT_UNDERFLOW guard added at the sweep site for DMKT13)
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 196630, location = deadmkt::pool_config)] // invalid_state(22)
    fun test_pc1_sweep_underflow_guard(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        pool_config::update_heartbeat_timeout(deployer, 20);

        pool_config::record_heartbeat_for_test(1);
        pool_config::record_heartbeat_for_test(2);
        pool_config::record_heartbeat_for_test(3);
        // Force live_nft_count below the soon-to-be-dead count (invariant stress)
        pool_config::set_pool_state_for_test(1, 1);

        advance_blocks(framework, 421); // batch 21 -> dead_count(3) > live(1)
        pool_config::auto_adjust_pools(); // aborts E_LIVE_COUNT_UNDERFLOW
    }

    // PC1-6: decrement underflow guard -- decrement at 0 aborts
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 196630, location = deadmkt::pool_config)] // invalid_state(22)
    fun test_pc1_decrement_underflow_guard(framework: &signer, deployer: &signer) {
        setup_test(framework, deployer);
        // live_nft_count == 0 at init
        pool_config::decrement_live_nft_count_for_test();
    }

    // ================================================================
    // H1: symmetric keyburn + in-contract resurrection guards
    // ================================================================

    // Propose transfer -> burn_admin aborts.
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x30012, location = deadmkt::pool_config)] // E_PENDING_TRANSFER_EXISTS=18, invalid_state
    fun test_h1_pc_burn_with_pending_transfer_aborts(
        framework: &signer, deployer: &signer,
    ) {
        setup_test(framework, deployer);
        pool_config::propose_admin_transfer(deployer, @0xC2);
        pool_config::burn_admin(deployer);
    }

    // Burn -> confirm aborts E_ADMIN_BURNED (resurrection guard, far end).
    #[test(framework = @0x1, deployer = @deadmkt, new_admin = @0xC2)]
    #[expected_failure(abort_code = 0x50017, location = deadmkt::pool_config)] // E_ADMIN_BURNED=23, permission_denied
    fun test_h1_pc_confirm_after_burn_aborts(
        framework: &signer, deployer: &signer, new_admin: &signer,
    ) {
        setup_test(framework, deployer);
        pool_config::burn_admin(deployer);
        assert!(pool_config::is_admin_burned(), 5000);
        pool_config::confirm_admin_transfer(new_admin);
    }

    // Post-burn, admin entries abort E_ADMIN_BURNED (not E_NOT_ADMIN).
    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x50017, location = deadmkt::pool_config)]
    fun test_h1_pc_admin_entry_after_burn_aborts(
        framework: &signer, deployer: &signer,
    ) {
        setup_test(framework, deployer);
        assert!(!pool_config::is_admin_burned(), 5100);
        pool_config::burn_admin(deployer);
        assert!(pool_config::is_admin_burned(), 5101);
        pool_config::update_min_trade_quantity(deployer, 1000);
    }

    // ================================================================
    // H6: settlement_max_age Exit-guarantee cap (S1)
    // ================================================================

    #[test(framework = @0x1, deployer = @deadmkt)]
    #[expected_failure(abort_code = 0x10018, location = deadmkt::pool_config)] // E_SETTLEMENT_AGE_TOO_HIGH=24
    fun test_h6_settlement_max_age_over_cap_rejected(
        framework: &signer, deployer: &signer,
    ) {
        setup_test(framework, deployer);
        advance_blocks(framework, 50);
        let effective = pool_config::get_current_batch_id() + 2;
        let over_cap = pool_config::get_settlement_max_age_cap() + 1;
        pool_config::queue_param_update(
            deployer, 12, 5, 3, 2, 2, 3,
            over_cap,        // settlement_max_age above the hard cap
            over_cap,        // rushed_grace (R54 satisfied so the cap fires)
            effective,
        );
    }

    // H6/H7 pinning: init defaults satisfy floor AND cap.
    #[test(framework = @0x1, deployer = @deadmkt)]
    fun test_h6_settlement_max_age_default_within_bounds(
        framework: &signer, deployer: &signer,
    ) {
        setup_test(framework, deployer);
        let v = pool_config::get_settlement_max_age();
        assert!(v >= 10 && v <= pool_config::get_settlement_max_age_cap(), 5200);
        assert!(pool_config::get_report_window_batches() > 0, 5201);
    }
}
