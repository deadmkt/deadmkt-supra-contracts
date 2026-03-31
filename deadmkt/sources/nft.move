/// DeadMKT NFT -- Standalone identity primitive
///
/// Creates soulbound Trustee + transferable Beneficiary NFT pairs.
/// The pair establishes a trust-separated keypair identity:
///   - Trustee: holds the Ed25519 private key, operates the node
///   - Beneficiary: receives all funds, controls withdrawal and burn
///
/// FRIENDS: deadmkt::escrow (calls record_registration + record_deregistration)
///
/// IMPORT PATHS: Adjust per VERIFIED_IMPORTS.md after Build 1A.
module deadmkt::nft {

    // ================================================================
    // Imports
    // ================================================================

    use std::signer;
    use std::vector;
    use std::error;

    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::timestamp;
    use supra_framework::event;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::object;

    use aptos_std::table::{Self, Table};

    // ================================================================
    // Friends -- enables escrow to call record_deregistration
    // NOTE: Won't compile standalone. Only resolves in unified package.
    // For standalone testing, comment out and change public(friend) to public.
    // ================================================================

    friend deadmkt::escrow;

    // R58: burn_pair fund-safety guard uses NFTRegistry.active_escrows
    // (not escrow::has_escrow -- that would create nft<->escrow circular dependency)

    // ================================================================
    // Error codes
    // ================================================================

    const E_INVALID_PUBKEY_LENGTH: u64 = 1;
    const E_ALREADY_HAS_NFT: u64 = 2;
    const E_INSUFFICIENT_FUNDS: u64 = 3;
    const E_NO_MINT_BOND: u64 = 4;
    const E_BOND_STILL_LOCKED: u64 = 5;
    const E_NOT_ADMIN: u64 = 6;
    const E_LOCK_TOO_SHORT: u64 = 7;
    const E_NOT_BENEFICIARY: u64 = 8;
    const E_NFT_NOT_FOUND: u64 = 9;
    const E_NFT_BURNED: u64 = 10;
    const E_INVALID_NEW_ADMIN: u64 = 11;
    const E_NO_PENDING_TRANSFER: u64 = 12;
    const E_NOT_PROPOSED_ADMIN: u64 = 13;
    const E_PENDING_TRANSFER_EXISTS: u64 = 14;
    const E_BURN_COOLDOWN: u64 = 15;        // R51: burn_cooldown_seconds not elapsed since deregistration
    const E_ESCROW_EXISTS: u64 = 16;         // R58: Escrow resource still exists -- deregister first

    // ================================================================
    // Constants
    // ================================================================

    /// Default bond: 10,000 SUPRA (8 decimals)
    const DEFAULT_BOND_AMOUNT: u64 = 1000000000000; // 10_000 * 1e8

    /// Default lock: 30 days in seconds
    const DEFAULT_BOND_LOCK_SECONDS: u64 = 2592000; // 30 * 24 * 60 * 60

    /// Minimum lock period: 1 minute
    const MIN_BOND_LOCK_SECONDS: u64 = 60;

    /// Default burn cooldown: 1 hour (R51)
    const DEFAULT_BURN_COOLDOWN_SECONDS: u64 = 3600;

    /// Ed25519 public key length
    const ED25519_PUBKEY_LENGTH: u64 = 32;

    /// Resource account seed for bond vault
    const BOND_VAULT_SEED: vector<u8> = b"deadmkt_bond_vault";

    // ================================================================
    // Resources -- module level (stored at @deadmkt)
    // ================================================================

    /// Module-controlled vault for holding bonded SUPRA.
    /// No private key exists for this address -- only module code moves funds.
    struct BondVault has key {
        signer_cap: SignerCapability,
        vault_address: address,
    }

    /// Global NFT registry tracking all minted pairs.
    struct NFTRegistry has key {
        next_id: u64,
        trustee_nfts: Table<u64, address>,      // nft_id -> trustee address
        beneficiary_nfts: Table<u64, address>,   // nft_id -> BeneficiaryNFT object address
        burned: Table<u64, bool>,                // nft_id -> true if burned
        deregistered_at: Table<u64, u64>,        // R51: nft_id -> timestamp of last deregister_trader
        active_escrows: Table<u64, bool>,        // R58: nft_id -> true if escrow registered
        total_minted: u64,                       // Only incremented, never decremented
    }

    /// Admin-configurable bond parameters.
    struct NftConfig has key {
        bond_amount: u64,
        bond_lock_seconds: u64,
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

    /// Refundable anti-spam bond, reclaimable after lock period.
    struct MintBond has key {
        nft_id: u64,
        amount: u64,
        unlock_at: u64,
        minted_at: u64,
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
        ed25519_pubkey: vector<u8>,
        bond_amount: u64,
        unlock_at: u64,
        timestamp: u64,
    }

    #[event]
    struct NFTPairBurned has drop, store {
        nft_id: u64,
        trustee: address,
        beneficiary: address,
        timestamp: u64,
    }

    #[event]
    struct MintBondReclaimed has drop, store {
        nft_id: u64,
        amount: u64,
        trustee: address,
        timestamp: u64,
    }

    #[event]
    struct BondConfigUpdated has drop, store {
        old_amount: u64,
        new_amount: u64,
        old_lock: u64,
        new_lock: u64,
        timestamp: u64,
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

        // Create bond vault resource account
        let (vault_signer, signer_cap) = account::create_resource_account(deployer, BOND_VAULT_SEED);
        let vault_address = signer::address_of(&vault_signer);

        // Register vault for SupraCoin so it can receive bond transfers
        if (!coin::is_account_registered<SupraCoin>(vault_address)) {
            coin::register<SupraCoin>(&vault_signer);
        };

        move_to(deployer, BondVault {
            signer_cap,
            vault_address,
        });

        move_to(deployer, NFTRegistry {
            next_id: 1,
            trustee_nfts: table::new(),
            beneficiary_nfts: table::new(),
            burned: table::new(),
            deregistered_at: table::new(),      // R51
            active_escrows: table::new(),       // R58
            total_minted: 0,
        });

        move_to(deployer, NftConfig {
            bond_amount: DEFAULT_BOND_AMOUNT,
            bond_lock_seconds: DEFAULT_BOND_LOCK_SECONDS,
            burn_cooldown_seconds: DEFAULT_BURN_COOLDOWN_SECONDS,   // R51: 1 hour
            admin: deployer_addr,
        });
    }

    // ================================================================
    // Entry functions
    // ================================================================

    /// Mint a Trustee + Beneficiary NFT pair with a refundable SUPRA bond.
    ///
    /// The trustee provides their Ed25519 public key (used for order signing)
    /// and designates a beneficiary address that receives the BeneficiaryNFT.
    ///
    /// After minting, the trustee must separately call escrow::register_trader()
    /// to begin trading on DeadMKT.
    public entry fun mint_pair(
        trustee: &signer,
        ed25519_pubkey: vector<u8>,
        beneficiary: address,
    ) acquires NftConfig, BondVault, NFTRegistry {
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

        let config = borrow_global<NftConfig>(@deadmkt);
        let bond_amount = config.bond_amount;
        let bond_lock_seconds = config.bond_lock_seconds;

        // --- Bond transfer ---

        if (bond_amount > 0) {
            assert!(
                coin::balance<SupraCoin>(trustee_addr) >= bond_amount,
                error::invalid_state(E_INSUFFICIENT_FUNDS)
            );

            let vault = borrow_global<BondVault>(@deadmkt);
            coin::transfer<SupraCoin>(trustee, vault.vault_address, bond_amount);
        };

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

        // Enable ungated transfer so beneficiary can freely transfer the NFT
        let transfer_ref = object::generate_transfer_ref(&constructor_ref);
        object::enable_ungated_transfer(&transfer_ref);

        // Transfer object from trustee (creator) to beneficiary
        let obj = object::address_to_object<BeneficiaryNFT>(obj_addr);
        object::transfer(trustee, obj, beneficiary);

        // --- Create MintBond ---

        let unlock_at = now + bond_lock_seconds;
        move_to(trustee, MintBond {
            nft_id,
            amount: bond_amount,
            unlock_at,
            minted_at: now,
        });

        // --- Registry entries ---

        table::add(&mut registry.trustee_nfts, nft_id, trustee_addr);
        table::add(&mut registry.beneficiary_nfts, nft_id, obj_addr);

        // --- Event ---

        event::emit(NFTPairMinted {
            nft_id,
            trustee: trustee_addr,
            beneficiary,
            ed25519_pubkey,
            bond_amount,
            unlock_at,
            timestamp: now,
        });
    }

    /// Reclaim the refundable bond after the lock period expires.
    /// Does NOT affect the NFT, escrow, or trading status.
    public entry fun reclaim_mint_bond(
        trustee: &signer,
    ) acquires MintBond, BondVault {
        let trustee_addr = signer::address_of(trustee);
        let now = timestamp::now_seconds();

        // Must own a TrusteeNFT
        assert!(exists<TrusteeNFT>(trustee_addr), error::not_found(E_NFT_NOT_FOUND));

        // Must have an outstanding bond
        assert!(exists<MintBond>(trustee_addr), error::not_found(E_NO_MINT_BOND));

        let bond = borrow_global<MintBond>(trustee_addr);
        let bond_nft_id = bond.nft_id;
        let bond_amount = bond.amount;

        // Lock must have expired
        assert!(now >= bond.unlock_at, error::permission_denied(E_BOND_STILL_LOCKED));

        // Transfer bond back to trustee
        if (bond_amount > 0) {
            let vault = borrow_global<BondVault>(@deadmkt);
            let vault_signer = account::create_signer_with_capability(&vault.signer_cap);
            coin::transfer<SupraCoin>(&vault_signer, trustee_addr, bond_amount);
        };

        // Destroy MintBond resource
        let MintBond { nft_id: _, amount: _, unlock_at: _, minted_at: _ } =
            move_from<MintBond>(trustee_addr);

        event::emit(MintBondReclaimed {
            nft_id: bond_nft_id,
            amount: bond_amount,
            trustee: trustee_addr,
            timestamp: now,
        });
    }

    /// Permanently destroy an NFT pair. Only the beneficiary can burn.
    ///
    /// If the bond hasn't been reclaimed but the lock has expired, the bond
    /// is auto-returned to the trustee during burn.
    ///
    /// R58: Escrow must be emptied and deregistered BEFORE burning.
    /// R51: Must wait burn_cooldown_seconds after deregistration -- gives
    ///      reporters time to submit violation proof before pubkey is destroyed.
    public entry fun burn_pair(
        beneficiary: &signer,
        nft_id: u64,
    ) acquires NFTRegistry, NftConfig, TrusteeNFT, BeneficiaryNFT, MintBond, BondVault {
        let beneficiary_addr = signer::address_of(beneficiary);
        let now = timestamp::now_seconds();

        let registry = borrow_global_mut<NFTRegistry>(@deadmkt);

        // --- Verify NFT exists and not already burned ---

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

        // --- Verify caller is current beneficiary ---

        let obj = object::address_to_object<BeneficiaryNFT>(obj_addr);
        let current_beneficiary = object::owner(obj);
        assert!(
            beneficiary_addr == current_beneficiary,
            error::permission_denied(E_NOT_BENEFICIARY)
        );

        // R58: Escrow fund-safety guard
        // Prevent permanent fund lockup. If escrow is still registered,
        // those funds become inaccessible after TrusteeNFT is destroyed.
        // Correct lifecycle: deregister_trader() -> reclaim_mint_bond() -> burn_pair()
        // active_escrows is set by escrow::register_trader (via record_registration)
        // and cleared by escrow::deregister_trader (via record_deregistration).
        assert!(
            !table::contains(&registry.active_escrows, nft_id),
            error::invalid_state(E_ESCROW_EXISTS)
        );

        // --- R51: Burn cooldown check ---
        // If this NFT was ever deregistered, enforce cooldown period.
        // Gives reporters time to submit commit violation proof before
        // the pubkey is destroyed (which would make proof unverifiable).
        if (table::contains(&registry.deregistered_at, nft_id)) {
            let dereg_time = *table::borrow(&registry.deregistered_at, nft_id);
            let config = borrow_global<NftConfig>(@deadmkt);
            assert!(
                now >= dereg_time + config.burn_cooldown_seconds,
                error::permission_denied(E_BURN_COOLDOWN)
            );
        };

        // --- Handle MintBond ---

        if (exists<MintBond>(trustee_addr)) {
            let bond = borrow_global<MintBond>(trustee_addr);

            // Bond lock must have expired (either reclaim or auto-return during burn)
            assert!(now >= bond.unlock_at, error::permission_denied(E_BOND_STILL_LOCKED));

            let bond_amount = bond.amount;

            // Auto-return bond to trustee
            if (bond_amount > 0) {
                let vault = borrow_global<BondVault>(@deadmkt);
                let vault_signer = account::create_signer_with_capability(&vault.signer_cap);
                coin::transfer<SupraCoin>(&vault_signer, trustee_addr, bond_amount);
            };

            // Destroy MintBond
            let MintBond { nft_id: _, amount: _, unlock_at: _, minted_at: _ } =
                move_from<MintBond>(trustee_addr);
        };

        // --- Destroy TrusteeNFT ---

        let TrusteeNFT { id: _, ed25519_pubkey: _, created_at: _ } =
            move_from<TrusteeNFT>(trustee_addr);

        // --- Destroy BeneficiaryNFT ---

        let BeneficiaryNFT { id: _, created_at: _ } =
            move_from<BeneficiaryNFT>(obj_addr);

        // --- Mark as burned in registry ---

        table::add(&mut registry.burned, nft_id, true);

        // total_minted NOT decremented -- historical count

        event::emit(NFTPairBurned {
            nft_id,
            trustee: trustee_addr,
            beneficiary: beneficiary_addr,
            timestamp: now,
        });
    }

    /// Update bond parameters for future mints.
    /// Existing MintBonds are NOT retroactively changed.
    /// bond_amount = 0 effectively disables the bond requirement.
    public entry fun update_bond_config(
        admin: &signer,
        new_bond_amount: u64,
        new_bond_lock_seconds: u64,
    ) acquires NftConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global_mut<NftConfig>(@deadmkt);

        assert!(admin_addr == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(
            new_bond_lock_seconds >= MIN_BOND_LOCK_SECONDS,
            error::invalid_argument(E_LOCK_TOO_SHORT)
        );

        let old_amount = config.bond_amount;
        let old_lock = config.bond_lock_seconds;

        config.bond_amount = new_bond_amount;
        config.bond_lock_seconds = new_bond_lock_seconds;

        event::emit(BondConfigUpdated {
            old_amount,
            new_amount: new_bond_amount,
            old_lock,
            new_lock: new_bond_lock_seconds,
            timestamp: timestamp::now_seconds(),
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
            !exists<PendingNftAdminTransfer>(@deadmkt),
            error::already_exists(E_PENDING_TRANSFER_EXISTS)
        );

        // Store pending transfer at module address
        // NOTE: We need the deployer's signer to move_to @deadmkt.
        // Since only admin can call this, and admin == deployer initially,
        // we store at admin's address instead for simplicity.
        // In production, use a resource account or store in NftConfig.
        //
        // ALTERNATIVE: Store inside NftConfig as an Option<PendingTransfer>.
        // This avoids the move_to issue entirely. Let's do that instead.
        // See the actual storage approach below -- we use a separate resource
        // at the admin's address.

        // Actually, the cleanest approach: store at @deadmkt since init_module
        // already has the deployer signer. For post-init storage, we need a
        // resource account or to restructure. Let's store it inline in NftConfig.
        //
        // REVISED: We cannot add fields to NftConfig after init. So we use the
        // admin's address as storage location for the pending transfer.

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

        // Pending transfer must exist at old admin's address
        assert!(
            exists<PendingNftAdminTransfer>(old_admin),
            error::not_found(E_NO_PENDING_TRANSFER)
        );

        let pending = borrow_global<PendingNftAdminTransfer>(old_admin);
        assert!(
            pending.new_admin == new_admin_addr,
            error::permission_denied(E_NOT_PROPOSED_ADMIN)
        );

        // Apply transfer
        config.admin = new_admin_addr;

        // Clean up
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
    // View functions -- used by escrow, settlement, and external queries
    // ================================================================

    // Get the current beneficiary (owner of the BeneficiaryNFT object).
    // Always returns the CURRENT holder -- follows transfers automatically.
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

    // Get the Ed25519 public key registered for a trustee's NFT.
    // Aborts if NFT has been burned (TrusteeNFT resource destroyed).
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

    // Get the trustee address for an NFT ID.
    // Returns address even for burned NFTs (registry entry persists).
    #[view]
    public fun get_trustee_address(nft_id: u64): address acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        assert!(
            table::contains(&registry.trustee_nfts, nft_id),
            error::not_found(E_NFT_NOT_FOUND)
        );
        *table::borrow(&registry.trustee_nfts, nft_id)
    }

    // Check if an address currently holds a TrusteeNFT.
    #[view]
    public fun is_trustee(addr: address): bool {
        exists<TrusteeNFT>(addr)
    }

    // Get total NFTs ever minted (includes burned).
    #[view]
    public fun get_total_minted(): u64 acquires NFTRegistry {
        borrow_global<NFTRegistry>(@deadmkt).total_minted
    }

    // Get current bond configuration.
    // Returns (bond_amount, bond_lock_seconds, burn_cooldown_seconds, admin).
    #[view]
    public fun get_nft_config(): (u64, u64, u64, address) acquires NftConfig {
        let config = borrow_global<NftConfig>(@deadmkt);
        (config.bond_amount, config.bond_lock_seconds, config.burn_cooldown_seconds, config.admin)
    }

    // Get mint bond status for a trustee address.
    // Returns (exists, nft_id, amount, unlock_at).
    // If no MintBond: (false, 0, 0, 0).
    #[view]
    public fun get_mint_bond(trustee_addr: address): (bool, u64, u64, u64) acquires MintBond {
        if (!exists<MintBond>(trustee_addr)) {
            return (false, 0, 0, 0)
        };
        let bond = borrow_global<MintBond>(trustee_addr);
        (true, bond.nft_id, bond.amount, bond.unlock_at)
    }

    // Get total SUPRA held in the bond vault.
    #[view]
    public fun get_bond_vault_balance(): u64 acquires BondVault {
        let vault = borrow_global<BondVault>(@deadmkt);
        coin::balance<SupraCoin>(vault.vault_address)
    }

    // Check if an NFT pair has been burned.
    #[view]
    public fun is_burned(nft_id: u64): bool acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        table::contains(&registry.burned, nft_id)
    }

    // Get the NFT ID owned by a trustee address.
    // Returns (true, id) if the address has a TrusteeNFT, (false, 0) otherwise.
    #[view]
    public fun get_trustee_nft_id(addr: address): (bool, u64) acquires TrusteeNFT {
        if (!exists<TrusteeNFT>(addr)) {
            return (false, 0)
        };
        let nft = borrow_global<TrusteeNFT>(addr);
        (true, nft.id)
    }

    // ================================================================
    // Friend functions -- called by escrow
    // ================================================================

    /// Record deregistration timestamp for R51 burn cooldown enforcement.
    /// Called by escrow::deregister_trader().
    /// Overwrites any previous value (re-register -> deregister cycle).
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
        // R58: Clear active escrow flag
        if (table::contains(&registry.active_escrows, nft_id)) {
            table::remove(&mut registry.active_escrows, nft_id);
        };
    }

    // ================================================================
    // Test helpers
    // ================================================================

    #[test_only]
    public fun init_for_test(deployer: &signer) {
        init_module(deployer);
    }
}
