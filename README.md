# Family Contracts

Smart contracts powering Family — the socio-economic layer for token markets.

## Layout

- Root — core family contracts: `FamilyVault`, `FamilyVaultFactory`, `FamilyGovernance`, `FamilySuccession`, `FamilyLpLocker`, `FamilyLauncher`, `FamilySwapRouter`, `FamilyLaunchPolicy`, and external-market infrastructure (`ExternalTokenSwapRouter`, `ExternalTokenFeeSplitter`, `MigrationToken`).
- `v4/` — Uniswap v4 launch stack (live on Robinhood Chain mainnet, chainId 4663):
  - `FamilyLaunchHook.sol` — v4 hook: launch fees, anti-snipe, creator-configurable tax, LP fee split (family / creator / platform).
  - `FamilyTokenV4.sol`, `FamilyV4Factory.sol`, `FamilyV4Router.sol` — token, factory, swap router.
  - `FamilyAirdrop.sol`, `FamilyTokenVesting.sol`, `FamilyTokenMigrator.sol`, `FamilyRelaunch.sol`, `MigrationDepositBucket.sol` — airdrop, team vesting, migration.
  - `SuccessionLaunchRegistrar.sol` — succession-gated launches.
- `deployments/v4-full-stack-mainnet.json` — mainnet deployment addresses.

## Deployed (Robinhood Chain mainnet, 4663)

- FAM token: `0xc1bda0d34cd63e99be2b7a754efb268d530c45ba`
- FamilyLaunchHook: `0xd450F631EfA0596c67e3eb1e2B38513B203E30C8`

Contracts are source-verified on the Robinhood Chain Blockscout explorer.

## Build

Hardhat (Solidity 0.8.28, viaIR):

```bash
npm install
npx hardhat compile
npx hardhat test
```
