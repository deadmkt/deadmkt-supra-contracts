# deadmkt-supra-contracts

Move smart contracts for the deadmkt protocol on Supra.

## Build & Test

```bash
supra move tool compile --package-dir deadmkt
supra move tool test --package-dir deadmkt
```

## Rules

- NEVER add non-ASCII characters to .move files (no unicode, no smart quotes, no em dashes)
- Single package deploy (all modules in `deadmkt/`)
- All error constants use E_ prefix and sequential u64 values
- All entry functions that modify state require signer as first arg
- View functions use #[view] attribute

## Structure

- `deadmkt/` -- all contract modules
  - `nft.move` -- trustee NFT minting, bonding, pubkey registration
  - `escrow.move` -- token escrow, deposits, withdrawals, heartbeat
  - `settlement.move` -- settle_match entry function, market pairs
  - `pool_config.move` -- batch params, epoch, pool management
  - `tokens.move` -- Trippples token mint/burn/lock, VRF integration
  - `exits.move` -- burn-exit orchestrator (single-call `burn_trustee_nft`, `resolve_inactive`, `keyburn_status`)
  - `ops_treasury.move` -- self-funding SUPRA treasury (mint fees, burn refunds, dVRF top-ups)
  - `exit_math.move` -- table-free refund arithmetic (H7: mechanically PROVED; prove via `--filter exit_math`, toolchain recipe in planning DRIFT_NOTES 2026-07-06)

Each module has a matching `.spec.move` (formal specs) and `_tests.move` file.

## Contract

**DMKT14 PUBLISHED 2026-07-06**: `0x79b2ad6fea72a9aed2ea4bb7ded31c2741d52d7777b92fbc83dd80a7862094a9` (CLI profile `dmkt14`; tx `0xd03fe255...7dd308`, gas 45178, is_upgrade=false, 8 modules)
Still serving node+indexer: DMKT12 `0x9b8fd778b08131297d22b577c1f4e2f6ed85d04479cd73e0eb14bbf41fc6731c` (until post-deploy config + coordinated cutover — `planning/current/DMKT14_POST_DEPLOY.md`)
Chain: Supra Testnet (chain_id: 6)
VRF: `0x186ba2ba88f4a14ca51f6ce42702c7ebdf6bfcf738d897cc98b986ded6f1219e`

> DMKT14 removes the beneficiary NFT (single trustee NFT; trustee signs all exits; payout is off-chain). It is a **fresh first-publish** at the address above -- NOT an upgrade of the abandoned DMKT13 package at `0x7bbf47b7...a55f` (which was published but never cut over). Deploy checklist: `planning/current/DMKT14_POST_DEPLOY.md`.

## Token Decimals

| Token | Decimals | 1.0 = raw |
|-------|----------|-----------|
| EMM   | 5        | 100,000   |
| KAY   | 5        | 100,000   |
| TEE   | 5        | 100,000   |
| SUPRA | 8        | 100,000,000 |

SUPRA_PER_TOKEN_UNIT = 100

## Reference Docs

### Supra Move development
- Supra docs home: https://docs.supra.com/
- Move on Supra overview: https://docs.supra.com/network/move
- Move Book (Supra edition): https://docs.supra.com/network/move/move-book
- Create a Move package: https://docs.supra.com/network/move/getting-started/create-a-move-package
- Ethereum to Supra Move cheatsheet: https://docs.supra.com/network/move/ethereum-to-supra-move-cheatsheet
- Fungible Asset (FA) module: https://docs.supra.com/network/move/supra-fungible-asset-fa-module
- Supra framework source: https://github.com/Entropy-Foundation/aptos-core/tree/dev/aptos-move/framework/supra-framework
- Supra standard library: https://docs.supra.com/network/move/move-book/reference/standard-library

### Supra RPC + deployment
- REST API -- testnet view functions: https://docs.supra.com/network/move/rest-api/testnet/view
- REST API -- testnet transactions: https://docs.supra.com/network/move/rest-api/testnet/transactions
- REST API -- testnet accounts: https://docs.supra.com/network/move/rest-api/testnet/accounts
- Network info (RPC URLs, chain IDs): https://docs.supra.com/network-information
- Testnet faucet: https://docs.supra.com/network/move/getting-started/testnet-faucet

### VRF (used by tokens.move)
- dVRF overview: https://docs.supra.com/network/oracle/dvrf
- VRF developer guide: https://docs.supra.com/network/oracle/dvrf/vrf-developer-guide

### Project
- Documentation: https://deadmkt.com/docs/
- Protocol overview: https://deadmkt.com/docs/protocol/overview
