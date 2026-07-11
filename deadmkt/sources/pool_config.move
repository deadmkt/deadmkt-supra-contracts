/// DeadMKT Pool Config -- batch timing, pool sizing, pause state.
module deadmkt::pool_config {

    // ================================================================
    // Imports
    // ================================================================

    use std::signer;
    use std::error;
    use std::bcs;
    use std::vector;

    use supra_framework::timestamp;
    use supra_framework::event;
    use supra_framework::block;

    use aptos_std::table::{Self, Table};

    use std::hash;

    // ================================================================
    // Friends -- enables escrow to call increment/decrement_live_nft_count
    // NOTE: Won't compile standalone. Only resolves in unified package.
    // For standalone testing, comment out and change public(friend) to public.
    // ================================================================

    friend deadmkt::escrow;
    friend deadmkt::settlement;
    friend deadmkt::exits;

    // ================================================================
    // Error codes (SPEC-aligned)
    // ================================================================

    const E_NOT_ADMIN: u64 = 1;
    const E_ALREADY_PAUSED: u64 = 2;
    const E_NOT_PAUSED: u64 = 3;
    const E_UPDATE_ALREADY_PENDING: u64 = 4;
    const E_NO_PENDING_UPDATE: u64 = 5;
    const E_NO_PENDING_POOL_ADJUSTMENT: u64 = 6;
    const E_EFFECTIVE_TOO_SOON: u64 = 7;
    const E_BLOCKS_TOO_LOW: u64 = 8;
    const E_PHASE_SUM_MISMATCH: u64 = 9;
    const E_PHASE_TOO_SHORT: u64 = 10;
    const E_COMMITS_TOO_LOW: u64 = 11;
    const E_SETTLEMENT_AGE_TOO_LOW: u64 = 12;
    const E_GRACE_TOO_LOW: u64 = 13;
    const E_INVALID_NEW_ADMIN: u64 = 14;
    const E_NO_PENDING_TRANSFER: u64 = 15;
    const E_NOT_PROPOSED_ADMIN: u64 = 16;
    const E_TRANSFER_DELAY_NOT_MET: u64 = 17;
    const E_PENDING_TRANSFER_EXISTS: u64 = 18;
    const E_TIMEOUT_TOO_SHORT: u64 = 19;
    const E_INTERVAL_TOO_HIGH: u64 = 20;
    const E_MIN_TRADE_ZERO: u64 = 21;
    const E_LIVE_COUNT_UNDERFLOW: u64 = 22;     // invariant guard: live_nft_count underflow / positivity
    const E_ADMIN_BURNED: u64 = 23;             // H1: admin is the keyburn sentinel
    const E_SETTLEMENT_AGE_TOO_HIGH: u64 = 24;  // H6: settlement_max_age above the hard cap

    // ================================================================
    // Constants
    // ================================================================

    const ADMIN_TRANSFER_DELAY_BATCHES: u64 = 10;

    /// H1: keyburn sentinel (mirrors ops_treasury). One-way: burn_admin
    /// replaces the admin with this address; every admin entry then aborts
    /// E_ADMIN_BURNED.
    const BURNED_ADMIN_SENTINEL: address = @0x0;

    /// H6: hard cap on settlement_max_age -- an EXIT-GUARANTEE parameter
    /// (S1): it bounds the quiet-clock re-stamp window (a counterparty can
    /// settle a member's still-valid signed commitments, refreshing their
    /// stamp, for at most this many batches after the member's LAST signed
    /// commitment; worst-case burn delay = settlement_max_age + K).
    /// PLACEHOLDER 720 batches (~K's scale) pending user calibration at AOE6.
    const SETTLEMENT_MAX_AGE_CAP: u64 = 720;

    // H2: Quiet-period / report window, in batches. The ONE constant read by
    // BOTH report acceptance (settlement::report_commit_violation STEP 3) and
    // the burn quiet gate (exits::burn_trustee_nft) -- coupling them to a
    // single value is what makes the report/burn PARTITION hold: there is no
    // batch in which a report is still acceptable and the burn gate passes
    // (H7 lemma c). Batch-denominated (block height), NOT wall-clock, so
    // burns survive total network death.
    //
    // Hours-scale by design: post-H5 this prices access to the imbalanced
    // remainder of member capital, so it must be a bounded delay, not days.
    //
    // PLACEHOLDER VALUE pending the AOE5-M measurement pass:
    //   REPORT_WINDOW_BATCHES = target_hours / measured_batch_duration.
    // At the init default of 20 blocks/batch and ~1s blocks, 720 batches is
    // roughly 4 hours. Calibrate before the AOE6 package freeze.
    // Floor: 0 < K (spec pin + pinning unit test; no update path exists).
    const REPORT_WINDOW_BATCHES: u64 = 720;

    /// Gossip wire protocol version. Nodes compare this against their local
    /// PROTOCOL_VERSION on startup. Mismatch = node binary is out of date.
    /// Bump when GossipMessage enum or settlement ABI changes in a breaking way.
    const PROTOCOL_VERSION: u64 = 1;

    // ================================================================
    // Resources
    // ================================================================

    /// Batch cycle timing parameters. CONSENSUS CRITICAL.
    struct BatchParams has key, copy, drop, store {
        blocks_per_batch: u64,
        commit_blocks: u64,
        reveal_blocks: u64,
        match_blocks: u64,
        swap_blocks: u64,
        commits_per_batch: u64,
        rushed_grace_batches: u64,
        settlement_max_age: u64,
    }
    // INVARIANT: blocks_per_batch == commit + reveal + match + swap

    /// Epoch anchor for monotonic batch_id computation.
    /// batch_id = anchor_batch_id + (block_height - anchor_block) / blocks_per_batch
    struct BatchEpoch has key {
        anchor_block: u64,
        anchor_batch_id: u64,
    }

    /// Pool sizing, live trader count, and embedded pending pool adjustment.
    ///
    /// Pending adjustment is embedded (not a separate resource) because
    /// auto_adjust_pools() has no signer -- called by Supra Automation.
    struct PoolConfig has key {
        num_pools: u64,
        target_pool_size: u64,
        split_threshold: u64,
        merge_threshold: u64,
        adjustment_cooldown: u64,
        last_adjustment_batch: u64,
        live_nft_count: u64,
        // Embedded pending pool adjustment
        has_pending_adjustment: bool,
        pending_new_num_pools: u64,
        pending_effective_at_batch: u64,
        pending_snapshot: u64,
        pending_queued_at: u64,
    }

    /// System pause state.
    struct PauseState has key {
        is_paused: bool,
        pause_after_batch: u64,
        paused_by: address,
        paused_at: u64,
    }

    /// Queued parameter change (at most one at a time).
    /// Stored at admin's address (admin has signer).
    struct PendingParamUpdate has key {
        new_params: BatchParams,
        effective_at_batch: u64,
        queued_by: address,
        queued_at: u64,
    }

    /// Admin address.
    struct AdminConfig has key {
        admin_address: address,
    }

    /// Pending two-step admin transfer. Stored at current admin's address.
    struct PendingAdminTransfer has key {
        new_admin: address,
        confirm_after_batch: u64,
        proposed_at: u64,
    }

    // R50: Blocked NFT registry -- commit violation enforcement.
    // Lives in pool_config to avoid circular dependency (escrow<->settlement).
    // Settlement writes via friend functions; escrow reads via public views.
    struct BlockedRegistry has key {
        records: Table<u64, BlockRecord>,
    }

    struct BlockRecord has store, copy, drop {
        reporter: address,
        batch_id: u64,
        pool_id: u64,
        blocked_at_batch: u64,
        enforcement_at_batch: u64,
        commit_count: u64,
    }

    // H2: last-settled-batch stamps -- the quiet clock's state. Written by
    // settlement::settle_match for BOTH parties (friend); read by the exits
    // burn gate. Heartbeats, deposits and claims do NOT write this stamp:
    // staying alive while quiet-clocking toward exit is intended. An absent
    // stamp reads as quiet (a never-settled member may burn -- W2).
    struct SettlementStamps has key {
        stamps: Table<u64, u64>,          // nft_id -> batch id of last settle_match participation
    }

    /// Heartbeat liveness registry. Tracks which NFTs have active heartbeats.
    /// Sweep logic in auto_adjust_pools reaps entries that exceed timeout.
    struct HeartbeatRegistry has key {
        heartbeats: Table<u64, u64>,      // nft_id -> last_heartbeat_batch
        active_nfts: vector<u64>,         // iterable list of NFTs with heartbeats
        timeout_batches: u64,             // batches before assumed dead (default 50)
        recommended_interval: u64,        // on-chain heartbeat interval (default 10)
        sweep_cursor: u64,                // partial sweep position in active_nfts
        sweep_batch_size: u64,            // entries checked per block (default 50)
    }

    /// Global trade minimum. Enforced in settlement (fill_quantity) and
    /// token minting (each token amount). Single source of truth --
    /// replaces per-pair min_quantity as the authoritative floor.
    struct TradeConfig has key {
        min_trade_quantity: u64,  // raw token units (5 decimals). 0 = no minimum.
    }

    // ================================================================
    // Events
    // ================================================================

    #[event]
    struct PauseQueued has drop, store {
        effective_after_batch: u64,
        paused_by: address,
        timestamp: u64,
    }

    #[event]
    struct Unpaused has drop, store {
        resumed_by: address,
        timestamp: u64,
    }

    #[event]
    struct ParameterChangeQueued has drop, store {
        new_params: BatchParams,
        effective_at_batch: u64,
        queued_by: address,
        timestamp: u64,
    }

    #[event]
    struct ParameterChangeApplied has drop, store {
        new_params: BatchParams,
        effective_at_batch: u64,
        timestamp: u64,
    }

    #[event]
    struct ParameterChangeCancelled has drop, store {
        cancelled_by: address,
        timestamp: u64,
    }

    #[event]
    struct PoolAdjustmentQueued has drop, store {
        old_count: u64,
        new_count: u64,
        live_nft_count: u64,
        effective_at_batch: u64,
    }

    #[event]
    struct PoolAdjusted has drop, store {
        action: u8,
        old_count: u64,
        new_count: u64,
        live_nft_count: u64,
        effective_at_batch: u64,
    }

    #[event]
    struct PoolAdjustmentCancelled has drop, store {
        cancelled_by: address,
        timestamp: u64,
    }

    #[event]
    struct PoolSizingUpdated has drop, store {
        target_pool_size: u64,
        split_threshold: u64,
        merge_threshold: u64,
        adjustment_cooldown: u64,
        updated_by: address,
        timestamp: u64,
    }

    #[event]
    struct AdminTransferProposed has drop, store {
        proposed_admin: address,
        proposed_by: address,
        confirm_after_batch: u64,
    }

    #[event]
    struct AdminTransferred has drop, store {
        old_admin: address,
        new_admin: address,
    }

    #[event]
    struct AdminTransferCancelled has drop, store {
        cancelled_by: address,
        timestamp: u64,
    }

    #[event]
    /// H1 keyburn: the pool_config admin was replaced with the sentinel.
    struct AdminKeyBurned has drop, store {
        previous_admin: address,
        timestamp: u64,
    }

    #[event]
    struct BatchEpochReset has drop, store {
        anchor_block: u64,
        anchor_batch_id: u64,
        timestamp: u64,
    }

    #[event]
    struct HeartbeatExpired has drop, store {
        nft_id: u64,
        last_heartbeat_batch: u64,
        expired_at_batch: u64,
    }

    #[event]
    struct SweepAutoTuned has drop, store {
        active_count: u64,
        new_sweep_batch_size: u64,
    }

    #[event]
    struct HeartbeatConfigUpdated has drop, store {
        timeout_batches: u64,
        recommended_interval: u64,
        sweep_batch_size: u64,
        updated_by: address,
        timestamp: u64,
    }

    #[event]
    struct TradeConfigUpdated has drop, store {
        min_trade_quantity: u64,
        updated_by: address,
        timestamp: u64,
    }

    // ================================================================
    // init_module
    // ================================================================

    fun init_module(deployer: &signer) {
        let deployer_addr = signer::address_of(deployer);
        let current_block = block::get_current_block_height();

        // H6: floors fire at BOTH init and update (the Exit-guarantee cap
        // on settlement_max_age plus the existing R54 relation).
        let init_settlement_max_age = 30;   // R54: raised from 10 after testnet log analysis
        let init_rushed_grace = 30;         // R54: must >= settlement_max_age
        assert!(init_settlement_max_age <= SETTLEMENT_MAX_AGE_CAP,
            error::invalid_argument(E_SETTLEMENT_AGE_TOO_HIGH));
        assert!(init_rushed_grace >= init_settlement_max_age,
            error::invalid_argument(E_GRACE_TOO_LOW));

        move_to(deployer, BatchParams {
            blocks_per_batch: 20,
            commit_blocks: 6,
            reveal_blocks: 8,
            match_blocks: 2,
            swap_blocks: 4,
            commits_per_batch: 3,
            settlement_max_age: init_settlement_max_age,
            rushed_grace_batches: init_rushed_grace,
        });

        move_to(deployer, BatchEpoch {
            anchor_block: current_block,
            anchor_batch_id: 0,
        });

        // PC1 (2026-05-22): init_module defaults now reflect mainnet
        // production targets. Previous values (1300/1800/800/10) were
        // placeholders that every deploy overrode via update_pool_sizing.
        // The production target is target=320 (pools split around 440-trustee
        // mark, merge below 200), with a 2-batch cooldown for quicker
        // re-sharding.
        move_to(deployer, PoolConfig {
            num_pools: 1,
            target_pool_size: 320,
            split_threshold: 440,
            merge_threshold: 200,
            adjustment_cooldown: 2,
            last_adjustment_batch: 0,
            live_nft_count: 0,
            has_pending_adjustment: false,
            pending_new_num_pools: 0,
            pending_effective_at_batch: 0,
            pending_snapshot: 0,
            pending_queued_at: 0,
        });

        move_to(deployer, PauseState {
            is_paused: false,
            pause_after_batch: 0,
            paused_by: @0x0,
            paused_at: 0,
        });

        move_to(deployer, AdminConfig {
            admin_address: deployer_addr,
        });

        move_to(deployer, BlockedRegistry {
            records: table::new(),
        });

        move_to(deployer, SettlementStamps {
            stamps: table::new(),
        });

        // PC1: timeout_batches bumped from 50 to 500 to match the
        // production-target heartbeat window used in every DMKT12+ deploy.
        // recommended_interval stays at 10 per the PC1 spec (the runbook
        // bumps it to 100 post-deploy; spec didn't mandate the init
        // change). Invariant: timeout >= 2 * interval (500 >= 20, OK).
        move_to(deployer, HeartbeatRegistry {
            heartbeats: table::new(),
            active_nfts: vector::empty(),
            timeout_batches: 500,
            recommended_interval: 10,
            sweep_cursor: 0,
            sweep_batch_size: 50,
        });

        move_to(deployer, TradeConfig {
            min_trade_quantity: 0,  // 0 = no minimum (testnet default)
        });
    }

    // ================================================================
    // Internal: batch_id computation (raw -- no lazy application)
    // ================================================================

    fun compute_batch_id_raw(): u64 acquires BatchEpoch, BatchParams {
        let epoch = borrow_global<BatchEpoch>(@deadmkt);
        let params = borrow_global<BatchParams>(@deadmkt);
        let current_block = block::get_current_block_height();

        if (current_block < epoch.anchor_block) {
            return epoch.anchor_batch_id
        };

        let blocks_since = current_block - epoch.anchor_block;
        epoch.anchor_batch_id + (blocks_since / params.blocks_per_batch)
    }

    // ================================================================
    // Internal: R59 lazy application of pending changes
    // ================================================================

    /// Apply pending param update if its batch has arrived.
    fun maybe_apply_pending_params() acquires AdminConfig, BatchParams, BatchEpoch, PendingParamUpdate {
        let admin_addr = borrow_global<AdminConfig>(@deadmkt).admin_address;
        if (!exists<PendingParamUpdate>(admin_addr)) return;

        let current_batch = compute_batch_id_raw();
        let pending = borrow_global<PendingParamUpdate>(admin_addr);

        if (current_batch >= pending.effective_at_batch) {
            let new_params = pending.new_params;
            let effective_batch = pending.effective_at_batch;

            let params = borrow_global_mut<BatchParams>(@deadmkt);
            *params = new_params;

            let epoch = borrow_global_mut<BatchEpoch>(@deadmkt);
            epoch.anchor_block = block::get_current_block_height();
            epoch.anchor_batch_id = effective_batch;

            let PendingParamUpdate {
                new_params: _,
                effective_at_batch: _,
                queued_by: _,
                queued_at: _,
            } = move_from<PendingParamUpdate>(admin_addr);

            event::emit(ParameterChangeApplied {
                new_params,
                effective_at_batch: effective_batch,
                timestamp: timestamp::now_seconds(),
            });
        };
    }

    /// Apply pending pool adjustment if its batch has arrived.
    fun maybe_apply_pending_pool_adjustment() acquires BatchParams, BatchEpoch, PoolConfig {
        let pool = borrow_global_mut<PoolConfig>(@deadmkt);
        if (!pool.has_pending_adjustment) return;

        let current_batch = compute_batch_id_raw();
        if (current_batch >= pool.pending_effective_at_batch) {
            let old_count = pool.num_pools;
            let new_num = pool.pending_new_num_pools;
            let snapshot = pool.pending_snapshot;
            let effective_batch = pool.pending_effective_at_batch;

            pool.num_pools = new_num;
            pool.has_pending_adjustment = false;
            pool.pending_new_num_pools = 0;
            pool.pending_effective_at_batch = 0;
            pool.pending_snapshot = 0;
            pool.pending_queued_at = 0;

            let action: u8 = if (new_num > old_count) { 0 } else { 1 };

            event::emit(PoolAdjusted {
                action,
                old_count,
                new_count: new_num,
                live_nft_count: snapshot,
                effective_at_batch: effective_batch,
            });
        };
    }

    // ================================================================
    // Entry: Pause / Unpause
    // ================================================================

    public entry fun pause_all(
        admin: &signer,
    ) acquires AdminConfig, PauseState, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));

        let pause = borrow_global_mut<PauseState>(@deadmkt);
        assert!(!pause.is_paused, error::invalid_state(E_ALREADY_PAUSED));

        maybe_apply_pending_params();
        maybe_apply_pending_pool_adjustment();

        let current_batch = compute_batch_id_raw();
        let now = timestamp::now_seconds();

        pause.is_paused = true;
        pause.pause_after_batch = current_batch;
        pause.paused_by = admin_addr;
        pause.paused_at = now;

        event::emit(PauseQueued {
            effective_after_batch: current_batch,
            paused_by: admin_addr,
            timestamp: now,
        });
    }

    public entry fun unpause_all(
        admin: &signer,
    ) acquires AdminConfig, PauseState {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));

        let pause = borrow_global_mut<PauseState>(@deadmkt);
        assert!(pause.is_paused, error::invalid_state(E_NOT_PAUSED));

        pause.is_paused = false;

        event::emit(Unpaused {
            resumed_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // ================================================================
    // Entry: Batch parameter management
    // ================================================================

    public entry fun queue_param_update(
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
    ) acquires AdminConfig, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));
        assert!(
            !exists<PendingParamUpdate>(admin_addr),
            error::already_exists(E_UPDATE_ALREADY_PENDING)
        );

        maybe_apply_pending_params();
        maybe_apply_pending_pool_adjustment();

        let current_batch = compute_batch_id_raw();
        assert!(
            effective_at_batch >= current_batch + 2,
            error::invalid_argument(E_EFFECTIVE_TOO_SOON)
        );

        // Validate new params
        assert!(blocks_per_batch >= 4, error::invalid_argument(E_BLOCKS_TOO_LOW));
        assert!(
            commit_blocks + reveal_blocks + match_blocks + swap_blocks == blocks_per_batch,
            error::invalid_argument(E_PHASE_SUM_MISMATCH)
        );
        assert!(commit_blocks >= 1, error::invalid_argument(E_PHASE_TOO_SHORT));
        assert!(reveal_blocks >= 1, error::invalid_argument(E_PHASE_TOO_SHORT));
        assert!(match_blocks >= 1, error::invalid_argument(E_PHASE_TOO_SHORT));
        assert!(swap_blocks >= 1, error::invalid_argument(E_PHASE_TOO_SHORT));
        assert!(commits_per_batch >= 1, error::invalid_argument(E_COMMITS_TOO_LOW));
        assert!(settlement_max_age >= 10, error::invalid_argument(E_SETTLEMENT_AGE_TOO_LOW));
        // H6: Exit-guarantee cap (S1) -- settlement_max_age bounds the
        // quiet-clock re-stamp window, so it must be capped or a fossilized
        // config could stretch the worst-case exit delay unboundedly.
        // init default (30) satisfies the cap by inspection + pinning test.
        assert!(settlement_max_age <= SETTLEMENT_MAX_AGE_CAP,
            error::invalid_argument(E_SETTLEMENT_AGE_TOO_HIGH));
        // R54: rushed withdrawal must not execute before in-flight settlements land
        assert!(
            rushed_grace_batches >= settlement_max_age,
            error::invalid_argument(E_GRACE_TOO_LOW)
        );

        let new_params = BatchParams {
            blocks_per_batch,
            commit_blocks,
            reveal_blocks,
            match_blocks,
            swap_blocks,
            commits_per_batch,
            settlement_max_age,
            rushed_grace_batches,
        };

        move_to(admin, PendingParamUpdate {
            new_params,
            effective_at_batch,
            queued_by: admin_addr,
            queued_at: timestamp::now_seconds(),
        });

        event::emit(ParameterChangeQueued {
            new_params,
            effective_at_batch,
            queued_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    public entry fun cancel_param_update(
        admin: &signer,
    ) acquires AdminConfig, PendingParamUpdate {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));
        assert!(
            exists<PendingParamUpdate>(admin_addr),
            error::not_found(E_NO_PENDING_UPDATE)
        );

        let PendingParamUpdate {
            new_params: _,
            effective_at_batch: _,
            queued_by: _,
            queued_at: _,
        } = move_from<PendingParamUpdate>(admin_addr);

        event::emit(ParameterChangeCancelled {
            cancelled_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    public entry fun cancel_pool_adjustment(
        admin: &signer,
    ) acquires AdminConfig, PoolConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));

        let pool = borrow_global_mut<PoolConfig>(@deadmkt);
        assert!(pool.has_pending_adjustment, error::not_found(E_NO_PENDING_POOL_ADJUSTMENT));

        pool.has_pending_adjustment = false;
        pool.pending_new_num_pools = 0;
        pool.pending_effective_at_batch = 0;
        pool.pending_snapshot = 0;
        pool.pending_queued_at = 0;

        event::emit(PoolAdjustmentCancelled {
            cancelled_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Update pool sizing parameters (admin only). Takes effect immediately.
    /// Use to adjust mitosis thresholds without redeploying.
    public entry fun update_pool_sizing(
        admin: &signer,
        target_pool_size: u64,
        split_threshold: u64,
        merge_threshold: u64,
        adjustment_cooldown: u64,
    ) acquires AdminConfig, PoolConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));

        assert!(target_pool_size >= 1, error::invalid_argument(E_BLOCKS_TOO_LOW));
        assert!(split_threshold > target_pool_size, error::invalid_argument(E_BLOCKS_TOO_LOW));
        assert!(merge_threshold < target_pool_size, error::invalid_argument(E_BLOCKS_TOO_LOW));
        assert!(adjustment_cooldown >= 1, error::invalid_argument(E_BLOCKS_TOO_LOW));

        let pool = borrow_global_mut<PoolConfig>(@deadmkt);
        pool.target_pool_size = target_pool_size;
        pool.split_threshold = split_threshold;
        pool.merge_threshold = merge_threshold;
        pool.adjustment_cooldown = adjustment_cooldown;

        event::emit(PoolSizingUpdated {
            target_pool_size,
            split_threshold,
            merge_threshold,
            adjustment_cooldown,
            updated_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Reset the batch epoch. System must be paused.
    /// WARNING: R61: Invalidates ALL in-flight settlements.
    public entry fun reset_batch_epoch(
        admin: &signer,
    ) acquires AdminConfig, PauseState, BatchEpoch {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));

        let pause = borrow_global<PauseState>(@deadmkt);
        assert!(pause.is_paused, error::invalid_state(E_NOT_PAUSED));

        let epoch = borrow_global_mut<BatchEpoch>(@deadmkt);
        let current_block = block::get_current_block_height();
        epoch.anchor_block = current_block;
        epoch.anchor_batch_id = 0;

        event::emit(BatchEpochReset {
            anchor_block: current_block,
            anchor_batch_id: 0,
            timestamp: timestamp::now_seconds(),
        });
    }

    // ================================================================
    // Entry: Admin transfer (two-step with batch delay)
    // ================================================================

    public entry fun propose_admin_transfer(
        admin: &signer,
        new_admin: address,
    ) acquires AdminConfig, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));
        assert!(
            new_admin != @0x0 && new_admin != config.admin_address,
            error::invalid_argument(E_INVALID_NEW_ADMIN)
        );
        assert!(
            !exists<PendingAdminTransfer>(admin_addr),
            error::already_exists(E_PENDING_TRANSFER_EXISTS)
        );

        maybe_apply_pending_params();
        maybe_apply_pending_pool_adjustment();

        let current_batch = compute_batch_id_raw();
        let confirm_after = current_batch + ADMIN_TRANSFER_DELAY_BATCHES;

        move_to(admin, PendingAdminTransfer {
            new_admin,
            confirm_after_batch: confirm_after,
            proposed_at: timestamp::now_seconds(),
        });

        event::emit(AdminTransferProposed {
            proposed_admin: new_admin,
            proposed_by: admin_addr,
            confirm_after_batch: confirm_after,
        });
    }

    public entry fun confirm_admin_transfer(
        new_admin: &signer,
    ) acquires AdminConfig, BatchParams, BatchEpoch, PendingAdminTransfer, PendingParamUpdate, PoolConfig {
        let new_admin_addr = signer::address_of(new_admin);

        // Phase 1: Read-only validation (borrows released at end of block)
        let old_admin = {
            let config = borrow_global<AdminConfig>(@deadmkt);
            config.admin_address
        };

        // H1 resurrection guard: a confirm must never overwrite the keyburn
        // sentinel. (burn_admin also refuses to run with a transfer pending,
        // so this state is doubly unreachable -- guarded in-contract at BOTH
        // ends, not by checklist.)
        assert!(
            old_admin != BURNED_ADMIN_SENTINEL,
            error::permission_denied(E_ADMIN_BURNED)
        );

        assert!(
            exists<PendingAdminTransfer>(old_admin),
            error::not_found(E_NO_PENDING_TRANSFER)
        );

        let confirm_after = {
            let pending = borrow_global<PendingAdminTransfer>(old_admin);
            assert!(
                pending.new_admin == new_admin_addr,
                error::permission_denied(E_NOT_PROPOSED_ADMIN)
            );
            pending.confirm_after_batch
        };

        // Phase 2: Lazy application (borrows AdminConfig internally)
        maybe_apply_pending_params();
        maybe_apply_pending_pool_adjustment();

        let current_batch = compute_batch_id_raw();
        assert!(
            current_batch >= confirm_after,
            error::permission_denied(E_TRANSFER_DELAY_NOT_MET)
        );

        // Phase 3: Mutate
        let config = borrow_global_mut<AdminConfig>(@deadmkt);
        config.admin_address = new_admin_addr;

        // NOTE: Any PendingParamUpdate at old_admin's address becomes orphaned.
        // New admin should cancel and re-queue if needed. Acceptable trade-off --
        // admin chose to transfer while having a pending update.

        let PendingAdminTransfer {
            new_admin: _,
            confirm_after_batch: _,
            proposed_at: _,
        } = move_from<PendingAdminTransfer>(old_admin);

        event::emit(AdminTransferred {
            old_admin,
            new_admin: new_admin_addr,
        });
    }

    public entry fun cancel_admin_transfer(
        admin: &signer,
    ) acquires AdminConfig, PendingAdminTransfer {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));
        assert!(
            exists<PendingAdminTransfer>(admin_addr),
            error::not_found(E_NO_PENDING_TRANSFER)
        );

        let PendingAdminTransfer {
            new_admin: _,
            confirm_after_batch: _,
            proposed_at: _,
        } = move_from<PendingAdminTransfer>(admin_addr);

        event::emit(AdminTransferCancelled {
            cancelled_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// H1 keyburn: replace the admin with the sentinel address. One-way.
    /// After this every admin entry aborts E_ADMIN_BURNED. Resurrection
    /// guard: aborts while an admin transfer is pending (a pre-burn pending
    /// transfer would otherwise overwrite the sentinel at confirm time).
    public entry fun burn_admin(admin: &signer) acquires AdminConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global_mut<AdminConfig>(@deadmkt);

        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));
        assert!(
            !exists<PendingAdminTransfer>(admin_addr),
            error::invalid_state(E_PENDING_TRANSFER_EXISTS)
        );

        let previous = config.admin_address;
        config.admin_address = BURNED_ADMIN_SENTINEL;

        event::emit(AdminKeyBurned {
            previous_admin: previous,
            timestamp: timestamp::now_seconds(),
        });
    }

    #[view]
    /// H1b: true once the pool_config admin is the keyburn sentinel.
    public fun is_admin_burned(): bool acquires AdminConfig {
        borrow_global<AdminConfig>(@deadmkt).admin_address == BURNED_ADMIN_SENTINEL
    }

    // ================================================================
    // Supra Automation: auto_adjust_pools
    // ================================================================

    /// Called by Supra Automation validators every block.
    /// No admin required -- all logic internal. No-op path is minimal gas.
    public entry fun auto_adjust_pools() acquires
        AdminConfig, PauseState, PoolConfig, BatchParams, BatchEpoch, PendingParamUpdate,
        HeartbeatRegistry
    {
        // -- Phase 1: Sweep dead heartbeats --------------------------
        // Must complete before Phase 2 borrows PoolConfig for split/merge.
        let dead_count: u64 = 0;
        {
            let registry = borrow_global_mut<HeartbeatRegistry>(@deadmkt);
            let current_batch = compute_batch_id_raw();
            let timeout = registry.timeout_batches;
            let total = vector::length(&registry.active_nfts);

            if (total > 0) {
                let cursor = registry.sweep_cursor;
                if (cursor >= total) {
                    cursor = 0;
                };

                let checked: u64 = 0;
                let to_check = if (registry.sweep_batch_size < total) {
                    registry.sweep_batch_size
                } else {
                    total
                };

                while (checked < to_check) {
                    let len = vector::length(&registry.active_nfts);
                    if (len == 0) break;
                    if (cursor >= len) {
                        cursor = 0;
                    };

                    let nft_id = *vector::borrow(&registry.active_nfts, cursor);
                    let last = *table::borrow(&registry.heartbeats, nft_id);

                    if (current_batch > last + timeout) {
                        // Dead -- remove from registry
                        table::remove(&mut registry.heartbeats, nft_id);
                        vector::swap_remove(&mut registry.active_nfts, cursor);
                        dead_count = dead_count + 1;

                        event::emit(HeartbeatExpired {
                            nft_id,
                            last_heartbeat_batch: last,
                            expired_at_batch: current_batch,
                        });
                        // Don't increment cursor -- swap_remove puts a new element here
                        checked = checked + 1;
                    } else {
                        cursor = cursor + 1;
                        checked = checked + 1;
                    };
                };

                registry.sweep_cursor = cursor;
            };
        }; // HeartbeatRegistry borrow released

        // Apply dead count to pool config (separate borrow scope)
        // INVARIANT: live_nft_count is temporarily stale here.
        // Do not read before the decrement below.
        if (dead_count > 0) {
            let pool = borrow_global_mut<PoolConfig>(@deadmkt);
            assert!(pool.live_nft_count >= dead_count, error::invalid_state(E_LIVE_COUNT_UNDERFLOW));
            pool.live_nft_count = pool.live_nft_count - dead_count;
        };

        // -- Phase 2: Existing logic (lazy apply + split/merge) ------
        // R59: Apply any pending changes first
        maybe_apply_pending_params();
        maybe_apply_pending_pool_adjustment();

        let pause = borrow_global<PauseState>(@deadmkt);
        if (pause.is_paused) return;

        let pool = borrow_global_mut<PoolConfig>(@deadmkt);
        let live = pool.live_nft_count; // reads already-decremented value
        let num = pool.num_pools;

        if (num == 0) return;

        let avg_per_pool = live / num;

        let needs_adjust = if (avg_per_pool > pool.split_threshold) {
            true
        } else if (avg_per_pool < pool.merge_threshold && num > 1) {
            true
        } else {
            false
        };

        if (!needs_adjust) return;

        let target_size = pool.target_pool_size;
        let target = if (live == 0) {
            1
        } else {
            let rounded = (live + target_size / 2) / target_size;
            if (rounded == 0) { 1 } else { rounded }
        };

        if (target == num) return;

        let current_batch = compute_batch_id_raw();
        if (current_batch < pool.last_adjustment_batch + pool.adjustment_cooldown) return;

        if (pool.has_pending_adjustment) return;

        // Queue adjustment (embedded -- no signer needed)
        pool.last_adjustment_batch = current_batch;
        pool.has_pending_adjustment = true;
        pool.pending_new_num_pools = target;
        pool.pending_effective_at_batch = current_batch + 2;
        pool.pending_snapshot = live;
        pool.pending_queued_at = timestamp::now_seconds();

        event::emit(PoolAdjustmentQueued {
            old_count: num,
            new_count: target,
            live_nft_count: live,
            effective_at_batch: current_batch + 2,
        });
    }

    // ================================================================
    // Friend functions -- called by escrow
    // ================================================================

    public(friend) fun increment_live_nft_count() acquires PoolConfig {
        let pool = borrow_global_mut<PoolConfig>(@deadmkt);
        pool.live_nft_count = pool.live_nft_count + 1;
    }

    public(friend) fun decrement_live_nft_count() acquires PoolConfig {
        let pool = borrow_global_mut<PoolConfig>(@deadmkt);
        assert!(pool.live_nft_count > 0, error::invalid_state(E_LIVE_COUNT_UNDERFLOW));
        pool.live_nft_count = pool.live_nft_count - 1;
    }

    // ================================================================
    // Heartbeat: Friend functions
    // ================================================================

    /// Record heartbeat for an NFT. If new entry, adds to active_nfts
    /// and increments live_nft_count. If existing, updates timestamp only.
    /// Handles both first heartbeat and re-animation after reap.
    public(friend) fun record_heartbeat(nft_id: u64)
        acquires HeartbeatRegistry, BatchParams, BatchEpoch, PoolConfig
    {
        let current_batch = compute_batch_id_raw();
        let registry = borrow_global_mut<HeartbeatRegistry>(@deadmkt);

        if (table::contains(&registry.heartbeats, nft_id)) {
            // Existing entry -- just update timestamp
            *table::borrow_mut(&mut registry.heartbeats, nft_id) = current_batch;
        } else {
            // New or re-animated -- add to registry and increment count
            table::add(&mut registry.heartbeats, nft_id, current_batch);
            vector::push_back(&mut registry.active_nfts, nft_id);

            let pool = borrow_global_mut<PoolConfig>(@deadmkt);
            pool.live_nft_count = pool.live_nft_count + 1;
        };
    }

    /// Remove heartbeat entry and decrement live_nft_count if entry exists.
    /// If already reaped (not in registry), this is a no-op.
    /// Prevents double decrement when deregister follows reap.
    public(friend) fun remove_heartbeat(nft_id: u64)
        acquires HeartbeatRegistry, PoolConfig
    {
        let registry = borrow_global_mut<HeartbeatRegistry>(@deadmkt);
        if (table::contains(&registry.heartbeats, nft_id)) {
            table::remove(&mut registry.heartbeats, nft_id);
            let (found, idx) = vector::index_of(&registry.active_nfts, &nft_id);
            if (found) {
                vector::swap_remove(&mut registry.active_nfts, idx);
            };
            // Decrement count -- this NFT was still alive in the registry
            let pool = borrow_global_mut<PoolConfig>(@deadmkt);
            assert!(pool.live_nft_count > 0, error::invalid_state(E_LIVE_COUNT_UNDERFLOW));
            pool.live_nft_count = pool.live_nft_count - 1;
        };
        // If not in registry (already reaped), do nothing.
    }

    // ================================================================
    // Heartbeat: auto_tune_sweep (Supra Automation)
    // ================================================================

    /// Auto-tune sweep batch size based on network size.
    /// Called by Supra Automation every block. No-op when no change needed.
    /// Target: full rotation in 200 blocks (~10 batches).
    public entry fun auto_tune_sweep()
        acquires HeartbeatRegistry
    {
        let registry = borrow_global_mut<HeartbeatRegistry>(@deadmkt);
        let count = vector::length(&registry.active_nfts);

        // sweep_batch_size = ceil(count / 200), clamped to [10, 5000]
        let target = (count + 199) / 200;
        if (target < 10) { target = 10 };
        if (target > 5000) { target = 5000 };

        if (registry.sweep_batch_size != target) {
            registry.sweep_batch_size = target;

            event::emit(SweepAutoTuned {
                active_count: count,
                new_sweep_batch_size: target,
            });
        };
    }

    // ================================================================
    // Heartbeat: Admin functions
    // ================================================================

    /// Update heartbeat timeout. Admin only.
    /// Must be >= 2 * recommended_interval to ensure nodes can heartbeat
    /// at least twice before timeout fires.
    public entry fun update_heartbeat_timeout(
        admin: &signer,
        timeout_batches: u64,
    ) acquires AdminConfig, HeartbeatRegistry {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));
        assert!(timeout_batches >= 5, error::invalid_argument(E_BLOCKS_TOO_LOW));

        let registry = borrow_global_mut<HeartbeatRegistry>(@deadmkt);

        // Cross-validate: timeout must be >= 2x interval
        assert!(timeout_batches >= 2 * registry.recommended_interval,
            error::invalid_argument(E_TIMEOUT_TOO_SHORT));

        registry.timeout_batches = timeout_batches;

        event::emit(HeartbeatConfigUpdated {
            timeout_batches,
            recommended_interval: registry.recommended_interval,
            sweep_batch_size: registry.sweep_batch_size,
            updated_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Update recommended heartbeat interval. Admin only.
    /// Nodes read this value and use it to schedule their heartbeats.
    /// Must be <= timeout_batches / 2 to ensure safety margin.
    public entry fun update_heartbeat_interval(
        admin: &signer,
        recommended_interval: u64,
    ) acquires AdminConfig, HeartbeatRegistry {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));
        assert!(recommended_interval >= 1, error::invalid_argument(E_BLOCKS_TOO_LOW));

        let registry = borrow_global_mut<HeartbeatRegistry>(@deadmkt);

        // Cross-validate: interval must leave room for 2 heartbeats before timeout
        assert!(registry.timeout_batches >= 2 * recommended_interval,
            error::invalid_argument(E_INTERVAL_TOO_HIGH));

        registry.recommended_interval = recommended_interval;

        event::emit(HeartbeatConfigUpdated {
            timeout_batches: registry.timeout_batches,
            recommended_interval,
            sweep_batch_size: registry.sweep_batch_size,
            updated_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Update sweep batch size. Admin only. Overrides auto_tune_sweep.
    public entry fun update_sweep_batch_size(
        admin: &signer,
        sweep_batch_size: u64,
    ) acquires AdminConfig, HeartbeatRegistry {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));
        assert!(sweep_batch_size >= 1, error::invalid_argument(E_BLOCKS_TOO_LOW));

        let registry = borrow_global_mut<HeartbeatRegistry>(@deadmkt);
        registry.sweep_batch_size = sweep_batch_size;

        event::emit(HeartbeatConfigUpdated {
            timeout_batches: registry.timeout_batches,
            recommended_interval: registry.recommended_interval,
            sweep_batch_size,
            updated_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Update global minimum trade/mint quantity. Admin only.
    /// Enforced in settlement::settle_match and tokens::validate_amounts.
    /// Set to 0 to disable (testnet). Set to 10000000 for 100-token minimum (mainnet).
    public entry fun update_min_trade_quantity(
        admin: &signer,
        min_trade_quantity: u64,
    ) acquires AdminConfig, TradeConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<AdminConfig>(@deadmkt);
        assert!(config.admin_address != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin_address, error::permission_denied(E_NOT_ADMIN));

        let trade_config = borrow_global_mut<TradeConfig>(@deadmkt);
        trade_config.min_trade_quantity = min_trade_quantity;

        event::emit(TradeConfigUpdated {
            min_trade_quantity,
            updated_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // ================================================================
    // View functions -- CONSENSUS CRITICAL
    // R59: get_batch_params() and get_current_batch_id() trigger lazy
    // application of pending updates.
    // ================================================================

    #[view]
    public fun get_batch_params(): BatchParams acquires AdminConfig, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        maybe_apply_pending_params();
        maybe_apply_pending_pool_adjustment();
        *borrow_global<BatchParams>(@deadmkt)
    }

    #[view]
    public fun get_current_batch_id(): u64 acquires AdminConfig, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        maybe_apply_pending_params();
        maybe_apply_pending_pool_adjustment();
        compute_batch_id_raw()
    }

    #[view]
    public fun get_batch_epoch(): (u64, u64) acquires BatchEpoch {
        let epoch = borrow_global<BatchEpoch>(@deadmkt);
        (epoch.anchor_block, epoch.anchor_batch_id)
    }

    #[view]
    public fun get_num_pools(): u64 acquires PoolConfig {
        borrow_global<PoolConfig>(@deadmkt).num_pools
    }

    #[view]
    public fun get_live_nft_count(): u64 acquires PoolConfig {
        borrow_global<PoolConfig>(@deadmkt).live_nft_count
    }

    #[view]
    public fun get_target_pool_size(): u64 acquires PoolConfig {
        borrow_global<PoolConfig>(@deadmkt).target_pool_size
    }

    #[view]
    public fun get_split_threshold(): u64 acquires PoolConfig {
        borrow_global<PoolConfig>(@deadmkt).split_threshold
    }

    #[view]
    public fun get_merge_threshold(): u64 acquires PoolConfig {
        borrow_global<PoolConfig>(@deadmkt).merge_threshold
    }

    #[view]
    public fun get_adjustment_cooldown(): u64 acquires PoolConfig {
        borrow_global<PoolConfig>(@deadmkt).adjustment_cooldown
    }

    #[view]
    public fun get_pool_assignment(nft_id: u64, batch_id: u64): u64 acquires PoolConfig {
        let pool = borrow_global<PoolConfig>(@deadmkt);
        let num = pool.num_pools;
        if (num <= 1) return 0;

        let to_hash = bcs::to_bytes(&nft_id);
        let batch_bytes = bcs::to_bytes(&batch_id);
        vector::append(&mut to_hash, batch_bytes);
        let hashed = hash::sha2_256(to_hash);

        let result: u64 = 0;
        let i = 0;
        while (i < 8) {
            result = result | ((*vector::borrow(&hashed, i) as u64) << ((i * 8) as u8));
            i = i + 1;
        };

        result % num
    }

    #[view]
    public fun should_start_next_batch(): bool acquires AdminConfig, PauseState, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        let pause = borrow_global<PauseState>(@deadmkt);
        if (!pause.is_paused) return true;
        let current_batch = get_current_batch_id();
        current_batch <= pause.pause_after_batch
    }

    #[view]
    public fun is_paused(): bool acquires PauseState {
        borrow_global<PauseState>(@deadmkt).is_paused
    }

    #[view]
    public fun get_pending_params(): (bool, BatchParams, u64) acquires AdminConfig, PendingParamUpdate {
        let admin_addr = borrow_global<AdminConfig>(@deadmkt).admin_address;
        if (!exists<PendingParamUpdate>(admin_addr)) {
            let empty = BatchParams {
                blocks_per_batch: 0, commit_blocks: 0, reveal_blocks: 0,
                match_blocks: 0, swap_blocks: 0, commits_per_batch: 0,
                settlement_max_age: 0, rushed_grace_batches: 0,
            };
            return (false, empty, 0)
        };
        let pending = borrow_global<PendingParamUpdate>(admin_addr);
        (true, pending.new_params, pending.effective_at_batch)
    }

    #[view]
    public fun get_pending_pool_adjustment(): (bool, u64, u64, u64) acquires PoolConfig {
        let pool = borrow_global<PoolConfig>(@deadmkt);
        if (!pool.has_pending_adjustment) {
            return (false, 0, 0, 0)
        };
        (true, pool.pending_new_num_pools, pool.pending_effective_at_batch, pool.pending_snapshot)
    }

    #[view]
    public fun get_admin(): address acquires AdminConfig {
        borrow_global<AdminConfig>(@deadmkt).admin_address
    }

    #[view]
    public fun get_settlement_max_age(): u64 acquires AdminConfig, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        get_batch_params().settlement_max_age
    }

    #[view]
    public fun get_commits_per_batch(): u64 acquires AdminConfig, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        get_batch_params().commits_per_batch
    }

    #[view]
    public fun get_rushed_grace_batches(): u64 acquires AdminConfig, BatchParams, BatchEpoch, PendingParamUpdate, PoolConfig {
        get_batch_params().rushed_grace_batches
    }

    #[view]
    public fun get_pause_after_batch(): u64 acquires PauseState {
        borrow_global<PauseState>(@deadmkt).pause_after_batch
    }

    #[view]
    public fun get_protocol_version(): u64 {
        PROTOCOL_VERSION
    }

    // ================================================================
    // Heartbeat: View functions
    // ================================================================

    #[view]
    public fun get_heartbeat_timeout(): u64 acquires HeartbeatRegistry {
        borrow_global<HeartbeatRegistry>(@deadmkt).timeout_batches
    }

    #[view]
    public fun get_recommended_heartbeat_interval(): u64 acquires HeartbeatRegistry {
        borrow_global<HeartbeatRegistry>(@deadmkt).recommended_interval
    }

    #[view]
    public fun get_last_heartbeat(nft_id: u64): u64 acquires HeartbeatRegistry {
        let registry = borrow_global<HeartbeatRegistry>(@deadmkt);
        if (table::contains(&registry.heartbeats, nft_id)) {
            *table::borrow(&registry.heartbeats, nft_id)
        } else {
            0
        }
    }

    #[view]
    public fun is_heartbeat_alive(nft_id: u64): bool
        acquires HeartbeatRegistry, BatchParams, BatchEpoch
    {
        let registry = borrow_global<HeartbeatRegistry>(@deadmkt);
        if (!table::contains(&registry.heartbeats, nft_id)) return false;
        let last = *table::borrow(&registry.heartbeats, nft_id);
        let current_batch = compute_batch_id_raw();
        current_batch <= last + registry.timeout_batches
    }

    #[view]
    public fun get_active_heartbeat_count(): u64 acquires HeartbeatRegistry {
        vector::length(&borrow_global<HeartbeatRegistry>(@deadmkt).active_nfts)
    }

    #[view]
    public fun get_sweep_cursor(): u64 acquires HeartbeatRegistry {
        borrow_global<HeartbeatRegistry>(@deadmkt).sweep_cursor
    }

    #[view]
    public fun get_sweep_batch_size(): u64 acquires HeartbeatRegistry {
        borrow_global<HeartbeatRegistry>(@deadmkt).sweep_batch_size
    }

    // ================================================================
    // R50: BlockedRegistry -- friend functions (settlement writes)
    // ================================================================

    public(friend) fun add_block_record(
        nft_id: u64,
        reporter: address,
        batch_id: u64,
        pool_id: u64,
        blocked_at_batch: u64,
        enforcement_at_batch: u64,
        commit_count: u64,
    ) acquires BlockedRegistry {
        let blocked = borrow_global_mut<BlockedRegistry>(@deadmkt);
        table::add(&mut blocked.records, nft_id, BlockRecord {
            reporter,
            batch_id,
            pool_id,
            blocked_at_batch,
            enforcement_at_batch,
            commit_count,
        });
    }

    public(friend) fun remove_block_record(nft_id: u64) acquires BlockedRegistry {
        let blocked = borrow_global_mut<BlockedRegistry>(@deadmkt);
        table::remove(&mut blocked.records, nft_id);
    }

    // ================================================================
    // H2: SettlementStamps -- friend write (settlement) + public views
    // ================================================================

    /// Stamp nft_id's quiet clock at the current batch. Called by
    /// settlement::settle_match for both parties of every settled match --
    /// the ONLY writer (heartbeats/deposits/claims never stamp).
    public(friend) fun record_settlement_stamp(nft_id: u64)
        acquires SettlementStamps, BatchParams, BatchEpoch
    {
        let current_batch = compute_batch_id_raw();
        let s = borrow_global_mut<SettlementStamps>(@deadmkt);
        if (table::contains(&s.stamps, nft_id)) {
            *table::borrow_mut(&mut s.stamps, nft_id) = current_batch;
        } else {
            table::add(&mut s.stamps, nft_id, current_batch);
        };
    }

    #[view]
    /// The ONE quiet-period/report-window constant (H2). Both
    /// settlement::report_commit_violation and exits::burn_trustee_nft MUST
    /// read this accessor -- never a second number.
    public fun get_report_window_batches(): u64 { REPORT_WINDOW_BATCHES }

    #[view]
    /// H6: the Exit-guarantee hard cap on settlement_max_age.
    public fun get_settlement_max_age_cap(): u64 { SETTLEMENT_MAX_AGE_CAP }

    #[view]
    /// (has_stamp, last_settled_batch). (false, 0) if the NFT never settled.
    public fun get_last_settled_batch(nft_id: u64): (bool, u64) acquires SettlementStamps {
        let s = borrow_global<SettlementStamps>(@deadmkt);
        if (table::contains(&s.stamps, nft_id)) {
            (true, *table::borrow(&s.stamps, nft_id))
        } else {
            (false, 0)
        }
    }

    #[view]
    /// H2 quiet predicate: true when the NFT has not participated in a
    /// settlement within the last REPORT_WINDOW_BATCHES batches. An absent
    /// stamp reads quiet (never-settled member -- W2). INCLUSIVE-ABORT
    /// convention (standing rule 5): at exactly stamp + K the member is NOT
    /// yet quiet (a burn aborts); at stamp + K + 1 it proceeds.
    public fun is_quiet(nft_id: u64): bool
        acquires SettlementStamps, BatchParams, BatchEpoch, AdminConfig, PendingParamUpdate, PoolConfig
    {
        let s = borrow_global<SettlementStamps>(@deadmkt);
        if (!table::contains(&s.stamps, nft_id)) {
            return true
        };
        let stamp = *table::borrow(&s.stamps, nft_id);
        let current_batch = get_current_batch_id();
        current_batch > stamp + REPORT_WINDOW_BATCHES
    }

    // ================================================================
    // R50: BlockedRegistry -- public view functions (escrow + settlement read)
    // ================================================================

    #[view]
    public fun is_blocked(nft_id: u64): bool acquires BlockedRegistry {
        let blocked = borrow_global<BlockedRegistry>(@deadmkt);
        table::contains(&blocked.records, nft_id)
    }

    #[view]
    public fun is_enforcement_active(nft_id: u64): bool acquires BlockedRegistry, BatchParams, BatchEpoch, AdminConfig, PendingParamUpdate, PoolConfig {
        let blocked = borrow_global<BlockedRegistry>(@deadmkt);
        if (!table::contains(&blocked.records, nft_id)) {
            return false
        };
        let record = table::borrow(&blocked.records, nft_id);
        let current_batch = get_current_batch_id();
        current_batch >= record.enforcement_at_batch
    }

    #[view]
    public fun get_block_record(nft_id: u64): (address, u64, u64, u64, u64, u64) acquires BlockedRegistry {
        let blocked = borrow_global<BlockedRegistry>(@deadmkt);
        let r = table::borrow(&blocked.records, nft_id);
        (r.reporter, r.batch_id, r.pool_id, r.blocked_at_batch, r.enforcement_at_batch, r.commit_count)
    }

    #[view]
    public fun get_min_trade_quantity(): u64 acquires TradeConfig {
        borrow_global<TradeConfig>(@deadmkt).min_trade_quantity
    }

    // ================================================================
    // Test helpers
    // ================================================================

    #[test_only]
    public fun init_for_test(deployer: &signer) {
        init_module(deployer);
    }

    #[test_only]
    /// Test helper: bump live_nft_count for a freshly registered trader
    /// without depositing tokens / sending a real heartbeat first.
    /// Mirrors the side effect of pool_config::record_heartbeat for nft_id's
    /// first heartbeat (increment_live_nft_count + create Heartbeats entry).
    public fun record_heartbeat_for_test(nft_id: u64)
        acquires HeartbeatRegistry, BatchParams, BatchEpoch, PoolConfig
    {
        record_heartbeat(nft_id)
    }

    #[test_only]
    /// Test helper: block an NFT with given enforcement_at_batch.
    /// Bypasses friend restriction for escrow/nft test fixtures.
    public fun block_nft_for_test(
        nft_id: u64,
        reporter: address,
        enforcement_at_batch: u64,
    ) acquires BlockedRegistry {
        let current_batch = 0; // test default
        add_block_record(
            nft_id,
            reporter,
            current_batch,  // batch_id
            0,              // pool_id
            current_batch,  // blocked_at_batch
            enforcement_at_batch,
            1,              // commit_count
        );
    }

    #[test_only]
    /// Test helper: directly set num_pools + live_nft_count to exercise the
    /// split/merge sizing logic without choreographing hundreds of heartbeats.
    /// (The cancel_pool_adjustment tests note this was the missing primitive.)
    public fun set_pool_state_for_test(num_pools: u64, live_nft_count: u64) acquires PoolConfig {
        let pool = borrow_global_mut<PoolConfig>(@deadmkt);
        pool.num_pools = num_pools;
        pool.live_nft_count = live_nft_count;
    }

    #[test_only]
    /// Test helper: exercise the live_nft_count underflow guard on the
    /// deregister/decrement path (E_LIVE_COUNT_UNDERFLOW).
    public fun decrement_live_nft_count_for_test() acquires PoolConfig {
        decrement_live_nft_count()
    }

    #[test_only]
    /// Test helper: clear a block record (mirror of block_nft_for_test;
    /// production removal is settlement::unblock_nft, admin-gated).
    public fun remove_block_record_for_test(nft_id: u64) acquires BlockedRegistry {
        remove_block_record(nft_id);
    }

    #[test_only]
    /// Test helper: write a quiet-clock stamp directly, standing in for a
    /// settlement::settle_match participation (which needs full signed-order
    /// fixtures). Used by the H2 quiet-gate boundary tests.
    public fun set_settlement_stamp_for_test(nft_id: u64, batch: u64) acquires SettlementStamps {
        let s = borrow_global_mut<SettlementStamps>(@deadmkt);
        if (table::contains(&s.stamps, nft_id)) {
            *table::borrow_mut(&mut s.stamps, nft_id) = batch;
        } else {
            table::add(&mut s.stamps, nft_id, batch);
        };
    }

    #[test_only]
    /// Test helper: jump the batch clock to `batch_id` by re-anchoring the
    /// epoch at the current block. Lets hours-scale window tests (the
    /// REPORT_WINDOW_BATCHES quiet gate, enforcement delays) reach high batch
    /// counts without emitting thousands of block events.
    public fun set_batch_id_for_test(batch_id: u64) acquires BatchEpoch {
        let epoch = borrow_global_mut<BatchEpoch>(@deadmkt);
        epoch.anchor_block = block::get_current_block_height();
        epoch.anchor_batch_id = batch_id;
    }
}
