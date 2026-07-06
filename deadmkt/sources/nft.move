/// DeadMKT NFT -- Standalone identity primitive
///
/// Mints a single soulbound Trustee NFT per operator (DMKT14: the
/// transferable Beneficiary NFT was removed). Identity roles:
///   - Trustee: holds the Ed25519 private key, operates the node, signs
///     every fund-exit path, and is the on-chain owner of the NFT.
///   - Sponsor: capital provider (an address, not an NFT); receives the
///     mint-fee refund on burn. Stored immutably at mint.
///   - Payout: where trading yield + exit proceeds go. NOT stored on-chain;
///     supplied per-call as a `recipient` argument by the node from its
///     config (see exits.move / tokens.move).
///
/// Linear time-decay refund + bootstrap lockout + last-NFT carve-out are
/// implemented in exits.move (the burn orchestrator). This module is the
/// state + lookup layer; exits.move is the active layer.
///
/// FRIENDS: deadmkt::escrow (record_deregistration),
///          deadmkt::exits  (destroy_trustee_nft)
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

    use aptos_std::table::{Self, Table};

    use deadmkt::ops_treasury;
    // (pool_config import dropped 2026-07-06: the cohort trigger now reads
    // the registry's own unburned count, not live_nft_count -- H3.)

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
    const E_NFT_NOT_FOUND: u64 = 9;
    const E_NFT_BURNED: u64 = 10;
    const E_INVALID_NEW_ADMIN: u64 = 11;
    const E_NO_PENDING_TRANSFER: u64 = 12;
    const E_NOT_PROPOSED_ADMIN: u64 = 13;
    const E_PENDING_TRANSFER_EXISTS: u64 = 14;
    // 15 RETIRED (was E_BURN_COOLDOWN -- R51 deleted by H2; value reserved).
    const E_INVALID_SPONSOR: u64 = 17;          // sponsor == @0x0 not allowed
    const E_ADMIN_BURNED: u64 = 18;             // H1: admin is the keyburn sentinel

    // ================================================================
    // Constants
    // ================================================================

    /// VESTIGIAL (H2, 2026-07-06): R51's burn cooldown was replaced by the
    /// quiet-period gate in exits.move; nothing on-chain reads this value
    /// anymore. The field + get_nft_config() view shape are retained ONLY
    /// for node compatibility (the setup crate parses burn_cooldown_seconds)
    /// -- drop both at the next coordinated node ABI change.
    const DEFAULT_BURN_COOLDOWN_SECONDS: u64 = 3600;

    /// H1: keyburn sentinel (mirrors ops_treasury). The nft admin is burned
    /// symmetrically with the other three -- the standard (Section 5 / I8)
    /// demands every admin identity be verifiably relinquished, and post-H2
    /// this admin's only remaining act was proposing transfers of itself.
    const BURNED_ADMIN_SENTINEL: address = @0x0;

    /// Ed25519 public key length
    const ED25519_PUBKEY_LENGTH: u64 = 32;

    /// H4: pre-registration judgeability window (seconds from created_at).
    /// A minted-but-never-registered trustee cannot be third-party-resolved
    /// or fallback-burned until this grace has passed -- closes the
    /// join-griefing hole (is_active is false pre-registration, which under
    /// the old fallback gate made fresh mints instantly burnable by anyone).
    /// Floor: > 0 AND >= MintConfig.first_mint_hold_secs, so a living trustee
    /// can always claim their first mint before becoming judgeable; the
    /// relational half is asserted in tokens::update_mint_config + init (H6).
    /// No update path -- floor lives as an H7 spec pin + pinning unit test.
    const UNREGISTERED_GRACE_SECS: u64 = 2_592_000; // 30 days

    // ================================================================
    // Resources -- module level (stored at @deadmkt)
    // ================================================================

    /// Global NFT registry tracking all minted trustee NFTs.
    struct NFTRegistry has key {
        next_id: u64,
        trustee_nfts: Table<u64, address>,       // nft_id -> trustee address
        burned: Table<u64, bool>,                 // nft_id -> true if burned
        deregistered_at: Table<u64, u64>,         // R51: nft_id -> timestamp of last deregister_trader
        sponsors: Table<u64, address>,            // nft_id -> sponsor address (immutable post-mint)
        cohort_started_at: u64,                   // timestamp of last unburned 0 -> 1 transition (bootstrap lockout source)
        total_minted: u64,                        // Only incremented, never decremented
        // H3: burned counter. unburned = total_minted - burned_count is the
        // membership count for ALL exit-side N (refund denominator, carve-out
        // trigger) -- incremented at mint, decremented at the terminal burn,
        // nowhere else (H7 lemma d: one increment site, one decrement site).
        // live_nft_count (pool_config) remains a pool-sizing metric only.
        burned_count: u64,
    }

    /// Admin-configurable parameters.
    struct NftConfig has key {
        burn_cooldown_seconds: u64,     // VESTIGIAL post-H2 (see DEFAULT_BURN_COOLDOWN_SECONDS)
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
    // Events
    // ================================================================

    #[event]
    struct TrusteeNftMinted has drop, store {
        nft_id: u64,
        trustee: address,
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

    #[event]
    /// H1 keyburn: the nft admin was replaced with the sentinel.
    struct AdminKeyBurned has drop, store {
        previous_admin: address,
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
            burned: table::new(),
            deregistered_at: table::new(),
            sponsors: table::new(),
            cohort_started_at: 0,           // set on first 0 -> 1 mint
            total_minted: 0,
            burned_count: 0,
        });

        move_to(deployer, NftConfig {
            burn_cooldown_seconds: DEFAULT_BURN_COOLDOWN_SECONDS,
            admin: deployer_addr,
        });
    }

    // ================================================================
    // Entry functions
    // ================================================================

    /// Mint a single soulbound Trustee NFT.
    ///
    /// The trustee provides their Ed25519 public key (used for order signing)
    /// and designates a sponsor address that will receive the mint-fee refund
    /// on burn. There is no beneficiary NFT (DMKT14): trading yield + exit
    /// proceeds flow to a `recipient` address supplied per-call by the node.
    ///
    /// The mint_fee SUPRA is withdrawn from the trustee at mint time and forwarded
    /// to ops_treasury for later refund or operational spend.
    ///
    /// If this mint pushes N from 0 to 1, the bootstrap lockout window starts
    /// (see exits.move BOOTSTRAP_GRACE_SECS).
    ///
    /// After minting, the trustee must separately call escrow::register_trader()
    /// to begin trading on DeadMKT.
    public entry fun mint_trustee_nft(
        trustee: &signer,
        ed25519_pubkey: vector<u8>,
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
        // H3: keyed on the UNBURNED count (total_minted - burned_count), not
        // the live (heartbeat) count. Unburned hits 0 only at genuine full
        // wind-down -- exactly when a fresh bootstrap window should arm. The
        // old live-count trigger could re-arm mid-cohort after a mass reap
        // (the cohort-reset quirk, dead by construction now).
        let cohort_started_flag = {
            let r = borrow_global_mut<NFTRegistry>(@deadmkt);
            if (r.total_minted == r.burned_count) {
                r.cohort_started_at = now;
                true
            } else { false }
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

        // --- Registry entries ---

        table::add(&mut registry.trustee_nfts, nft_id, trustee_addr);
        table::add(&mut registry.sponsors, nft_id, sponsor);

        // --- Event ---

        event::emit(TrusteeNftMinted {
            nft_id,
            trustee: trustee_addr,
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

        assert!(config.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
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

        // H1 resurrection guard: a confirm must never overwrite the keyburn
        // sentinel (burn_admin also refuses to run with a transfer pending --
        // guarded in-contract at BOTH ends).
        assert!(
            old_admin != BURNED_ADMIN_SENTINEL,
            error::permission_denied(E_ADMIN_BURNED)
        );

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

        assert!(config.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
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

    /// H1 keyburn: replace the nft admin with the sentinel. One-way.
    /// Resurrection guard: aborts while an admin transfer is pending (a
    /// pre-burn pending transfer would otherwise overwrite the sentinel at
    /// confirm time).
    public entry fun burn_admin(admin: &signer) acquires NftConfig {
        let admin_addr = signer::address_of(admin);
        let config = borrow_global_mut<NftConfig>(@deadmkt);

        assert!(config.admin != BURNED_ADMIN_SENTINEL, error::permission_denied(E_ADMIN_BURNED));
        assert!(admin_addr == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(
            !exists<PendingNftAdminTransfer>(admin_addr),
            error::already_exists(E_PENDING_TRANSFER_EXISTS)
        );

        let previous = config.admin;
        config.admin = BURNED_ADMIN_SENTINEL;

        event::emit(AdminKeyBurned {
            previous_admin: previous,
            timestamp: timestamp::now_seconds(),
        });
    }

    #[view]
    /// H1b: true once the nft admin is the keyburn sentinel.
    public fun is_admin_burned(): bool acquires NftConfig {
        borrow_global<NftConfig>(@deadmkt).admin == BURNED_ADMIN_SENTINEL
    }

    // ================================================================
    // Friend functions -- called by exits.move (burn orchestrator)
    // ================================================================

    /// Destroy the trustee NFT and mark it burned.
    /// Pre-condition: caller already ran tokens::convert_full_remainder_for_exit
    /// + escrow::deregister_for_exit + destroy_escrow_for_exit, so escrow +
    /// token state are clean.
    /// R58 fund-safety is absorbed by call ordering -- no separate check here.
    public(friend) fun destroy_trustee_nft(nft_id: u64) acquires NFTRegistry, TrusteeNFT {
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

        let TrusteeNFT { id: _, ed25519_pubkey: _, created_at: _ } =
            move_from<TrusteeNFT>(trustee_addr);

        table::add(&mut registry.burned, nft_id, true);
        // H3: the ONE decrement site of the unburned count (lemma d).
        registry.burned_count = registry.burned_count + 1;
    }

    // ================================================================
    // Friend functions -- called by escrow
    // ================================================================

    /// Called by escrow's deregister paths. Records the deregistration
    /// timestamp. (H2 note: the R51 burn-cooldown that used to consume this
    /// timestamp was deleted -- the quiet-period gate replaced it; the
    /// timestamp remains for the was_deregistered/get_dereg_time views.)
    /// R58 fund-safety is absorbed by call ordering in
    /// exits::burn_trustee_nft, not a flag here.
    public(friend) fun record_deregistration(nft_id: u64) acquires NFTRegistry {
        let registry = borrow_global_mut<NFTRegistry>(@deadmkt);
        let now = timestamp::now_seconds();
        if (table::contains(&registry.deregistered_at, nft_id)) {
            let entry = table::borrow_mut(&mut registry.deregistered_at, nft_id);
            *entry = now;
        } else {
            table::add(&mut registry.deregistered_at, nft_id, now);
        };
    }

    // ================================================================
    // View functions
    // ================================================================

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

    // H3: unburned membership count = total_minted - burned_count. The N for
    // ALL exit-side uses (refund denominator, carve-out trigger). A minted-
    // but-never-heartbeat NFT counts; a reaped/deregistered one still counts
    // until its terminal burn. Pool sizing keeps using live_nft_count.
    #[view]
    public fun get_unburned_count(): u64 acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        registry.total_minted - registry.burned_count
    }

    // Get NFT config: (burn_cooldown_seconds, admin).
    #[view]
    public fun get_nft_config(): (u64, address) acquires NftConfig {
        let config = borrow_global<NftConfig>(@deadmkt);
        (config.burn_cooldown_seconds, config.admin)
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

    // Sponsor address for an NFT (capital provider; receives burn refund).
    #[view]
    public fun get_sponsor(nft_id: u64): address acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        assert!(
            table::contains(&registry.sponsors, nft_id),
            error::not_found(E_NFT_NOT_FOUND)
        );
        *table::borrow(&registry.sponsors, nft_id)
    }

    // True if the NFT was deregistered at some point (R51 cooldown source).
    #[view]
    public fun was_deregistered(nft_id: u64): bool acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        table::contains(&registry.deregistered_at, nft_id)
    }

    // Timestamp of last deregistration (0 if never deregistered).
    #[view]
    public fun get_dereg_time(nft_id: u64): u64 acquires NFTRegistry {
        let registry = borrow_global<NFTRegistry>(@deadmkt);
        if (table::contains(&registry.deregistered_at, nft_id)) {
            *table::borrow(&registry.deregistered_at, nft_id)
        } else {
            0
        }
    }

    // Timestamp at which the TrusteeNFT was created (tenure source for decay).
    // Aborts if NFT is burned (TrusteeNFT destroyed).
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

    // Timestamp of last N: 0 -> 1 transition (bootstrap lockout source).
    // Returns 0 if no mint has ever happened.
    #[view]
    public fun get_cohort_started_at(): u64 acquires NFTRegistry {
        borrow_global<NFTRegistry>(@deadmkt).cohort_started_at
    }

    // H4: pre-registration judgeability window (see UNREGISTERED_GRACE_SECS).
    #[view]
    public fun get_unregistered_grace_secs(): u64 { UNREGISTERED_GRACE_SECS }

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
