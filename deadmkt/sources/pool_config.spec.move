/// pool_config.move -- Formal Specification
///
/// Invariants, pre/post conditions, and abort conditions for all
/// consensus-critical pool configuration logic.
spec deadmkt::pool_config {

    // ================================================================
    // Module-level invariants
    // ================================================================

    spec module {
        // Phase blocks must always sum to blocks_per_batch.
        // CONSENSUS CRITICAL -- if violated, nodes disagree on batch boundaries.
        invariant [global] exists<BatchParams>(@deadmkt) ==>
            global<BatchParams>(@deadmkt).blocks_per_batch ==
                global<BatchParams>(@deadmkt).commit_blocks +
                global<BatchParams>(@deadmkt).reveal_blocks +
                global<BatchParams>(@deadmkt).match_blocks +
                global<BatchParams>(@deadmkt).swap_blocks;

        invariant [global] exists<BatchParams>(@deadmkt) ==>
            global<BatchParams>(@deadmkt).commit_blocks >= 1;
        invariant [global] exists<BatchParams>(@deadmkt) ==>
            global<BatchParams>(@deadmkt).reveal_blocks >= 1;
        invariant [global] exists<BatchParams>(@deadmkt) ==>
            global<BatchParams>(@deadmkt).match_blocks >= 1;
        invariant [global] exists<BatchParams>(@deadmkt) ==>
            global<BatchParams>(@deadmkt).swap_blocks >= 1;

        invariant [global] exists<BatchParams>(@deadmkt) ==>
            global<BatchParams>(@deadmkt).blocks_per_batch >= 4;

        // Pool count floor: prevents division by zero in assignment
        invariant [global] exists<PoolConfig>(@deadmkt) ==>
            global<PoolConfig>(@deadmkt).num_pools >= 1;

        // H1 (2026-07-06): the old "admin_address != @0x0" invariant is
        // GONE BY DESIGN -- @0x0 is the keyburn sentinel; admin == @0x0 IS
        // the burned state (propose_admin_transfer rejects @0x0 and
        // confirm_admin_transfer asserts the admin is not the sentinel, so
        // only burn_admin writes it).

        // H7 spec pin: REPORT_WINDOW_BATCHES (K) floor. The ONE constant
        // coupling report acceptance (settlement) and the burn quiet gate
        // (exits) -- H7 lemma (c)'s partition rests on both reading this
        // single value. Cap pinned after AOE5-M calibration.
        invariant REPORT_WINDOW_BATCHES > 0;

        // H6 spec pin: the settlement_max_age Exit-guarantee cap is itself
        // positive and above the enforced floor (10).
        invariant SETTLEMENT_MAX_AGE_CAP >= 10;
    }

    // ================================================================
    // init_module
    // ================================================================

    spec init_module(deployer: &signer) {
        let deployer_addr = signer::address_of(deployer);

        requires !exists<BatchParams>(@deadmkt);
        requires !exists<BatchEpoch>(@deadmkt);
        requires !exists<PoolConfig>(@deadmkt);
        requires !exists<PauseState>(@deadmkt);
        requires !exists<AdminConfig>(@deadmkt);
        requires !exists<HeartbeatRegistry>(@deadmkt);

        ensures exists<BatchParams>(@deadmkt);
        ensures exists<BatchEpoch>(@deadmkt);
        ensures exists<PoolConfig>(@deadmkt);
        ensures exists<PauseState>(@deadmkt);
        ensures exists<AdminConfig>(@deadmkt);
        ensures exists<HeartbeatRegistry>(@deadmkt);

        // Default batch params (PC1, 2026-05-22): 20 = 6 + 8 + 2 + 4
        ensures global<BatchParams>(@deadmkt).blocks_per_batch == 20;
        ensures global<BatchParams>(@deadmkt).commit_blocks == 6;
        ensures global<BatchParams>(@deadmkt).reveal_blocks == 8;
        ensures global<BatchParams>(@deadmkt).match_blocks == 2;
        ensures global<BatchParams>(@deadmkt).swap_blocks == 4;
        ensures global<BatchParams>(@deadmkt).commits_per_batch == 3;
        ensures global<BatchParams>(@deadmkt).settlement_max_age == 30;   // R54
        ensures global<BatchParams>(@deadmkt).rushed_grace_batches == 30; // R54: == settlement_max_age

        ensures global<PoolConfig>(@deadmkt).num_pools == 1;
        ensures global<PoolConfig>(@deadmkt).target_pool_size == 320;   // PC1
        ensures global<PoolConfig>(@deadmkt).split_threshold == 440;    // PC1
        ensures global<PoolConfig>(@deadmkt).merge_threshold == 200;    // PC1
        ensures global<PoolConfig>(@deadmkt).live_nft_count == 0;
        ensures global<PoolConfig>(@deadmkt).pending_new_num_pools == 0;

        ensures global<PauseState>(@deadmkt).is_paused == false;
        ensures global<AdminConfig>(@deadmkt).admin_address == deployer_addr;
        ensures !exists<PendingParamUpdate>(deployer_addr);
        ensures global<BatchEpoch>(@deadmkt).anchor_batch_id == 0;

        // Heartbeat defaults (PC1: timeout 50 -> 500)
        ensures global<HeartbeatRegistry>(@deadmkt).timeout_batches == 500;
        ensures global<HeartbeatRegistry>(@deadmkt).recommended_interval == 10;
        ensures global<HeartbeatRegistry>(@deadmkt).sweep_cursor == 0;
        ensures global<HeartbeatRegistry>(@deadmkt).sweep_batch_size == 50;
        // Invariant: timeout >= 2 * interval (500 >= 2 * 10)
    }

    // ================================================================
    // pause_all / unpause_all
    // ================================================================

    spec pause_all(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);
        let pause = global<PauseState>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if pause.is_paused with std::error::invalid_state(E_ALREADY_PAUSED);

        ensures global<PauseState>(@deadmkt).is_paused == true;
        ensures global<PauseState>(@deadmkt).paused_by == admin_addr;
    }

    spec unpause_all(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);
        let pause = global<PauseState>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if !pause.is_paused with std::error::invalid_state(E_NOT_PAUSED);

        ensures global<PauseState>(@deadmkt).is_paused == false;
    }

    // ================================================================
    // queue_param_update
    //
    // PendingParamUpdate is stored at admin's address (move_to
    // requires signer). All exists/borrow/move_from checks use
    // admin_addr consistently -- including maybe_apply_pending_params,
    // which looks up admin_addr via AdminConfig.
    // ================================================================

    spec queue_param_update(
        admin: &signer,
        blocks_per_batch: u64,
        commit_blocks: u64,
        reveal_blocks: u64,
        match_blocks: u64,
        swap_blocks: u64,
        commits_per_batch: u64,
        settlement_max_age: u64,
        rushed_grace_batches: u64,
        effective_at_batch: u64,
    ) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if exists<PendingParamUpdate>(admin_addr) with std::error::already_exists(E_UPDATE_ALREADY_PENDING);

        aborts_if blocks_per_batch < 4 with std::error::invalid_argument(E_BLOCKS_TOO_LOW);
        aborts_if commit_blocks + reveal_blocks + match_blocks + swap_blocks != blocks_per_batch
            with std::error::invalid_argument(E_PHASE_SUM_MISMATCH);
        aborts_if commit_blocks < 1 with std::error::invalid_argument(E_PHASE_TOO_SHORT);
        aborts_if reveal_blocks < 1 with std::error::invalid_argument(E_PHASE_TOO_SHORT);
        aborts_if match_blocks < 1 with std::error::invalid_argument(E_PHASE_TOO_SHORT);
        aborts_if swap_blocks < 1 with std::error::invalid_argument(E_PHASE_TOO_SHORT);
        aborts_if commits_per_batch < 1 with std::error::invalid_argument(E_COMMITS_TOO_LOW);
        aborts_if settlement_max_age < 10 with std::error::invalid_argument(E_SETTLEMENT_AGE_TOO_LOW);
        aborts_if rushed_grace_batches < settlement_max_age with std::error::invalid_argument(E_GRACE_TOO_LOW); // R54

        ensures exists<PendingParamUpdate>(admin_addr);
        ensures global<BatchParams>(@deadmkt) == old(global<BatchParams>(@deadmkt));
    }

    // ================================================================
    // cancel_param_update
    // ================================================================

    spec cancel_param_update(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if !exists<PendingParamUpdate>(admin_addr) with std::error::not_found(E_NO_PENDING_UPDATE);

        ensures !exists<PendingParamUpdate>(admin_addr);
        ensures global<BatchParams>(@deadmkt) == old(global<BatchParams>(@deadmkt));
    }

    // ================================================================
    // maybe_apply_pending_params (internal)
    //
    // Looks up admin address via AdminConfig, then checks
    // exists<PendingParamUpdate>(admin_addr).
    // When current_batch >= pending.effective_at_batch:
    //   - BatchParams updated to pending.new_params
    //   - BatchEpoch re-anchored
    //   - PendingParamUpdate destroyed at admin_addr
    // Otherwise: no state change.
    // ================================================================

    // ================================================================
    // auto_adjust_pools
    //
    // Pending pool adjustments are stored inline in PoolConfig:
    //   pending_new_num_pools: u64  (0 = no pending adjustment)
    //   pending_effective_batch: u64
    //   pending_live_snapshot: u64
    //
    // This avoids the signer requirement -- auto_adjust_pools already
    // borrows PoolConfig mutably, so it writes directly to these fields.
    //
    // Logic:
    //   - Return early if paused or in cooldown
    //   - If live_nft_count > split_threshold * num_pools: queue split
    //   - If live_nft_count < merge_threshold * (num_pools - 1)
    //     and num_pools > 1: queue merge
    //   - Floor: num_pools >= 1 always
    //   - Emit PoolAdjustmentQueued event
    //
    // maybe_apply_pending_pool_adjustment reads these inline fields.
    // ================================================================

    // ================================================================
    // cancel_pool_adjustment
    //
    // Clears inline pending fields (sets pending_new_num_pools = 0).
    // ================================================================

    spec cancel_pool_adjustment(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if global<PoolConfig>(@deadmkt).pending_new_num_pools == 0
            with std::error::not_found(E_NO_PENDING_POOL_ADJUSTMENT);

        ensures global<PoolConfig>(@deadmkt).pending_new_num_pools == 0;
        ensures global<PoolConfig>(@deadmkt).num_pools == old(global<PoolConfig>(@deadmkt).num_pools);
    }

    // ================================================================
    // update_pool_sizing
    //
    // Admin updates pool sizing parameters immediately.
    // split_threshold > target_pool_size > merge_threshold.
    // ================================================================

    spec update_pool_sizing(
        admin: &signer,
        target_pool_size: u64,
        split_threshold: u64,
        merge_threshold: u64,
        adjustment_cooldown: u64,
    ) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if target_pool_size < 1;
        aborts_if split_threshold <= target_pool_size;
        aborts_if merge_threshold >= target_pool_size;
        aborts_if adjustment_cooldown < 1;

        ensures global<PoolConfig>(@deadmkt).target_pool_size == target_pool_size;
        ensures global<PoolConfig>(@deadmkt).split_threshold == split_threshold;
        ensures global<PoolConfig>(@deadmkt).merge_threshold == merge_threshold;
        ensures global<PoolConfig>(@deadmkt).adjustment_cooldown == adjustment_cooldown;
    }

    // ================================================================
    // reset_batch_epoch
    // ================================================================

    spec reset_batch_epoch(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);
        let pause = global<PauseState>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if !pause.is_paused with std::error::invalid_state(E_NOT_PAUSED);

        ensures global<BatchEpoch>(@deadmkt).anchor_batch_id == 0;
    }

    // ================================================================
    // Admin transfer (two-step)
    // ================================================================

    spec propose_admin_transfer(admin: &signer, new_admin: address) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if new_admin == @0x0 || new_admin == config.admin_address
            with std::error::invalid_argument(E_INVALID_NEW_ADMIN);
        aborts_if exists<PendingAdminTransfer>(admin_addr)
            with std::error::already_exists(E_PENDING_TRANSFER_EXISTS);

        ensures global<AdminConfig>(@deadmkt).admin_address == old(global<AdminConfig>(@deadmkt).admin_address);
        ensures exists<PendingAdminTransfer>(admin_addr);
    }

    spec confirm_admin_transfer(new_admin: &signer) {
        let new_admin_addr = signer::address_of(new_admin);
        let config = global<AdminConfig>(@deadmkt);
        let old_admin = config.admin_address;

        aborts_if !exists<PendingAdminTransfer>(old_admin) with std::error::not_found(E_NO_PENDING_TRANSFER);
        aborts_if global<PendingAdminTransfer>(old_admin).new_admin != new_admin_addr
            with std::error::permission_denied(E_NOT_PROPOSED_ADMIN);

        ensures global<AdminConfig>(@deadmkt).admin_address == new_admin_addr;
        ensures !exists<PendingAdminTransfer>(old_admin);
    }

    spec cancel_admin_transfer(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);

        aborts_if admin_addr != config.admin_address with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if !exists<PendingAdminTransfer>(admin_addr) with std::error::not_found(E_NO_PENDING_TRANSFER);

        ensures !exists<PendingAdminTransfer>(admin_addr);
        ensures global<AdminConfig>(@deadmkt).admin_address == old(global<AdminConfig>(@deadmkt).admin_address);
    }

    // ================================================================
    // Friend functions
    // ================================================================

    spec increment_live_nft_count() {
        ensures global<PoolConfig>(@deadmkt).live_nft_count ==
            old(global<PoolConfig>(@deadmkt).live_nft_count) + 1;
    }

    spec decrement_live_nft_count() {
        aborts_if global<PoolConfig>(@deadmkt).live_nft_count == 0;
        ensures global<PoolConfig>(@deadmkt).live_nft_count ==
            old(global<PoolConfig>(@deadmkt).live_nft_count) - 1;
    }

    // R50: Called by settlement::report_commit_violation.
    // Adds nft_id to BlockedRegistry with enforcement_at_batch.
    spec add_block_record(
        nft_id: u64,
        reporter: address,
        batch_id: u64,
        pool_id: u64,
        blocked_at_batch: u64,
        enforcement_at_batch: u64,
        commit_count: u64,
    ) {
        aborts_if !exists<BlockedRegistry>(@deadmkt);
    }

    // R50: Called by settlement::unblock_nft.
    // Removes nft_id from BlockedRegistry.
    spec remove_block_record(nft_id: u64) {
        aborts_if !exists<BlockedRegistry>(@deadmkt);
    }

    // ================================================================
    // Entry: auto_adjust_pools (R59)
    //
    // Called by Supra Automation every block. Triggers lazy application
    // of pending param updates and pool adjustments, then evaluates
    // whether to queue a split/merge based on live_nft_count.
    // ================================================================

    spec auto_adjust_pools() {
        aborts_if !exists<PoolConfig>(@deadmkt);
        aborts_if !exists<BatchParams>(@deadmkt);
        aborts_if !exists<BatchEpoch>(@deadmkt);
        aborts_if !exists<PauseState>(@deadmkt);
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        // Phase 1: Sweep dead heartbeats, decrement live_nft_count
        // Phase 2: Lazy apply pending changes, evaluate split/merge
        // Floor: num_pools never drops below 1
        ensures global<PoolConfig>(@deadmkt).num_pools >= 1;
    }

    // ================================================================
    // View functions
    // ================================================================

    spec get_batch_params(): BatchParams {
        aborts_if !exists<BatchParams>(@deadmkt);
    }

    spec get_batch_epoch(): (u64, u64) {
        aborts_if !exists<BatchEpoch>(@deadmkt);
    }

    spec get_current_batch_id(): u64 {
        aborts_if !exists<BatchEpoch>(@deadmkt);
        aborts_if !exists<BatchParams>(@deadmkt);
    }

    spec get_num_pools(): u64 {
        aborts_if !exists<PoolConfig>(@deadmkt);
    }

    spec get_live_nft_count(): u64 {
        aborts_if !exists<PoolConfig>(@deadmkt);
    }

    spec get_target_pool_size(): u64 {
        aborts_if !exists<PoolConfig>(@deadmkt);
    }

    spec get_pool_assignment(nft_id: u64, batch_id: u64): u64 {
        aborts_if !exists<PoolConfig>(@deadmkt);
        ensures global<PoolConfig>(@deadmkt).num_pools > 1 ==>
            result < global<PoolConfig>(@deadmkt).num_pools;
        ensures global<PoolConfig>(@deadmkt).num_pools <= 1 ==> result == 0;
    }

    spec is_paused(): bool {
        aborts_if !exists<PauseState>(@deadmkt);
    }

    // should_start_next_batch: returns true if not paused OR
    // current_batch <= pause_after_batch (graceful drain).
    spec should_start_next_batch(): bool {
        aborts_if !exists<PauseState>(@deadmkt);
        aborts_if !exists<BatchParams>(@deadmkt);
        aborts_if !exists<BatchEpoch>(@deadmkt);
    }

    // get_pending_params returns (has_pending, BatchParams, effective_at_batch).
    // Returns (false, current_params, 0) if no pending update.
    spec get_pending_params(): (bool, BatchParams, u64) {
        aborts_if !exists<AdminConfig>(@deadmkt);
    }

    // get_pending_pool_adjustment returns
    // (has_pending, new_num_pools, effective_batch, live_snapshot).
    // Returns (false, 0, 0, 0) if no pending adjustment.
    spec get_pending_pool_adjustment(): (bool, u64, u64, u64) {
        aborts_if !exists<PoolConfig>(@deadmkt);
    }

    // get_admin returns AdminConfig.admin_address.
    spec get_admin(): address {
        aborts_if !exists<AdminConfig>(@deadmkt);
        ensures result == global<AdminConfig>(@deadmkt).admin_address;
    }

    // R59: These call get_batch_params() which triggers lazy application.
    // In view context, simulation returns post-apply values.

    spec get_settlement_max_age(): u64 {
        aborts_if !exists<BatchParams>(@deadmkt);
        aborts_if !exists<BatchEpoch>(@deadmkt);
    }

    spec get_commits_per_batch(): u64 {
        aborts_if !exists<BatchParams>(@deadmkt);
        aborts_if !exists<BatchEpoch>(@deadmkt);
    }

    spec get_rushed_grace_batches(): u64 {
        aborts_if !exists<BatchParams>(@deadmkt);
        aborts_if !exists<BatchEpoch>(@deadmkt);
    }

    spec get_pause_after_batch(): u64 {
        aborts_if !exists<PauseState>(@deadmkt);
    }

    // ================================================================
    // R50: BlockedRegistry view functions
    // ================================================================

    // is_blocked returns true if nft_id is in BlockedRegistry
    // (regardless of grace period status).
    spec is_blocked(nft_id: u64): bool {
        aborts_if !exists<BlockedRegistry>(@deadmkt);
    }

    // is_enforcement_active returns true if nft_id is blocked AND
    // current_batch >= enforcement_at_batch (grace period over).
    // R57: Batch comparison, immune to block time variance.
    // Calls get_current_batch_id() which triggers R59 lazy apply.
    spec is_enforcement_active(nft_id: u64): bool {
        aborts_if !exists<BlockedRegistry>(@deadmkt);
        aborts_if !exists<BatchParams>(@deadmkt);
        aborts_if !exists<BatchEpoch>(@deadmkt);
    }

    // get_block_record returns
    // (reporter, batch_id, pool_id, blocked_at_batch, enforcement_at_batch, commit_count).
    // Aborts if nft_id is not in BlockedRegistry.
    spec get_block_record(nft_id: u64): (address, u64, u64, u64, u64, u64) {
        aborts_if !exists<BlockedRegistry>(@deadmkt);
    }

    // ================================================================
    // Heartbeat: Friend functions
    //
    // record_heartbeat: called by escrow::heartbeat.
    // If NFT is new to the registry, adds to active_nfts and increments
    // live_nft_count. If existing, updates timestamp only.
    //
    // remove_heartbeat: called by escrow::deregister_trader.
    // If NFT is in registry, removes and decrements live_nft_count.
    // If not in registry (already reaped), no-op. Prevents double decrement.
    // ================================================================

    spec record_heartbeat(nft_id: u64) {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        aborts_if !exists<BatchParams>(@deadmkt);
        aborts_if !exists<BatchEpoch>(@deadmkt);
        aborts_if !exists<PoolConfig>(@deadmkt);

        // If new entry: count increments
        // If existing entry: count unchanged
        ensures global<PoolConfig>(@deadmkt).live_nft_count >=
            old(global<PoolConfig>(@deadmkt).live_nft_count);
    }

    spec remove_heartbeat(nft_id: u64) {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        aborts_if !exists<PoolConfig>(@deadmkt);

        // If entry exists: count decrements
        // If entry doesn't exist (already reaped): count unchanged, no-op
        ensures global<PoolConfig>(@deadmkt).live_nft_count <=
            old(global<PoolConfig>(@deadmkt).live_nft_count);
    }

    // ================================================================
    // Heartbeat: auto_tune_sweep
    //
    // Called by Supra Automation every block. Adjusts sweep_batch_size
    // to maintain ~200 block rotation. Clamped to [10, 5000].
    // No signer required. No-op when size unchanged.
    // ================================================================

    spec auto_tune_sweep() {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);

        ensures global<HeartbeatRegistry>(@deadmkt).sweep_batch_size >= 10;
        ensures global<HeartbeatRegistry>(@deadmkt).sweep_batch_size <= 5000;
    }

    // ================================================================
    // Heartbeat: Admin functions
    //
    // update_heartbeat_timeout: sets timeout_batches.
    //   Cross-validates: timeout >= 2 * interval (E_TIMEOUT_TOO_SHORT).
    //
    // update_heartbeat_interval: sets recommended_interval.
    //   Cross-validates: timeout >= 2 * interval (E_INTERVAL_TOO_HIGH).
    //
    // update_sweep_batch_size: sets sweep_batch_size.
    //   No cross-validation needed.
    // ================================================================

    spec update_heartbeat_timeout(admin: &signer, timeout_batches: u64) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);
        let registry = global<HeartbeatRegistry>(@deadmkt);

        aborts_if admin_addr != config.admin_address
            with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if timeout_batches < 5
            with std::error::invalid_argument(E_BLOCKS_TOO_LOW);
        aborts_if timeout_batches < 2 * registry.recommended_interval
            with std::error::invalid_argument(E_TIMEOUT_TOO_SHORT);

        ensures global<HeartbeatRegistry>(@deadmkt).timeout_batches == timeout_batches;
        // Interval and sweep_batch_size unchanged
        ensures global<HeartbeatRegistry>(@deadmkt).recommended_interval ==
            old(global<HeartbeatRegistry>(@deadmkt).recommended_interval);
        ensures global<HeartbeatRegistry>(@deadmkt).sweep_batch_size ==
            old(global<HeartbeatRegistry>(@deadmkt).sweep_batch_size);
    }

    spec update_heartbeat_interval(admin: &signer, recommended_interval: u64) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);
        let registry = global<HeartbeatRegistry>(@deadmkt);

        aborts_if admin_addr != config.admin_address
            with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if recommended_interval < 1
            with std::error::invalid_argument(E_BLOCKS_TOO_LOW);
        aborts_if registry.timeout_batches < 2 * recommended_interval
            with std::error::invalid_argument(E_INTERVAL_TOO_HIGH);

        ensures global<HeartbeatRegistry>(@deadmkt).recommended_interval == recommended_interval;
        // Timeout and sweep_batch_size unchanged
        ensures global<HeartbeatRegistry>(@deadmkt).timeout_batches ==
            old(global<HeartbeatRegistry>(@deadmkt).timeout_batches);
        ensures global<HeartbeatRegistry>(@deadmkt).sweep_batch_size ==
            old(global<HeartbeatRegistry>(@deadmkt).sweep_batch_size);
    }

    spec update_sweep_batch_size(admin: &signer, sweep_batch_size: u64) {
        let admin_addr = signer::address_of(admin);
        let config = global<AdminConfig>(@deadmkt);

        aborts_if admin_addr != config.admin_address
            with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if sweep_batch_size < 1
            with std::error::invalid_argument(E_BLOCKS_TOO_LOW);

        ensures global<HeartbeatRegistry>(@deadmkt).sweep_batch_size == sweep_batch_size;
        // Timeout and interval unchanged
        ensures global<HeartbeatRegistry>(@deadmkt).timeout_batches ==
            old(global<HeartbeatRegistry>(@deadmkt).timeout_batches);
        ensures global<HeartbeatRegistry>(@deadmkt).recommended_interval ==
            old(global<HeartbeatRegistry>(@deadmkt).recommended_interval);
    }

    // ================================================================
    // Heartbeat: View functions
    // ================================================================

    spec get_heartbeat_timeout(): u64 {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        ensures result == global<HeartbeatRegistry>(@deadmkt).timeout_batches;
    }

    spec get_recommended_heartbeat_interval(): u64 {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        ensures result == global<HeartbeatRegistry>(@deadmkt).recommended_interval;
    }

    spec get_last_heartbeat(nft_id: u64): u64 {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        // Returns 0 if nft_id not in heartbeats table
    }

    spec is_heartbeat_alive(nft_id: u64): bool {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        aborts_if !exists<BatchParams>(@deadmkt);
        aborts_if !exists<BatchEpoch>(@deadmkt);
        // Returns false if nft_id not in heartbeats table
        // Returns false if current_batch > last_heartbeat + timeout
    }

    spec get_active_heartbeat_count(): u64 {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
    }

    spec get_sweep_cursor(): u64 {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        ensures result == global<HeartbeatRegistry>(@deadmkt).sweep_cursor;
    }

    spec get_sweep_batch_size(): u64 {
        aborts_if !exists<HeartbeatRegistry>(@deadmkt);
        ensures result == global<HeartbeatRegistry>(@deadmkt).sweep_batch_size;
    }
}
