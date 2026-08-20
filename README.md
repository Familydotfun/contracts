# Family Smart Contracts

This repository contains the Solidity smart contracts powering the Family ecosystem.

## Core Contracts

| Contract | Purpose |
|----------|---------|
| `FamilyLauncher.sol` | Token launch engine: bonding-curve sale, Uniswap V3 pool creation, LP locking, fee collection, and vault endowment. |
| `FamilyToken.sol` | ERC-20 family token with anti-snipe trading rules. |
| `FamilyVault.sol` | Family treasury and asset container; controlled only by its governance contract. |
| `FamilyVaultFactory.sol` | Factory for deploying `FamilyVault` instances and authorizing launchers. |
| `FamilyGovernance.sol` | Multisig council for a family vault with optional off-chain vote-signature enforcement. |
| `FamilySuccession.sol` | Handles head inactivity succession and fee-freezing during succession. |
| `FamilyLaunchPolicy.sol` | Protocol-level launch fees, treasury bounds, and allowed quote tokens. |
| `FamilyLpLocker.sol` | **Permanent** Uniswap V3 LP NFT locker with 40/30/30 on-chain fee split. |
| `FamilyPlotNFT.sol` | Land plot ERC-721 NFTs for Family Land. |
| `FamilyPlotBinder.sol` | Binds plots to families and tracks total bound land capacity. |
| `FamilyPlotMerge.sol` | Merges plots into larger territories (Estate → Great House → …) and splits them back. |
| `FamilyPlotRewards.sol` | Distributes protocol fee share to families based on bound land capacity. |
| `FamilyPlotTBA.sol` | ERC-6551 token-bound account implementation used by plots. |

## Supporting Files

- `interfaces/` — external interfaces used by the core contracts.
- `erc6551/` — ERC-6551 reference implementation adapted for Family Land.
- `mocks/` — mock contracts for unit tests.
- `test/` — additional test helpers and mock contracts.

## Build & Test

These contracts are developed with [Hardhat](https://hardhat.org/). From the `launch/` directory:

```bash
npm install
npx hardhat compile
npx hardhat test
```

## License

MIT
