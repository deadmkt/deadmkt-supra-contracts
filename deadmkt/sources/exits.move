/// exits -- Burn-exit orchestrator (AOE4 + AOE10)
///
/// Hosts request_burn_pair + execute_burn_pair. Lives separately from nft.move
/// to avoid module dependency cycles: nft<->tokens and nft<->escrow would
/// not compile if execute_burn_pair were placed in nft.move (Move rejects
/// cyclic module deps).
///
/// Dep direction: exits -> nft, escrow, tokens, pool_config, ops_treasury.
/// Nothing imports exits (it is the protocol's top-level orchestrator).
///
/// This is a placeholder; full implementation follows in a subsequent commit.
module deadmkt::exits {
    // Placeholder. Implementation comes after the friend declarations are
    // wired up across nft, escrow, tokens, pool_config, and ops_treasury.
}
