# deadmkt-supra-contracts

Move smart contracts for the deadmkt protocol on Supra.

## Build & Test

```bash
supra move tool compile --package-dir deadmkt-settlement-layer
supra move tool compile --package-dir deadmkt
supra move tool test --package-dir deadmkt-settlement-layer
supra move tool test --package-dir deadmkt
```

## Rules

- NEVER add non-ASCII characters to .move files (no unicode, no smart quotes, no em dashes)
- Local git only (no push to remotes)
- Settlement layer must be deployed before tokens package (dependency order)
- All error constants use E_ prefix and sequential u64 values
- All entry functions that modify state require signer as first arg
- View functions use #[view] attribute

## Structure

- `deadmkt-settlement-layer/` -- core protocol (deployed first)
  - `nft.move` -- trustee NFT minting, bonding, pubkey registration
  - `escrow.move` -- token escrow, deposits, withdrawals, heartbeat
  - `settlement.move` -- settle_match entry function, market pairs
  - `pool_config.move` -- batch params, epoch, pool management
- `deadmkt/` -- token system (depends on settlement layer)
  - `tokens.move` -- Trippples token mint/burn/lock, VRF integration

Each module has a matching `.spec.move` (formal specs) and `_tests.move` file.

## Contract

DMKT11 (latest): `0xbe4d78eccce81356eea0aae067ba75d38fd8749225dd0c4837f11c349fedf009`
DMKT10 (live on nodes): `0xc4b49db5a93d5cc419b2a2af168b553016e8d509b6aff74d2d5e29f8e7c74e64`
DMKT8 (original): `0x4a239389433f51450765244d9891c6628b619e41a8aac82cdda4653353fb4a36`
Chain: Supra Testnet (chain_id: 6)
VRF: `0x186ba2ba88f4a14ca51f6ce42702c7ebdf6bfcf738d897cc98b986ded6f1219e`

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

### Project planning
- Contract API reference: ~/Projects/planning/reference/CONTRACT_API_REFERENCE.md
- Post-deploy commands: ~/Projects/planning/archive/dmkt8-planning/DMKT8_POST_DEPLOY.md
