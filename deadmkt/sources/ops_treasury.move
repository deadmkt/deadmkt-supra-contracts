/// ops_treasury -- Protocol operating treasury (AOE1 + AOE2 + AOE3 + AOE5 + AOE9)
///
/// Resource account that holds SUPRA funded by NFT mint fees and donations.
/// Pays out:
///   - Burn refunds to sponsors (via friend fn process_burn_refund)
///   - dVRF subscription top-ups (permissionless fund_dvrf_subscription)
///   - Automation owner top-ups (permissionless top_up_automation_owner)
///
/// Security invariants:
///   - SignerCapability never leaves resource-internal scope
///   - No function returns or accepts SignerCapability
///   - donate() balance-gated by donation_cap
///   - fund_dvrf_subscription gated by framework minimum + per-call cap
///   - top_up_automation_owner gated by owner balance threshold + per-call cap
///
/// FRIENDS: deadmkt::nft (deposit_mint_fee on mint), deadmkt::exits (process_burn_refund on burn)
module deadmkt::ops_treasury {

    use std::signer;
    use std::error;

    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::coin::{Self, Coin};
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::event;

    use supra_addr::deposit;

    // ================================================================
    // Friends
    // ================================================================

    friend deadmkt::nft;
    friend deadmkt::exits;

    // ================================================================
    // Error codes
    // ================================================================

    const E_NOT_ADMIN: u64 = 1;
    const E_ALREADY_INITIALIZED: u64 = 2;
    const E_DONATION_CAP_REACHED: u64 = 3;
    const E_DONATION_ZERO: u64 = 4;
    const E_DVRF_BALANCE_OK: u64 = 5;          // current dVRF balance >= framework minimum, no top-up needed
    const E_OPS_TREASURY_INSUFFICIENT: u64 = 6;
    const E_AUTOMATION_OWNER_FUNDED: u64 = 7;  // owner balance >= threshold, no top-up needed
    const E_ADMIN_BURNED: u64 = 8;             // post-keyburn: admin field is sentinel, updates blocked
    const E_ZERO_ADDRESS: u64 = 9;
    const E_MAX_REFUND_BPS_OUT_OF_RANGE: u64 = 10;  // max_refund_bps must be <= 10_000
    // H6 anti-fossilization floors (fire at BOTH init and update):
    const E_ZERO_DECAY_PERIOD: u64 = 11;       // decay_period_secs == 0 would divide-by-zero
                                               // in the refund formula -- bricking every
                                               // non-carve-out burn FOREVER post-keyburn.
    const E_ZERO_DVRF_TOP_UP: u64 = 12;        // dvrf_top_up_amount == 0 starves dVRF ->
                                               // minting freezes post-keyburn.
    const E_DECAY_TOO_HIGH: u64 = 13;          // decay_per_period > mint_fee is nonsensical
                                               // (a refund cannot decay faster than one full
                                               // mint fee per period) and an overflow hazard.
    const BPS_DENOMINATOR: u64 = 10_000;            // basis-points denominator (100% = 10_000 bps)

    // ================================================================
    // Constants
    // ================================================================

    /// Resource account seed for ops_treasury
    const OPS_TREASURY_SEED: vector<u8> = b"deadmkt_ops_treasury";

    /// AOE5 defaults (8-decimal SUPRA -- raw u64 values)
    const DEFAULT_MINT_FEE: u64              = 100_000_000_000;     // 1,000 SUPRA
    const DEFAULT_DVRF_TOP_UP_AMOUNT: u64    = 100_000_000_000;     // 1,000 SUPRA
    const DEFAULT_DONATION_CAP: u64          = 5_000_000_000_000;   // 50,000 SUPRA
    const DEFAULT_DECAY_PER_PERIOD: u64      = 5_000_000_000;       // 50 SUPRA
    const DEFAULT_DECAY_PERIOD_SECS: u64     = 2_592_000;           // 30 days
    const DEFAULT_LOW_BALANCE_THRESHOLD: u64 = 1_728_000_000_000;   // 17,280 SUPRA (60 days runway)
    /// Maximum refund as basis points of mint_fee. 9500 = 95.00% -> max refund
    /// at day 0 is mint_fee * 9500 / 10_000 (= 950 SUPRA at the default
    /// mint_fee). Creates a 5% flip-disincentive: a member who mints and
    /// burns at any tenure (including day 0) cannot recover the full
    /// mint_fee. Combined with the existing 50 SUPRA / 30 days decay,
    /// the curve is now `max(0, max_refund - decay)` starting at 950.
    const DEFAULT_MAX_REFUND_BPS: u64 = 9_500;

    /// Automation owner top-up constants (hard-coded -- not tunable)
    const AUTOMATION_OWNER_TOP_UP_AMOUNT: u64 = 1_000_000_000_000;  // 10,000 SUPRA
    const AUTOMATION_OWNER_MIN_BALANCE: u64   = 1_000_000_000_000;  // 10,000 SUPRA threshold

    /// Automation runway computation: 2 functions x 4,320 SUPRA / 30 days
    /// = 8,640 SUPRA / 30 days = 288 SUPRA / day
    const AUTOMATION_DAILY_COST: u64 = 28_800_000_000;              // 288 SUPRA / day

    /// Sentinel address used for admin field after AOE6 keyburn
    const BURNED_ADMIN_SENTINEL: address = @0x0;

    // ================================================================
    // Resources
    // ================================================================

    /// Resource account holding SUPRA. The SignerCapability never leaves this struct.
    struct OpsTreasury has key {
        signer_cap: SignerCapability,
        resource_address: address,
        is_below_low_balance_threshold: bool,
    }

    /// AOE5 calibration constants. Mutable pre-keyburn via update_config.
    /// At AOE6 keyburn, admin is set to BURNED_ADMIN_SENTINEL and update_config rejects.
    struct OpsTreasuryConfig has key {
        mint_fee: u64,
        dvrf_top_up_amount: u64,
        donation_cap: u64,
        decay_per_period: u64,
        decay_period_secs: u64,
        automation_owner_address: address,
        low_balance_threshold: u64,
        /// Max refund as basis points of mint_fee (e.g., 9500 = 95.00%).
        /// Caps the burn-exit refund formula's starting value at day 0
        /// so a flip costs at least (10000 - max_refund_bps) / 10000 of
        /// mint_fee. Default 9500. Tunable pre-keyburn.
        max_refund_bps: u64,
        admin: address,
    }

    // ================================================================
    // Events
    // ================================================================

    #[event]
    struct DonationReceived has drop, store {
        donor: address,
        amount: u64,
        treasury_after: u64,
    }

    // DonationRejected removed (F8-FIX 2026-07-06): it was only ever emitted
    // immediately before an abort, and aborts roll back events -- it never
    // once appeared on-chain. Consumers (indexer /api/treasury-health
    // recent_donations_rejected) always saw an empty list and can drop the
    // subscription.

    #[event]
    struct DvrfFunded has drop, store {
        amount: u64,
        treasury_after: u64,
        dvrf_balance_after: u64,
    }

    #[event]
    struct AutomationOwnerTopped has drop, store {
        amount: u64,
        owner: address,
        treasury_after: u64,
        owner_balance_after: u64,
    }

    #[event]
    struct TreasuryLowBalance has drop, store {
        current_balance: u64,
        threshold: u64,
        days_of_runway: u64,
    }

    #[event]
    struct TreasuryRecovered has drop, store {
        current_balance: u64,
        threshold: u64,
    }

    #[event]
    struct OpsTreasuryConfigUpdated has drop, store {
        mint_fee: u64,
        dvrf_top_up_amount: u64,
        donation_cap: u64,
        decay_per_period: u64,
        decay_period_secs: u64,
        automation_owner_address: address,
        low_balance_threshold: u64,
        max_refund_bps: u64,
    }

    #[event]
    struct AdminKeyBurned has drop, store {
        previous_admin: address,
        timestamp: u64,
    }

    // ================================================================
    // init_module
    // ================================================================

    fun init_module(deployer: &signer) {
        let deployer_addr = signer::address_of(deployer);

        // Create resource account for ops_treasury
        let (resource_signer, signer_cap) = account::create_resource_account(deployer, OPS_TREASURY_SEED);
        let resource_address = signer::address_of(&resource_signer);

        // Register resource account to hold SupraCoin
        if (!coin::is_account_registered<SupraCoin>(resource_address)) {
            coin::register<SupraCoin>(&resource_signer);
        };

        // Treasury starts at 0 SUPRA, which is below any positive threshold.
        // Initialise the flag to reflect the actual state -- the first
        // state-changing operation that crosses ABOVE the threshold will
        // emit TreasuryRecovered, which is the correct first transition.
        move_to(deployer, OpsTreasury {
            signer_cap,
            resource_address,
            is_below_low_balance_threshold: true,
        });

        // H6: floors fire at BOTH init and update -- an assert living only
        // in update_config never inspects the defaults, so a bad default
        // would ship pre-validated by nothing.
        assert_config_floors(
            DEFAULT_MINT_FEE,
            DEFAULT_DVRF_TOP_UP_AMOUNT,
            DEFAULT_DECAY_PER_PERIOD,
            DEFAULT_DECAY_PERIOD_SECS,
            DEFAULT_MAX_REFUND_BPS,
        );

        move_to(deployer, OpsTreasuryConfig {
            mint_fee: DEFAULT_MINT_FEE,
            dvrf_top_up_amount: DEFAULT_DVRF_TOP_UP_AMOUNT,
            donation_cap: DEFAULT_DONATION_CAP,
            decay_per_period: DEFAULT_DECAY_PER_PERIOD,
            decay_period_secs: DEFAULT_DECAY_PERIOD_SECS,
            // Default automation_owner_address to deployer; admin updates pre-keyburn after
            // registering automation tasks from the chosen EOA.
            automation_owner_address: deployer_addr,
            low_balance_threshold: DEFAULT_LOW_BALANCE_THRESHOLD,
            max_refund_bps: DEFAULT_MAX_REFUND_BPS,
            admin: deployer_addr,
        });
    }

    /// H6: the anti-fossilization floors, shared by init_module and
    /// update_config. Every value here is frozen forever at AOE6 keyburn,
    /// so the enforcement point must make the fossilizable-bad states
    /// unrepresentable:
    ///   - decay_period_secs > 0 (divide-by-zero would brick every
    ///     non-carve-out burn -- the single most dangerous fossilizable state)
    ///   - dvrf_top_up_amount > 0 (zero starves dVRF -> minting freezes)
    ///   - decay_per_period <= mint_fee (sane cap / overflow guard)
    ///   - max_refund_bps <= 10_000
    fun assert_config_floors(
        mint_fee: u64,
        dvrf_top_up_amount: u64,
        decay_per_period: u64,
        decay_period_secs: u64,
        max_refund_bps: u64,
    ) {
        assert!(decay_period_secs > 0, error::invalid_argument(E_ZERO_DECAY_PERIOD));
        assert!(dvrf_top_up_amount > 0, error::invalid_argument(E_ZERO_DVRF_TOP_UP));
        assert!(decay_per_period <= mint_fee, error::invalid_argument(E_DECAY_TOO_HIGH));
        assert!(max_refund_bps <= BPS_DENOMINATOR, error::invalid_argument(E_MAX_REFUND_BPS_OUT_OF_RANGE));
    }

    // ================================================================
    // Friend functions
    // ================================================================

    /// Receive a Coin<SupraCoin> from the mint flow (called by nft::mint_pair).
    /// Taking a Coin avoids requiring a trustee signer here.
    public(friend) fun deposit_mint_fee(fee: Coin<SupraCoin>) acquires OpsTreasury, OpsTreasuryConfig {
        let treasury = borrow_global<OpsTreasury>(@deadmkt);
        coin::deposit<SupraCoin>(treasury.resource_address, fee);

        check_low_balance_internal();
    }

    /// Send `refund` SUPRA from ops_treasury to `sponsor_addr` (called by exits::burn_trustee_nft).
    public(friend) fun process_burn_refund(sponsor_addr: address, refund: u64) acquires OpsTreasury, OpsTreasuryConfig {
        let treasury = borrow_global<OpsTreasury>(@deadmkt);

        if (refund > 0) {
            let ops_signer = account::create_signer_with_capability(&treasury.signer_cap);
            coin::transfer<SupraCoin>(&ops_signer, sponsor_addr, refund);
        };

        check_low_balance_internal();
    }

    // ================================================================
    // Entry functions
    // ================================================================

    /// Donate SUPRA into ops_treasury.
    /// Balance-gated: rejects if current treasury balance >= donation_cap.
    /// (Soft cap -- concurrent races may overshoot by one tx amount; acceptable.)
    public entry fun donate(sender: &signer, amount: u64) acquires OpsTreasury, OpsTreasuryConfig {
        assert!(amount > 0, error::invalid_argument(E_DONATION_ZERO));

        let config = borrow_global<OpsTreasuryConfig>(@deadmkt);
        let treasury = borrow_global<OpsTreasury>(@deadmkt);

        let current_balance = coin::balance<SupraCoin>(treasury.resource_address);
        let sender_addr = signer::address_of(sender);

        // F8-FIX (2026-07-06): the old code emitted DonationRejected here and
        // THEN aborted -- but an abort rolls back events, so the emit was
        // dead observability. The abort code alone is the reject signal;
        // off-chain consumers see the failed tx with E_DONATION_CAP_REACHED.
        assert!(
            current_balance < config.donation_cap,
            error::invalid_state(E_DONATION_CAP_REACHED)
        );

        coin::transfer<SupraCoin>(sender, treasury.resource_address, amount);

        let new_balance = current_balance + amount;
        event::emit(DonationReceived {
            donor: sender_addr,
            amount,
            treasury_after: new_balance,
        });

        check_low_balance_internal();
    }

    /// Permissionless dVRF subscription top-up.
    /// Gates:
    ///   1. current dVRF balance < framework minimum (deposit::check_min_balance_client_v2)
    ///   2. ops_treasury balance >= dvrf_top_up_amount
    /// Sends fixed dvrf_top_up_amount SUPRA from ops_treasury to @deadmkt subscription.
    public entry fun fund_dvrf_subscription(_caller: &signer) acquires OpsTreasury, OpsTreasuryConfig {
        let config = borrow_global<OpsTreasuryConfig>(@deadmkt);
        let treasury = borrow_global<OpsTreasury>(@deadmkt);

        // Gate 1: framework's own minimum-balance check
        let dvrf_balance = deposit::check_client_fund(@deadmkt);
        let min_balance = deposit::check_min_balance_client_v2(@deadmkt);
        assert!(dvrf_balance < min_balance, error::invalid_state(E_DVRF_BALANCE_OK));

        // Gate 2: ops_treasury must have enough for the fixed top-up
        let top_up = config.dvrf_top_up_amount;
        let treasury_balance = coin::balance<SupraCoin>(treasury.resource_address);
        assert!(treasury_balance >= top_up, error::invalid_state(E_OPS_TREASURY_INSUFFICIENT));

        // Transfer from ops_treasury resource account into the dVRF subscription
        let ops_signer = account::create_signer_with_capability(&treasury.signer_cap);
        deposit::deposit_fund_v2(&ops_signer, @deadmkt, top_up);

        event::emit(DvrfFunded {
            amount: top_up,
            treasury_after: treasury_balance - top_up,
            dvrf_balance_after: dvrf_balance + top_up,
        });

        check_low_balance_internal();
    }

    /// Permissionless automation-owner top-up (item 1 resolution).
    /// Keeps the EOA that registered the automation tasks funded so the Supra
    /// framework can auto-withdraw per-epoch fees from that owner's account.
    /// Gates:
    ///   1. current owner balance < AUTOMATION_OWNER_TOP_UP_AMOUNT
    ///   2. ops_treasury balance >= AUTOMATION_OWNER_TOP_UP_AMOUNT
    public entry fun top_up_automation_owner(_caller: &signer) acquires OpsTreasury, OpsTreasuryConfig {
        let config = borrow_global<OpsTreasuryConfig>(@deadmkt);
        let treasury = borrow_global<OpsTreasury>(@deadmkt);
        let owner_addr = config.automation_owner_address;

        // Gate 1: owner balance must be below the threshold
        let owner_balance = coin::balance<SupraCoin>(owner_addr);
        assert!(owner_balance < AUTOMATION_OWNER_TOP_UP_AMOUNT, error::invalid_state(E_AUTOMATION_OWNER_FUNDED));

        // Gate 2: ops_treasury must have enough for the fixed top-up
        let top_up = AUTOMATION_OWNER_TOP_UP_AMOUNT;
        let treasury_balance = coin::balance<SupraCoin>(treasury.resource_address);
        assert!(treasury_balance >= top_up, error::invalid_state(E_OPS_TREASURY_INSUFFICIENT));

        // Transfer from ops_treasury resource account to the owner address
        let ops_signer = account::create_signer_with_capability(&treasury.signer_cap);
        coin::transfer<SupraCoin>(&ops_signer, owner_addr, top_up);

        event::emit(AutomationOwnerTopped {
            amount: top_up,
            owner: owner_addr,
            treasury_after: treasury_balance - top_up,
            owner_balance_after: owner_balance + top_up,
        });

        check_low_balance_internal();
    }

    /// Update AOE5 calibration constants. Pre-keyburn only.
    /// After AOE6 keyburn the admin field is the sentinel and this aborts.
    public entry fun update_config(
        admin: &signer,
        mint_fee: u64,
        dvrf_top_up_amount: u64,
        donation_cap: u64,
        decay_per_period: u64,
        decay_period_secs: u64,
        automation_owner_address: address,
        low_balance_threshold: u64,
        max_refund_bps: u64,
    ) acquires OpsTreasuryConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global_mut<OpsTreasuryConfig>(@deadmkt);

        assert!(config.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(config.admin == admin_addr, error::permission_denied(E_NOT_ADMIN));
        assert!(automation_owner_address != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        // H6: same floors as init_module (incl. max_refund_bps <= 10_000;
        // no bps floor -- admin can set 0 for a "full burn fee").
        assert_config_floors(mint_fee, dvrf_top_up_amount, decay_per_period,
            decay_period_secs, max_refund_bps);

        config.mint_fee = mint_fee;
        config.dvrf_top_up_amount = dvrf_top_up_amount;
        config.donation_cap = donation_cap;
        config.decay_per_period = decay_per_period;
        config.decay_period_secs = decay_period_secs;
        config.automation_owner_address = automation_owner_address;
        config.low_balance_threshold = low_balance_threshold;
        config.max_refund_bps = max_refund_bps;

        event::emit(OpsTreasuryConfigUpdated {
            mint_fee,
            dvrf_top_up_amount,
            donation_cap,
            decay_per_period,
            decay_period_secs,
            automation_owner_address,
            low_balance_threshold,
            max_refund_bps,
        });
    }

    /// AOE6 keyburn: replace admin with the sentinel address. One-way.
    /// After this, update_config will always abort with E_ADMIN_BURNED.
    public entry fun burn_admin(admin: &signer) acquires OpsTreasuryConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global_mut<OpsTreasuryConfig>(@deadmkt);

        assert!(config.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(config.admin == admin_addr, error::permission_denied(E_NOT_ADMIN));

        let previous = config.admin;
        config.admin = BURNED_ADMIN_SENTINEL;

        event::emit(AdminKeyBurned {
            previous_admin: previous,
            timestamp: supra_framework::timestamp::now_seconds(),
        });
    }

    // ================================================================
    // View functions
    // ================================================================

    #[view]
    public fun get_ops_treasury_balance(): u64 acquires OpsTreasury {
        let treasury = borrow_global<OpsTreasury>(@deadmkt);
        coin::balance<SupraCoin>(treasury.resource_address)
    }

    #[view]
    public fun get_ops_treasury_address(): address acquires OpsTreasury {
        let treasury = borrow_global<OpsTreasury>(@deadmkt);
        treasury.resource_address
    }

    #[view]
    public fun get_mint_fee(): u64 acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).mint_fee
    }

    #[view]
    public fun get_dvrf_top_up_amount(): u64 acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).dvrf_top_up_amount
    }

    #[view]
    public fun get_donation_cap(): u64 acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).donation_cap
    }

    #[view]
    public fun get_decay_per_period(): u64 acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).decay_per_period
    }

    #[view]
    public fun get_decay_period_secs(): u64 acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).decay_period_secs
    }

    #[view]
    public fun get_automation_owner_address(): address acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).automation_owner_address
    }

    #[view]
    public fun get_low_balance_threshold(): u64 acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).low_balance_threshold
    }

    #[view]
    /// Basis-points cap on burn-exit refunds. AOE5 rev5 constant.
    /// Refund formula (N>=2 branch): max_refund = mint_fee * bps / 10_000,
    /// nominal = max(0, max_refund - decay). Default 9500 (95%).
    /// Last-NFT carve-out is uncapped (drains residual).
    public fun get_max_refund_bps(): u64 acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).max_refund_bps
    }

    #[view]
    public fun get_admin(): address acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).admin
    }

    #[view]
    public fun is_admin_burned(): bool acquires OpsTreasuryConfig {
        borrow_global<OpsTreasuryConfig>(@deadmkt).admin == BURNED_ADMIN_SENTINEL
    }

    #[view]
    public fun is_below_low_balance(): bool acquires OpsTreasury {
        borrow_global<OpsTreasury>(@deadmkt).is_below_low_balance_threshold
    }

    // ================================================================
    // Internal helpers
    // ================================================================

    /// Check current treasury balance vs threshold; emit transition events only.
    /// Called at the end of every balance-changing operation.
    fun check_low_balance_internal() acquires OpsTreasury, OpsTreasuryConfig {
        let treasury = borrow_global_mut<OpsTreasury>(@deadmkt);
        let config = borrow_global<OpsTreasuryConfig>(@deadmkt);

        let balance = coin::balance<SupraCoin>(treasury.resource_address);
        let is_low = balance < config.low_balance_threshold;

        if (is_low && !treasury.is_below_low_balance_threshold) {
            treasury.is_below_low_balance_threshold = true;
            event::emit(TreasuryLowBalance {
                current_balance: balance,
                threshold: config.low_balance_threshold,
                days_of_runway: balance / AUTOMATION_DAILY_COST,
            });
        } else if (!is_low && treasury.is_below_low_balance_threshold) {
            treasury.is_below_low_balance_threshold = false;
            event::emit(TreasuryRecovered {
                current_balance: balance,
                threshold: config.low_balance_threshold,
            });
        };
    }

    // ================================================================
    // Test-only helpers
    // ================================================================

    #[test_only]
    public fun init_for_test(deployer: &signer) {
        init_module(deployer);
    }

    #[test_only]
    public fun get_automation_daily_cost(): u64 { AUTOMATION_DAILY_COST }

    #[test_only]
    public fun get_automation_owner_top_up_amount(): u64 { AUTOMATION_OWNER_TOP_UP_AMOUNT }

    #[test_only]
    public fun get_burned_admin_sentinel(): address { BURNED_ADMIN_SENTINEL }
}
