/// DeadMKT NFT -- Standalone identity primitive
///
/// Creates soulbound Trustee + transferable Beneficiary NFT pairs.
/// The pair establishes a trust-separated identity:
///   - Trustee: holds the Ed25519 private key, operates the node
///   - Beneficiary: receives all funds, controls withdrawal
///   - Sponsor (NEW): capital provider; receives the mint-fee refund on burn
///
/// Three-role model + linear time-decay refund + bootstrap lockout +
/// last-NFT carve-out are implemented in exits.move (the burn orchestrator).
/// This module is the state + lookup layer; exits.move is the active layer.
///
/// FRIENDS: deadmkt::escrow (record_registration / record_deregistration),
///          deadmkt::exits  (set_burn_requested / destroy_pair / set_cohort_started)
module deadmkt::nft {

    // ================================================================
    // Imports
    // ================================================================

    use std::signer;
    use std::vector;
    use std::error;

    use supra_framework::timestamp;
    use supra_framework::event;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::object;

    use aptos_std::table::{Self, Table};

    use deadmkt::ops_treasury;
    use deadmkt::pool_config;

    // ================================================================
    // Friends
    // ================================================================

    friend deadmkt::escrow;
    friend deadmkt::exits;

    // ================================================================
    // Error codes
    // ================================================================

    const E_INVALID_PUBKEY_LENGTH: u64 = 1;
    const E_ALREADY_HAS_NFT: u64 = 2;
    const E_INSUFFICIENT_FUNDS: u64 = 3;
    const E_NOT_ADMIN: u64 = 6;
    const E_NOT_BENEFICIARY: u64 = 8;
    const E_NFT_NOT_FOUND: u64 = 9;
    const E_NFT_BURNED: u64 = 10;
    const E_INVALID_NEW_ADMIN: u64 = 11;
    const E_NO_PENDING_TRANSFER: u64 = 12;
    const E_NOT_PROPOSED_ADMIN: u64 = 13;
    const E_PENDING_TRANSFER_EXISTS: u64 = 14;
    const E_BURN_COOLDOWN: u64 = 15;            // R51: burn_cooldown_seconds not elapsed since deregistration
    const E_INVALID_SPONSOR: u64 = 17;          // sponsor == @0x0 not allowed
    const E_BURN_NOT_REQUESTED: u64 = 18;       // set_burn_requested called twice / destroy without request

    // ================================================================
    // Constants
    // ================================================================

    /// Default burn cooldown: 1 hour (R51 -- protects commit-violation reporting window)
    const DEFAULT_BURN_COOLDOWN_SECONDS: u64 = 3600;

    /// Ed25519 public key length
    const ED25519_PUBKEY_LENGTH: u64 = 32;

    // ================================================================
    // Resources -- module level (stored at @deadmkt)
    // ================================================================

    /// Global NFT registry tracking all minted pairs.
    struct NFTRegistry has key {
        next_id: u64,
        trustee_nfts: Table<u64, address>,       // nft_id -> trustee address
        beneficiary_nfts: Table<u64, address>,    // nft_id -> BeneficiaryNFT object address
        burned: Table<u64, bool>,                 // nft_id -> true if burned
        deregistered_at: Table<u64, u64>,         // R51: nft_id -> timestamp of last deregister_trader
        active_escrows: Table<u64, bool>,         // R58: nft_id -> true if escrow registered (set by escrow)
        sponsors: Table<u64, address>,            // nft_id -> sponsor address (immutable post-mint)
        burn_requested_at: Table<u64, u64>,       // nft_id -> batch number; membership == burn requested
        cohort_started_at: u64,                   // timestamp of last N: 0 -> 1 transition (bootstrap lockout source)
        total_minted: u64,                        // Only incremented, never decremented
    }

    /// Admin-configurable parameters.
    struct NftConfig has key {
        burn_cooldown_seconds: u64,     // R51: min seconds after deregister before burn allowed
        admin: address,
    }

    /// Pending two-step admin transfer.
    struct PendingNftAdminTransfer has key {
        new_admin: address,
        proposed_at: u64,
    }

    // ================================================================
    // Resources -- per-trustee (stored at trustee's address)
    // ================================================================

    /// Soulbound to trustee. One per address. No `store` = cannot be transferred.
    struct TrusteeNFT has key {
        id: u64,
        ed25519_pubkey: vector<u8>,
        created_at: u64,
    }

    // ================================================================
    // Resources -- per-object (stored at BeneficiaryNFT object address)
    // ================================================================

    /// Transferable NFT held by the beneficiary. Has `store` = object-transferable.
    struct BeneficiaryNFT has key, store {
        id: u64,
        created_at: u64,
    }

    // ================================================================
    // Events
    // ================================================================

    #[event]
    struct NFTPairMinted has drop, store {
        nft_id: u64,
        trustee: address,
        beneficiary: address,
        sponsor: address,
        ed25519_pubkey: vector<u8>,
        mint_fee_paid: u64,             // ops_treasury fee at the moment of mint
        timestamp: u64,
        cohort_started: bool,           // true if this mint started a new cohort (N: 0 -> 1)
    }

    #[event]
    struct NftAdminTransferProposed has drop, store {
        proposed_admin: address,
        proposed_by: address,
        timestamp: u64,
    }

    #[event]
    struct NftAdminTransferred has drop, store {
        old_admin: address,
        new_admin: address,
        timestamp: u64,
    }

    #[event]
    struct NftAdminTransferCancelled has drop, store {
        cancelled_by: address,
        timestamp: u64,
    }

    // ================================================================
    // init_module
    // ================================================================

    fun init_module(deployer: &signer) {
        let deployer_addr = signer::address_of(deployer);

        move_to(deployer, NFTRegistry {
            next_id: 1,
            trustee_nfts: table::new(),
            beneficiary_nfts: table::new(),
            burned: table::new(),
            deregistered_at: table::new(),
            active_escrows: table::new(),
            sponsors: table::new(),
            burn_requested_at: table::new(),
            cohort_started_at: 0,           // set on first 0 -> 1 mint
            total_minted: 0,
        });

        move_to(deployer, NftConfig {
            burn_cooldown_seconds: DEFAULT_BURN_COOLDOWN_SECONDS,
            admin: deployer_addr,
        });
    }

    // ================================================================
    // Entry functions
    // ================================================================

    /// Mint a Trustee + Beneficiary NFT pair.
    ///
    /// The trustee provides their Ed25519 public key (used for order signing),
    /// designates a beneficiary address that receives the BeneficiaryNFT, and
    /// designates a sponsor address that will receive the mint-fee refund on burn.
    ///
    /// The mint_fee SUPRA is withdrawn from the trustee at mint time and forwarded
    /// to ops_treasury for later refund or operational spend.
    ///
    /// If this mint pushes N from 0 to 1, the bootstrap lockout window starts
    /// (see exits.move BOOTSTRAP_GRACE_SECS).
    ///
    /// After minting, the trustee must separately call escrow::register_trader()
    /// to begin trading on DeadMKT.
    public entry fun mint_pair(
        trustee: &signer,
        ed25519_pubkey: vector<u8>,
        beneficiary: address,
        sponsor: address,
    ) acquires NFTRegistry {
        let trustee_addr = signer::address_of(trustee);
        let now = timestamp::now_seconds();

        // --- Validation ---

        assert!(
            vector::length(&ed25519_pubkey) == ED25519_PUBKEY_LENGTH,
            error::invalid_argument(E_INVALID_PUBKEY_LENGTH)
        );

        assert!(
            !exists<TrusteeNFT>(trustee_addr),
            error::already_exists(E_ALREADY_HAS_NFT)
        );

        assert!(sponsor != @0x0, error::invalid_argument(E_INVALID_SPONSOR));

        // --- Mint fee transfer ---

        let mint_fee = ops_treasury::get_mint_fee();
        if (mint_fee > 0) {
            assert!(
                coin::balance<SupraCoin>(trustee_addr) >= mint_fee,
                error::invalid_state(E_INSUFFICIENT_FUNDS)
            );
            let fee_coin = coin::withdraw<SupraCoin>(trustee, mint_fee);
            ops_treasury::deposit_mint_fee(fee_coin);
        };

        // --- Cohort tracking (bootstrap lockout source) ---
        //
        // If live_nft_count was 0 BEFORE this mint, this transitions N: 0 -> 1
        // and starts a new cohort window. The mint count increments later when
        // escrow::register_trader is called, but cohort_started_at fires here
        // so that a burn cannot beat a fresh cohort by minting + requesting
        // within the same block before any other NFT can mint in.
        let live_now = pool_config::get_live_nft_count();
        let cohort_started_flag = if (live_now == 0) {
            let r = borrow_global_mut<NFTRegistry>(@deadmkt);
            r.cohort_started_at = now;
            true
        } else { false };

        // --- Assign NFT ID ---

        let registry = borrow_global_mut<NFTRegistry>(@deadmkt);
        let nft_id = registry.next_id;
        registry.next_id = nft_id + 1;
        registry.total_minted = registry.total_minted + 1;

        // --- Create TrusteeNFT (soulbound at trustee's address) ---

        move_to(trustee, TrusteeNFT {
            id: nft_id,
            ed25519_pubkey: copy ed25519_pubkey,
            created_at: now,
        });

        // --- Create BeneficiaryNFT (as transferable object) ---

        let constructor_ref = object::create_object(trustee_addr);
        let obj_signer = object::generate_signer(&constructor_ref);
        let obj_addr = signer::address_of(&obj_signer);

        move_to(&obj_signer, BeneficiaryNFT {
            id: nft_id,
            created_at: now,
        });

        let transfer_ref = object::generate_transfer_ref(&constructor_ref);
        object::enable_ungated_transfer(&transfer_ref);

        let obj = object::address_to_object<BeneficiaryNFT>(obj_addr);
        object::transfer(trustee, obj, beneficiary);

        // --- Registry entries ---

        table::add(&mut registry.trustee_nfts, nft_id, trustee_addr);
        table::add(&mut registry.beneficiary_nfts, nft_id, obj_addr);
        table::add(&mut registry.sponsors, nft_id, sponsor);

        // --- Event ---

        event::emit(NFTPairMinted {
            nft_id,
            trustee: trustee_addr,
            beneficiary,
            sponsor,
            ed25519_pubkey,
            mint_fee_paid: mint_fee,
            timestamp: now,
            cohort_started: cohort_started_flag,
        });
    }

    /// Step 1 of admin transfer: propose a new admin.
    public entry fun propose_nft_admin_transfer(
        admin: &signer,
        new_admin: address,
    ) acquires NftConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<NftConfig>(@deadmkt);

        assert!(admin_addr == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(
            new_admin != @0x0 && new_admin != config.admin,
            error::invalid_argument(E_INVALID_NEW_ADMIN)
        );
        assert!(
            !exists<PendingNftAdminTransfer>(admin_addr),
            error::already_exists(E_PENDING_TRANSFER_EXISTS)
        );

        move_to(admin, PendingNftAdminTransfer {
            new_admin,
            proposed_at: timestamp::now_seconds(),
        });

        event::emit(NftAdminTransferProposed {
            proposed_admin: new_admin,
            proposed_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Step 2 of admin transfer: new admin confirms.
    public entry fun confirm_nft_admin_transfer(
        new_admin: &signer,
    ) acquires NftConfig, PendingNftAdminTransfer {
        let new_admin_addr = signer::address_of(new_admin);
        let config = borrow_global_mut<NftConfig>(@deadmkt);
        let old_admin = config.admin;

        assert!(
            exists<PendingNftAdminTransfer>(old_admin),
            error::not_found(E_NO_PENDING_TRANSFER)
        );

        let pending = borrow_global<PendingNftAdminTransfer>(old_admin);
        assert!(
            pending.new_admin == new_admin_addr,
            error::permission_denied(E_NOT_PROPOSED_ADMIN)
        );

        config.admin = new_admin_addr;

        let PendingNftAdminTransfer { new_admin: _, proposed_at: _ } =
            move_from<PendingNftAdminTransfer>(old_admin);

        event::emit(NftAdminTransferred {
            old_admin,
            new_admin: new_admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    /// Cancel a pending admin transfer (current admin only).
    public entry fun cancel_nft_admin_transfer(
        admin: &signer,
    ) acquires NftConfig, PendingNftAdminTransfer {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global<NftConfig>(@deadmkt);

        assert!(admin_addr == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(
            exists<PendingNftAdminTransfer>(admin_addr),
            error::not_found(E_NO_PENDING_TRANSFER)
        );

        let PendingNftAdminTransfer { new_admin: _, proposed_at: _ } =
            move_from<PendingNftAdminTransfer>(admin_addr);

        event::emit(NftAdminTransferCancelled {
            cancelled_by: admin_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // ================================================================
    // Friend functions -- called by exits.move (burn orchestrator)
    // ================================================================

    /// Mark an NFT as having an outstanding burn request.
    /// Idempotency: caller (exits.move) should assert !is_burn_requested first.
    public(friend) fun set_burn_requested(nft_id: u64, batch: u64) acquires NFTRegistry {
        let registry = borrow_global_mut<NFTRegistry>(@deadmkt);
        assert!(
            !table::contains(&registry.burn_requested_at, nft_id),
            error::invalid_state(E_BURN_NOT_REQUESTED)
        );
        table::add(&mut registry.burn_requested_at, nft_id, batch);
    }

    /// Destroy both NFTs and mark the pair as burned.
    /// Pre-condition: caller already ran tokens::burn_to_supra_for_exit +
    /// escrow::deregister_for_exit, so escrow + token state are clean.
    /// R58 fund-safety is absorbed by call ordering -- no separate check here.
    public(friend) fun destroy_pair(nft_id: u64) acquires NFTRegistry, TrusteeNFT, BeneficiaryNFT {
        let registry = borrow_global_mut<NFTRegistry>(@deadmkt);

        assert!(
            table::contains(&registry.trustee_nfts, nft_id),
            error::not_found(E_NFT_NOT_FOUND)
        );
        assert!(
            !table::contains(&registry.burned, nft_id),
            error::invalid_state(E_NFT_BURNED)
        );

        let trustee_addr = *table::borrow(&registry.trustee_nfts, nft_id);
        let obj_addr = *table::borrow(&registry.beneficiary_nfts, nft_id);

        let TrusteeNFT { id: _, ed25519_pubkey: _, created_at: _ } =
            move_from<TrusteeNFT>(trustee_addr);

        let BeneficiaryNFT { id: _, created_at: _ } =
            move_from<BeneficiaryNFT>(obj_addr);

        table::add(&mut registry.burned, nft_id, true);

        // Clear burn-request flag (the request is now consumed).
        if (table::contains(&registry.burn_requested_at, nft_id)) {
            table::remove(&mut registry.burn_requested_at, nft_id);
        };
    }

    /// Set cohort_started_at to `timestamp`. Called by exits.move when, in
    /// some flow, the cohort marker needs to be repositioned. Currently
    /// reserved for future use -- mint_pair handles the 0 -> 1 transition
    /// itself, but exposing this lets exits.move be the single source of
    /// truth for cohort policy.
    public(friend) fun set_cohort_started(timestamp: u64) acquires NFTRegistry {
        let registry = borrow_global_mut<NFTRegistry>(@deadmkt);
        registry.cohort_started_at = timestamp;
    }

    // ================================================================
    // Friend functions -- called by escrow
    // ================================================================

    /// R58: Called by escrow::register_trader().
    /// Marks nft_id as having an active escrow registration.
    public(friend) fun record_registration(nft_id: u64) acquires NFTRegistry {
        let registry = borrow_global_mut<NFTRegistry>(@deadmkt);
        if (!table::contains(&registry.active_escrows, nft_id)) {
            table::add(&mut registry.active_escrows, nft_id, true);
        };
    }

    /// R51: Called by escrow::deregister_trader().
    /// Records deregistration timestamp (burn cooldown) and clears active escrow flag (R58).
    public(friend) fun record_deregistration(nft_id: u64) acquires NFTRegistry {
        let registry = borrow_global_mut<NFTRegistry>(@deadmkt);
        let now = timestamp::now_seconds();
        if (table::contains(&registry.deregistered_at, nft_id)) {
            let entry = table::borrow_mut(&mut registry.deregistered_at, nft_id);
            *entry = now;
        } else {
            table::add(&mut registry.deregistered_at, nft_id, now);
        };
        if (table::contains(&registry.active_escrows, nft_id)) {
            table::remove(&mut registry.active_escrows, nft_id);
        };
    }

    // ================================================================
    // View functions
    // ================================================================

    /// Get the current beneficiary (owner of the BeneficiaryNFT object).
    /// Follows transfers automatically.
    #[view]
    public fun get_beneficiary(nft_id: u64): address acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        assert!(
            table::contains(&registry.beneficiary_nfts, nft_id),
            error::not_found(E_NFT_NOT_FOUND)
        );
        let obj_addr = *table::borrow(&registry.beneficiary_nfts, nft_id);
        let obj = object::address_to_object<BeneficiaryNFT>(obj_addr);
        object::owner(obj)
    }

    /// Get the Ed25519 public key registered for a trustee's NFT.
    /// Aborts if NFT has been burned (TrusteeNFT resource destroyed).
    #[view]
    public fun get_trustee_pubkey(nft_id: u64): vector<u8> acquires NFTRegistry, TrusteeNFT {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        assert!(
            table::contains(&registry.trustee_nfts, nft_id),
            error::not_found(E_NFT_NOT_FOUND)
        );
        assert!(
            !table::contains(&registry.burned, nft_id),
            error::invalid_state(E_NFT_BURNED)
        );

        let trustee_addr = *table::borrow(&registry.trustee_nfts, nft_id);
        let nft = borrow_global<TrusteeNFT>(trustee_addr);
        nft.ed25519_pubkey
    }

    /// Get the trustee address for an NFT ID.
    /// Returns address even for burned NFTs (registry entry persists).
    #[view]
    public fun get_trustee_address(nft_id: u64): address acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        assert!(
            table::contains(&registry.trustee_nfts, nft_id),
            error::not_found(E_NFT_NOT_FOUND)
        );
        *table::borrow(&registry.trustee_nfts, nft_id)
    }

    /// Check if an address currently holds a TrusteeNFT.
    #[view]
    public fun is_trustee(addr: address): bool {
        exists<TrusteeNFT>(addr)
    }

    /// Get total NFTs ever minted (includes burned).
    #[view]
    public fun get_total_minted(): u64 acquires NFTRegistry {
        borrow_global<NFTRegistry>(@deadmkt).total_minted
    }

    /// Get NFT config: (burn_cooldown_seconds, admin).
    #[view]
    public fun get_nft_config(): (u64, address) acquires NftConfig {
        let config = borrow_global<NftConfig>(@deadmkt);
        (config.burn_cooldown_seconds, config.admin)
    }

    /// Check if an NFT pair has been burned.
    #[view]
    public fun is_burned(nft_id: u64): bool acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        table::contains(&registry.burned, nft_id)
    }

    /// Get the NFT ID owned by a trustee address.
    /// Returns (true, id) if the address has a TrusteeNFT, (false, 0) otherwise.
    #[view]
    public fun get_trustee_nft_id(addr: address): (bool, u64) acquires TrusteeNFT {
        if (!exists<TrusteeNFT>(addr)) {
            return (false, 0)
        };
        let nft = borrow_global<TrusteeNFT>(addr);
        (true, nft.id)
    }

    /// True if an NFT has an outstanding burn request.
    #[view]
    public fun is_burn_requested(nft_id: u64): bool acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        table::contains(&registry.burn_requested_at, nft_id)
    }

    /// Batch number at which the burn was requested (0 if not requested).
    #[view]
    public fun get_burn_request_batch(nft_id: u64): u64 acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        if (table::contains(&registry.burn_requested_at, nft_id)) {
            *table::borrow(&registry.burn_requested_at, nft_id)
        } else {
            0
        }
    }

    /// Sponsor address for an NFT (capital provider; receives burn refund).
    #[view]
    public fun get_sponsor(nft_id: u64): address acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        assert!(
            table::contains(&registry.sponsors, nft_id),
            error::not_found(E_NFT_NOT_FOUND)
        );
        *table::borrow(&registry.sponsors, nft_id)
    }

    /// True if the NFT was deregistered at some point (R51 cooldown source).
    #[view]
    public fun was_deregistered(nft_id: u64): bool acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        table::contains(&registry.deregistered_at, nft_id)
    }

    /// Timestamp of last deregistration (0 if never deregistered).
    #[view]
    public fun get_dereg_time(nft_id: u64): u64 acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        if (table::contains(&registry.deregistered_at, nft_id)) {
            *table::borrow(&registry.deregistered_at, nft_id)
        } else {
            0
        }
    }

    /// Timestamp at which the TrusteeNFT was created (tenure source for decay).
    /// Aborts if NFT is burned (TrusteeNFT destroyed).
    #[view]
    public fun get_mint_timestamp(nft_id: u64): u64 acquires NFTRegistry, TrusteeNFT {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        assert!(
            table::contains(&registry.trustee_nfts, nft_id),
            error::not_found(E_NFT_NOT_FOUND)
        );
        assert!(
            !table::contains(&registry.burned, nft_id),
            error::invalid_state(E_NFT_BURNED)
        );
        let trustee_addr = *table::borrow(&registry.trustee_nfts, nft_id);
        let nft = borrow_global<TrusteeNFT>(trustee_addr);
        nft.created_at
    }

    /// Timestamp of last N: 0 -> 1 transition (bootstrap lockout source).
    /// Returns 0 if no mint has ever happened.
    #[view]
    public fun get_cohort_started_at(): u64 acquires NFTRegistry {
        borrow_global<NFTRegistry>(@deadmkt).cohort_started_at
    }

    // ================================================================
    // Test helpers
    // ================================================================

    #[test_only]
    public fun init_for_test(deployer: &signer) {
        init_module(deployer);
    }

    #[test_only]
    public fun get_default_burn_cooldown_seconds(): u64 { DEFAULT_BURN_COOLDOWN_SECONDS }
}
