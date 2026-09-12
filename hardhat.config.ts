import { HardhatUserConfig } from "hardhat/config";
import "@nomicfoundation/hardhat-toolbox";
import "@openzeppelin/hardhat-upgrades";
import "dotenv/config";

const PRIVATE_KEY = (process.env.PRIVATE_KEY ?? "") as string;

/**
 * Multichain deploy targets:
 * - Arc Testnet — Circle L1, USDC-native (LauncherArcFactory)
 */
const config: HardhatUserConfig = {
  defaultNetwork: "hardhat",
  networks: {
    hardhat: {
      // Large merges (Province/Domain/Realm) need more than the default 30M block
      // gas limit in tests. Production chains may vary; hierarchical merging is
      // recommended for the largest tiers to stay within a 30M block.
      blockGasLimit: 100_000_000,
    },
    arcTestnet: {
      url: process.env.ARC_TESTNET_RPC ?? "https://rpc.testnet.arc.network",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 5042002,
    },
    robinhoodTestnet: {
      url:
        process.env.ROBINHOOD_TESTNET_RPC ??
        "https://rpc.testnet.chain.robinhood.com",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 46630,
    },
    robinhood: {
      url:
        process.env.ROBINHOOD_RPC ?? "https://rpc.mainnet.chain.robinhood.com",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 4663,
    },
    ethereum: {
      url: process.env.ETHEREUM_RPC ?? "https://ethereum.publicnode.com",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 1,
    },
    base: {
      url: process.env.BASE_RPC ?? "https://mainnet.base.org",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 8453,
    },
    bsc: {
      url: process.env.BSC_RPC ?? "https://bsc-dataseed.binance.org",
      accounts: PRIVATE_KEY ? [PRIVATE_KEY] : [],
      chainId: 56,
    },
  },
  etherscan: {
    enabled: true,
    apiKey: {
      // Blockscout is open; any non-empty string satisfies hardhat-verify.
      robinhood: "empty",
      robinhoodTestnet: "empty",
    },
    customChains: [
      {
        network: "robinhood",
        chainId: 4663,
        urls: {
          apiURL: "https://robinhoodchain.blockscout.com/api",
          browserURL: "https://robinhoodchain.blockscout.com",
        },
      },
      {
        network: "robinhoodTestnet",
        chainId: 46630,
        urls: {
          apiURL: "https://explorer.testnet.chain.robinhood.com/api",
          browserURL: "https://explorer.testnet.chain.robinhood.com",
        },
      },
    ],
  },
  sourcify: {
    enabled: false,
  },
  solidity: {
    compilers: [
      {
        version: "0.8.28",
        settings: {
          viaIR: true,
          optimizer: { enabled: true, runs: 1 },
          evmVersion: "cancun",
          metadata: {
            bytecodeHash: "none",
            useLiteralContent: true,
          },
        },
      },
      // Uniswap v4-core requires 0.8.26 exactly and Cancun EVM (tstore/tload).
      {
        version: "0.8.26",
        settings: {
          viaIR: true,
          optimizer: { enabled: true, runs: 1 },
          evmVersion: "cancun",
          metadata: {
            bytecodeHash: "none",
            useLiteralContent: true,
          },
        },
      },
      // Uniswap v3-core / v3-periphery sources require 0.7.6 (viaIR unsupported).
      {
        version: "0.7.6",
      },
    ],
  },
};
export default config;
