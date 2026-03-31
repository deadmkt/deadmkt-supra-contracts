/// nft.move -- Formal Specification
///
/// Invariants, pre/post conditions, and abort conditions for the
/// Trustee + Beneficiary NFT pair identity primitive.
spec deadmkt::nft {

    // ================================================================
    // Module-level invariants
    // ================================================================

    spec module {
        // next_id starts at 1 and only increments
        invariant [global] exists<NFTRegistry>(@deadmkt) ==>
            global<NFTRegistry>(@deadmkt).next_id >= 1;

        // NftConfig bond_lock_seconds >= MIN_BOND_LOCK_SECONDS (60)
        invariant [global] exists<NftConfig>(@deadmkt) ==>
            global<NftConfig>(@deadmkt).bond_lock_seconds >= 60;

        // Admin is never @0x0
        invariant [global] exists<NftConfig>(@deadmkt) ==>
            global<NftConfig>(@deadmkt).admin != @0x0;
    }

    // ================================================================
    // init_module
    //
    // Creates resource account with seed b"deadmkt_bond_vault".
    // Registers vault for SupraCoin.
    // ================================================================

    spec init_module(deployer: &signer) {
        let deployer_addr = signer::address_of(deployer);

        requires !exists<BondVault>(@deadmkt);
        requires !exists<NFTRegistry>(@deadmkt);
        requires !exists<NftConfig>(@deadmkt);

        ensures exists<BondVault>(@deadmkt);
        ensures exists<NFTRegistry>(@deadmkt);
        ensures exists<NftConfig>(@deadmkt);

        ensures global<NFTRegistry>(@deadmkt).next_id == 1;
        ensures global<NFTRegistry>(@deadmkt).total_minted == 0;

        ensures global<NftConfig>(@deadmkt).bond_amount == 1000000000000; // 10,000 SUPRA
        ensures global<NftConfig>(@deadmkt).bond_lock_seconds == 2592000; // 30 days
        ensures global<NftConfig>(@deadmkt).admin == deployer_addr;
    }

    // ================================================================
    // mint_pair
    //
    // Creates TrusteeNFT (soulbound at trustee addr),
    // BeneficiaryNFT (transferable object sent to beneficiary),
    // MintBond (refundable after lock period).
    // Transfers bond_amount SupraCoin from trustee to vault.
    // Increments pool_config::live_nft_count.
    // ================================================================

    spec mint_pair(
        trustee: &signer,
        ed25519_pubkey: vector<u8>,
        beneficiary: address,
    ) {
        let trustee_addr = signer::address_of(trustee);

        aborts_if len(ed25519_pubkey) != 32 with std::error::invalid_argument(E_INVALID_PUBKEY_LENGTH);
        aborts_if exists<TrusteeNFT>(trustee_addr) with std::error::already_exists(E_ALREADY_HAS_NFT);

        ensures exists<TrusteeNFT>(trustee_addr);
        ensures exists<MintBond>(trustee_addr);
        ensures global<TrusteeNFT>(trustee_addr).ed25519_pubkey == ed25519_pubkey;

        ensures global<NFTRegistry>(@deadmkt).next_id ==
            old(global<NFTRegistry>(@deadmkt).next_id) + 1;
        ensures global<NFTRegistry>(@deadmkt).total_minted ==
            old(global<NFTRegistry>(@deadmkt).total_minted) + 1;
    }

    // ================================================================
    // reclaim_mint_bond
    //
    // Trustee reclaims bond after lock period expires.
    // Transfers bond_amount SupraCoin from vault back to trustee.
    // ================================================================

    spec reclaim_mint_bond(trustee: &signer) {
        let trustee_addr = signer::address_of(trustee);

        aborts_if !exists<TrusteeNFT>(trustee_addr) with std::error::not_found(E_NFT_NOT_FOUND);
        aborts_if !exists<MintBond>(trustee_addr) with std::error::not_found(E_NO_MINT_BOND);

        ensures !exists<MintBond>(trustee_addr);
        ensures exists<TrusteeNFT>(trustee_addr); // NFT unaffected
    }

    // ================================================================
    // burn_pair
    //
    // Beneficiary burns the pair. Destroys TrusteeNFT, BeneficiaryNFT,
    // MintBond (if still exists). Marks nft_id as burned in
    // NFTRegistry.burned table. Decrements pool_config::live_nft_count.
    // total_minted is NOT decremented.
    // ================================================================

    spec burn_pair(beneficiary: &signer, nft_id: u64) {
        // R58: Cannot burn if escrow is still registered
        // (active_escrows flag set by record_registration, cleared by record_deregistration)
        aborts_if exists<NFTRegistry>(@deadmkt) &&
            table::spec_contains(global<NFTRegistry>(@deadmkt).active_escrows, nft_id)
            with std::error::invalid_state(E_ESCROW_EXISTS);

        ensures global<NFTRegistry>(@deadmkt).total_minted ==
            old(global<NFTRegistry>(@deadmkt).total_minted);
    }

    // ================================================================
    // update_bond_config
    // ================================================================

    spec update_bond_config(
        admin: &signer,
        new_bond_amount: u64,
        new_bond_lock_seconds: u64,
    ) {
        let admin_addr = signer::address_of(admin);
        let config = global<NftConfig>(@deadmkt);

        aborts_if admin_addr != config.admin with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if new_bond_lock_seconds < 60 with std::error::invalid_argument(E_LOCK_TOO_SHORT);

        ensures global<NftConfig>(@deadmkt).bond_amount == new_bond_amount;
        ensures global<NftConfig>(@deadmkt).bond_lock_seconds == new_bond_lock_seconds;
        ensures global<NftConfig>(@deadmkt).admin == old(global<NftConfig>(@deadmkt).admin);
    }

    // ================================================================
    // Admin transfer (two-step)
    // ================================================================

    spec propose_nft_admin_transfer(admin: &signer, new_admin: address) {
        let admin_addr = signer::address_of(admin);
        let config = global<NftConfig>(@deadmkt);

        aborts_if admin_addr != config.admin with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if new_admin == @0x0 || new_admin == config.admin
            with std::error::invalid_argument(E_INVALID_NEW_ADMIN);
        aborts_if exists<PendingNftAdminTransfer>(@deadmkt)
            with std::error::already_exists(E_PENDING_TRANSFER_EXISTS);

        ensures global<NftConfig>(@deadmkt).admin == old(global<NftConfig>(@deadmkt).admin);
    }

    spec confirm_nft_admin_transfer(new_admin: &signer) {
        let new_admin_addr = signer::address_of(new_admin);

        ensures global<NftConfig>(@deadmkt).admin == new_admin_addr;
    }

    spec cancel_nft_admin_transfer(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let config = global<NftConfig>(@deadmkt);

        aborts_if admin_addr != config.admin with std::error::permission_denied(E_NOT_ADMIN);

        ensures global<NftConfig>(@deadmkt).admin == old(global<NftConfig>(@deadmkt).admin);
    }

    // ================================================================
    // Friend functions
    // ================================================================

    // record_registration (R58)
    // Called by escrow::register_trader. Sets active_escrows flag.
    spec record_registration(nft_id: u64) {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    // record_deregistration (R51 + R58)
    // Called by escrow::deregister_trader.
    // Sets deregistered_at timestamp. Clears active_escrows flag.
    spec record_deregistration(nft_id: u64) {
        aborts_if !exists<NFTRegistry>(@deadmkt);
        // active_escrows entry removed for nft_id
        ensures !table::spec_contains(global<NFTRegistry>(@deadmkt).active_escrows, nft_id);
    }

    // ================================================================
    // View functions
    // ================================================================

    spec is_trustee(addr: address): bool {
        ensures result == exists<TrusteeNFT>(addr);
    }

    spec is_burned(nft_id: u64): bool {
        aborts_if !exists<NFTRegistry>(@deadmkt);
        // Checks NFTRegistry.burned table (explicit flag, not resource existence)
    }

    spec get_total_minted(): u64 {
        aborts_if !exists<NFTRegistry>(@deadmkt);
        ensures result == global<NFTRegistry>(@deadmkt).total_minted;
    }

    spec get_trustee_address(nft_id: u64): address {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    // get_beneficiary is the actual function name (not get_beneficiary_nft_address)
    spec get_beneficiary(nft_id: u64): address {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    // get_trustee_pubkey is the actual function name (not get_ed25519_pubkey)
    spec get_trustee_pubkey(nft_id: u64): vector<u8> {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    // get_nft_config returns (bond_amount, bond_lock_seconds, burn_cooldown_seconds, admin)
    spec get_nft_config(): (u64, u64, u64, address) {
        aborts_if !exists<NftConfig>(@deadmkt);
    }

    // get_mint_bond returns (exists, amount, unlock_at, nft_id)
    // Returns (false, 0, 0, 0) if no MintBond exists at the address.
    spec get_mint_bond(trustee_addr: address): (bool, u64, u64, u64) {
        // Never aborts -- returns default tuple if not found
    }

    // get_bond_vault_balance returns the SupraCoin balance held by the vault resource account.
    spec get_bond_vault_balance(): u64 {
        aborts_if !exists<BondVault>(@deadmkt);
    }

    // get_trustee_nft_id returns (has_nft, nft_id) for a given address.
    // Returns (false, 0) if no TrusteeNFT exists.
    spec get_trustee_nft_id(addr: address): (bool, u64) {
        // Never aborts -- returns default tuple if not found
    }
}
