/// nft.move -- Formal Specification
///
/// Invariants, pre/post conditions, and abort conditions for the
/// single Trustee NFT identity primitive (DMKT14: beneficiary removed).
spec deadmkt::nft {

    // ================================================================
    // Module-level invariants
    // ================================================================

    spec module {
        // next_id starts at 1 and only increments
        invariant [global] exists<NFTRegistry>(@deadmkt) ==>
            global<NFTRegistry>(@deadmkt).next_id >= 1;

        // H1 (2026-07-06): the old "admin is never @0x0" invariant is GONE
        // BY DESIGN -- @0x0 is now the keyburn sentinel, and admin == @0x0
        // IS the (permanent) burned state. The invariant that survives:
        // only burn_admin can write the sentinel (propose/confirm reject
        // @0x0 as a new admin, and confirm asserts the admin is not the
        // sentinel -- the resurrection guard).

        // H7 spec pin: UNREGISTERED_GRACE_SECS floor (> 0; the relational
        // half, >= first_mint_hold, is asserted in tokens at init+update).
        invariant UNREGISTERED_GRACE_SECS > 0;
    }

    // ================================================================
    // init_module
    // ================================================================

    spec init_module(deployer: &signer) {
        let deployer_addr = signer::address_of(deployer);

        requires !exists<NFTRegistry>(@deadmkt);
        requires !exists<NftConfig>(@deadmkt);

        ensures exists<NFTRegistry>(@deadmkt);
        ensures exists<NftConfig>(@deadmkt);

        ensures global<NFTRegistry>(@deadmkt).next_id == 1;
        ensures global<NFTRegistry>(@deadmkt).total_minted == 0;
        ensures global<NFTRegistry>(@deadmkt).cohort_started_at == 0;

        ensures global<NftConfig>(@deadmkt).burn_cooldown_seconds == 3600;
        ensures global<NftConfig>(@deadmkt).admin == deployer_addr;
    }

    // ================================================================
    // mint_trustee_nft
    //
    // Creates TrusteeNFT (soulbound at trustee addr).
    // Stores sponsor immutably in registry.sponsors.
    // Withdraws mint_fee from trustee, forwards to ops_treasury.
    // Sets cohort_started_at if N: 0 -> 1 transition.
    // ================================================================

    spec mint_trustee_nft(
        trustee: &signer,
        ed25519_pubkey: vector<u8>,
        sponsor: address,
    ) {
        let trustee_addr = signer::address_of(trustee);

        aborts_if len(ed25519_pubkey) != 32 with std::error::invalid_argument(E_INVALID_PUBKEY_LENGTH);
        aborts_if exists<TrusteeNFT>(trustee_addr) with std::error::already_exists(E_ALREADY_HAS_NFT);
        aborts_if sponsor == @0x0 with std::error::invalid_argument(E_INVALID_SPONSOR);

        ensures exists<TrusteeNFT>(trustee_addr);
        ensures global<TrusteeNFT>(trustee_addr).ed25519_pubkey == ed25519_pubkey;

        ensures global<NFTRegistry>(@deadmkt).next_id ==
            old(global<NFTRegistry>(@deadmkt).next_id) + 1;
        ensures global<NFTRegistry>(@deadmkt).total_minted ==
            old(global<NFTRegistry>(@deadmkt).total_minted) + 1;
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
        aborts_if exists<PendingNftAdminTransfer>(admin_addr)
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
    // Friend functions -- escrow
    // ================================================================

    spec record_deregistration(nft_id: u64) {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    // ================================================================
    // Friend functions -- exits
    // ================================================================

    // destroy_trustee_nft removes the NFT and marks nft_id as burned.
    spec destroy_trustee_nft(nft_id: u64) {
        aborts_if !exists<NFTRegistry>(@deadmkt);
        aborts_if !table::spec_contains(global<NFTRegistry>(@deadmkt).trustee_nfts, nft_id)
            with std::error::not_found(E_NFT_NOT_FOUND);
        aborts_if table::spec_contains(global<NFTRegistry>(@deadmkt).burned, nft_id)
            with std::error::invalid_state(E_NFT_BURNED);
        ensures table::spec_contains(global<NFTRegistry>(@deadmkt).burned, nft_id);
    }

    // ================================================================
    // View functions
    // ================================================================

    spec is_trustee(addr: address): bool {
        ensures result == exists<TrusteeNFT>(addr);
    }

    spec is_burned(nft_id: u64): bool {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    spec get_total_minted(): u64 {
        aborts_if !exists<NFTRegistry>(@deadmkt);
        ensures result == global<NFTRegistry>(@deadmkt).total_minted;
    }

    spec get_trustee_address(nft_id: u64): address {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    spec get_trustee_pubkey(nft_id: u64): vector<u8> {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    spec get_nft_config(): (u64, address) {
        aborts_if !exists<NftConfig>(@deadmkt);
    }

    spec get_trustee_nft_id(addr: address): (bool, u64) {
        // Never aborts -- returns default tuple if not found
    }

    spec get_sponsor(nft_id: u64): address {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    spec was_deregistered(nft_id: u64): bool {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    spec get_dereg_time(nft_id: u64): u64 {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    spec get_mint_timestamp(nft_id: u64): u64 {
        aborts_if !exists<NFTRegistry>(@deadmkt);
    }

    spec get_cohort_started_at(): u64 {
        aborts_if !exists<NFTRegistry>(@deadmkt);
        ensures result == global<NFTRegistry>(@deadmkt).cohort_started_at;
    }
}
