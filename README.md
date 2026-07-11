# deadmkt-supra-contracts

Move smart contracts for the DeadMKT decentralized batch-auction protocol on Supra.

## Modules

| Module | Description |
|--------|-------------|
| `nft.move` | Trustee NFT minting, bonding, pubkey registration |
| `escrow.move` | Token escrow, deposits, withdrawals, heartbeat |
| `settlement.move` | Batch trade settlement, market pair management |
| `pool_config.move` | Batch params, epoch, pool sizing |
| `tokens.move` | Trippples token mint/burn/lock, VRF integration |

Each module has a matching `.spec.move` (formal specs) and `_tests.move` file.

## Build & Test

Requires the [Supra CLI via Docker](https://docs.supra.com/network/move/getting-started/supra-cli-with-docker).

```bash
supra move tool compile --package-dir deadmkt
supra move tool test --package-dir deadmkt
```

## Contract

Deployed on Supra Testnet (chain_id: 6):

```
0xbe4d78eccce81356eea0aae067ba75d38fd8749225dd0c4837f11c349fedf009
```

## Documentation

- [Protocol Overview](https://deadmkt.com/docs/protocol/overview)
- [How Trading Works](https://deadmkt.com/docs/protocol/how-trading-works)
- [Token Actions](https://deadmkt.com/docs/guides/token-actions)

## License

[AGPL-3.0](LICENSE)
