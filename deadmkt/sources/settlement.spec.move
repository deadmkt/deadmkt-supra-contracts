/// settlement.move -- Formal Specification
///
/// Invariants, pre/post conditions, and abort conditions for the
/// 9-step verification chain and atomic swap execution.
spec deadmkt::settlement {

    // ================================================================
    // Module-level invariants
    // ================================================================

    spec module {
        // H1 (2026-07-06): the old "admin != @0x0" invariant is GONE BY
        // DESIGN -- @0x0 is the keyburn sentinel; admin == @0x0 IS the
        // burned state. This module has no transfer machinery, so only
        // burn_admin ever changes the field.

        invariant [global] exists<SettlementRegistry>(@deadmkt) ==>
            exists<MarketStore>(@deadmkt);
        invariant [global] exists<SettlementRegistry>(@deadmkt) ==>
            exists<SettledMatches>(@deadmkt);
        invariant [global] exists<SettlementRegistry>(@deadmkt) ==>
            exists<OrderFills>(@deadmkt);
        invariant [global] exists<SettlementRegistry>(@deadmkt) ==>
            exists<TradeStore>(@deadmkt);
    }

    // ================================================================
    // init_module
    // ================================================================

    spec init_module(deployer: &signer) {
        let deployer_addr = signer::address_of(deployer);

        requires !exists<SettlementRegistry>(@deadmkt);
        requires !exists<MarketStore>(@deadmkt);
        requires !exists<SettledMatches>(@deadmkt);
        requires !exists<OrderFills>(@deadmkt);
        requires !exists<TradeStore>(@deadmkt);

        ensures exists<SettlementRegistry>(@deadmkt);
        ensures exists<MarketStore>(@deadmkt);
        ensures exists<SettledMatches>(@deadmkt);
        ensures exists<OrderFills>(@deadmkt);
        ensures exists<TradeStore>(@deadmkt);

        ensures global<SettlementRegistry>(@deadmkt).admin == deployer_addr;
        ensures global<SettlementRegistry>(@deadmkt).trade_count == 0;
        ensures global<SettlementRegistry>(@deadmkt).is_paused == false;
    }

    // ================================================================
    // settle_match -- 9-step verification chain
    //
    // 1. Basic validation (sides, quantity, batch match, self-trade)
    // 2. Price crossing (buyer_price >= seller_price)
    // 3. Market pair active
    // 4. Batch staleness (current_batch <= batch_id + max_age)
    // 5. NFT liveness (escrow::is_active -- both NFTs active/not burned; a
    //    blocked NFT is allowed only within the enforcement grace window).
    //    NOTE: pool_id is informational only -- recorded on the trade, NOT
    //    verified against either NFT's hash-assigned pool.
    // 6. Duplicate match check (match_hash not already settled)
    // 7. Ed25519 signature verification (buyer)
    // 8. Ed25519 signature verification (seller)
    // 9. Fill quantity within remaining order capacity
    //
    // On success: atomic ledger swap via escrow::transfer_between,
    // trade recorded, match_hash marked settled, fills updated.
    // Implicit heartbeat: refreshes heartbeat for both buyer and seller
    // NFTs via pool_config::record_heartbeat. Settlement proves liveness.
    // ================================================================

    spec settle_match(
        submitter: &signer,
        batch_id: u64,
        pool_id: u64,
        buyer_nft_id: u64,
        buyer_side: u8,
        buyer_price: u64,
        buyer_quantity: u64,
        buyer_batch_id: u64,
        buyer_nonce: vector<u8>,
        buyer_signature: vector<u8>,
        seller_nft_id: u64,
        seller_side: u8,
        seller_price: u64,
        seller_quantity: u64,
        seller_batch_id: u64,
        seller_nonce: vector<u8>,
        seller_signature: vector<u8>,
        symbol: vector<u8>,
        fill_quantity: u64,
    ) {
        // Step 1: basic validation
        aborts_if buyer_side != 1 with std::error::invalid_argument(E_INVALID_SIDE);
        aborts_if seller_side != 0 with std::error::invalid_argument(E_INVALID_SIDE);
        aborts_if fill_quantity == 0 with std::error::invalid_argument(E_INVALID_QUANTITY);
        aborts_if buyer_batch_id != batch_id with std::error::invalid_argument(E_BATCH_MISMATCH);
        aborts_if seller_batch_id != batch_id with std::error::invalid_argument(E_BATCH_MISMATCH);
        aborts_if buyer_nft_id == seller_nft_id with std::error::invalid_argument(E_SELF_TRADE);

        // Step 2: price crossing
        aborts_if buyer_price == 0 with std::error::invalid_argument(E_INVALID_PRICE);
        aborts_if seller_price == 0 with std::error::invalid_argument(E_INVALID_PRICE);
        aborts_if buyer_price < seller_price with std::error::invalid_argument(E_BUYER_PRICE_TOO_LOW);

        // trade_count incremented on success
        ensures global<SettlementRegistry>(@deadmkt).trade_count ==
            old(global<SettlementRegistry>(@deadmkt).trade_count) + 1;
    }

    // ================================================================
    // add_market_pair
    // ================================================================

    spec add_market_pair(
        admin: &signer,
        symbol: vector<u8>,
        base_metadata: address,
        quote_metadata: address,
        min_quantity: u64,
    ) {
        let admin_addr = signer::address_of(admin);
        let registry = global<SettlementRegistry>(@deadmkt);

        aborts_if admin_addr != registry.admin with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if min_quantity < 1 with std::error::invalid_argument(E_INVALID_MIN_QUANTITY);
    }

    // ================================================================
    // deactivate_market / reactivate_market
    // ================================================================

    spec deactivate_market(admin: &signer, symbol: vector<u8>) {
        let admin_addr = signer::address_of(admin);
        let registry = global<SettlementRegistry>(@deadmkt);

        aborts_if admin_addr != registry.admin with std::error::permission_denied(E_NOT_ADMIN);
    }

    spec reactivate_market(admin: &signer, symbol: vector<u8>) {
        let admin_addr = signer::address_of(admin);
        let registry = global<SettlementRegistry>(@deadmkt);

        aborts_if admin_addr != registry.admin with std::error::permission_denied(E_NOT_ADMIN);
    }

    // ================================================================
    // pause / unpause
    // ================================================================

    spec pause(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let registry = global<SettlementRegistry>(@deadmkt);

        aborts_if admin_addr != registry.admin with std::error::permission_denied(E_NOT_ADMIN);

        ensures global<SettlementRegistry>(@deadmkt).is_paused == true;
        // Emits PauseQueued { effective_after_batch, paused_by, timestamp }
    }

    spec unpause(admin: &signer) {
        let admin_addr = signer::address_of(admin);
        let registry = global<SettlementRegistry>(@deadmkt);

        aborts_if admin_addr != registry.admin with std::error::permission_denied(E_NOT_ADMIN);

        ensures global<SettlementRegistry>(@deadmkt).is_paused == false;
        // Emits Unpaused { resumed_by, timestamp }
    }

    // ================================================================
    // View functions
    // ================================================================

    spec get_total_trade_count(): u64 {
        aborts_if !exists<SettlementRegistry>(@deadmkt);
        ensures result == global<SettlementRegistry>(@deadmkt).trade_count;
    }

    spec is_paused(): bool {
        aborts_if !exists<SettlementRegistry>(@deadmkt);
        ensures result == global<SettlementRegistry>(@deadmkt).is_paused;
    }

    spec is_match_settled(match_hash: vector<u8>): bool {
        aborts_if !exists<SettledMatches>(@deadmkt);
    }

    spec get_trade(trade_id: vector<u8>): TradeRecord {
        aborts_if !exists<TradeStore>(@deadmkt);
    }

    spec get_market_pair(symbol: vector<u8>): MarketPair {
        aborts_if !exists<MarketStore>(@deadmkt);
    }

    spec get_all_market_symbols(): vector<vector<u8>> {
        aborts_if !exists<MarketStore>(@deadmkt);
    }

    spec get_order_fills(order_hash: vector<u8>): (u64, u64) {
        aborts_if !exists<OrderFills>(@deadmkt);
    }

    // ================================================================
    // R50: Commit violation enforcement
    // ================================================================

    // report_commit_violation: Reporter submits signed commit hashes
    // proving accused NFT committed to trades without revealing.
    // Adds accused_nft_id to BlockedRegistry via pool_config::add_block_record.
    spec report_commit_violation(
        reporter: &signer,
        accused_nft_id: u64,
        batch_id: u64,
        pool_id: u64,
        commit_hashes: vector<vector<u8>>,
        commit_signatures: vector<vector<u8>>,
    ) {
        aborts_if !exists<SettlementRegistry>(@deadmkt);
        // R54: staleness check -- batch_id must be within settlement_max_age
        // R52: format validation -- each hash 32 bytes, signature 64 bytes
        // Already blocked NFTs rejected with E_ALREADY_BLOCKED
    }

    // unblock_nft: Admin removes accused_nft_id from BlockedRegistry.
    // NFT must already be blocked.
    spec unblock_nft(admin: &signer, nft_id: u64) {
        let admin_addr = signer::address_of(admin);
        let registry = global<SettlementRegistry>(@deadmkt);

        aborts_if admin_addr != registry.admin with std::error::permission_denied(E_NOT_ADMIN);
        aborts_if !exists<SettlementRegistry>(@deadmkt);
    }
}
