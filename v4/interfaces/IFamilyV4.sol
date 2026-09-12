// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @notice Launch mode for a family token pool.
interface ILaunchMode {
    enum LaunchMode {
        NewLaunch,
        Relaunch
    }
}

struct FeeSplit {
    uint16 creatorBps;
    uint16 familyBps;
    uint16 protocolBps;
}

/// @notice Hook surface used by the factory and periphery.
interface ILaunchHook is ILaunchMode {
    struct LaunchInfo {
        address token;
        LaunchMode mode;
        address creator;
        address familyVault;
        bool launched;
        uint16 swapFeeBps;
        FeeSplit split;
        uint16 antiSnipeBps;
        uint16 buyTaxBps;
        uint16 sellTaxBps;
        address protocolTreasury;
        bool earlyTaxActive;
        uint256 earlyTaxEnd;
        uint256 virtualTokenReserve;
        uint256 virtualQuoteReserve;
        uint256 seedTokenAmount;
        uint256 seedQuoteAmount;
        uint128 liquidityDelta;
    }

    /// @notice View the stored launch data for a pool.
    function launchInfo(PoolKey calldata key) external view returns (LaunchInfo memory);

    /// @notice Default duration of the anti-snipe tax window, in seconds.
    function defaultAntiSnipeDuration() external view returns (uint256);

    /// @notice Compute the pool id for a pool key.
    function getPoolId(PoolKey calldata key) external pure returns (bytes32);

    /// @notice Register a launch with the hook. Only callable by the factory.
    function registerLaunch(
        address token,
        PoolKey calldata key,
        LaunchMode mode,
        address creator,
        address familyVault,
        uint16 swapFeeBps,
        FeeSplit calldata split,
        uint16 antiSnipeBps,
        uint16 buyTaxBps,
        uint16 sellTaxBps,
        address protocolTreasury,
        uint256 virtualTokenReserve,
        uint256 virtualQuoteReserve,
        uint256 seedTokenAmount,
        uint256 seedQuoteAmount,
        uint128 liquidityDelta
    ) external;

    /// @notice Update the fee split for a pool.
    function setFeeSplits(PoolKey calldata key, FeeSplit calldata split) external;

    /// @notice Update the protocol treasury recipient for a pool.
    function setProtocolTreasury(PoolKey calldata key, address treasury) external;

    /// @notice Update the default anti-snipe tax duration.
    function setDefaultAntiSnipeDuration(uint256 duration) external;

    /// @notice Activate the anti-snipe tax window for a pool.
    function activateTaxPeriod(PoolKey calldata key, uint256 duration) external;

    /// @notice Deactivate the anti-snipe tax window for a pool.
    function deactivateTaxPeriod(PoolKey calldata key) external;

    /// @notice Reduce the buy/sell tax for a pool. Only callable by the launch
    ///         creator and only to a value equal to or below the current one.
    function setTaxBps(PoolKey calldata key, uint16 newBuyTaxBps, uint16 newSellTaxBps) external;

    /// @notice Replace the head for a pool. Only its original registrar or the hook owner.
    function setCreator(PoolKey calldata key, address newCreator) external;

    /// @notice View the current launch creator (head) for a pool.
    function creatorOf(PoolKey calldata key) external view returns (address);

}

/// @notice Family token V4 surface.
interface IFamilyTokenV4 is ILaunchMode {
    struct LaunchParams {
        string name;
        string symbol;
        uint8 decimals;
        uint256 totalSupply;
        uint16 treasuryBps;
        address familyVault;
        address quoteToken;
        address launchHook;
    }

    function launchParams() external view returns (LaunchParams memory);
    function launchMode() external view returns (LaunchMode);
    function launched() external view returns (bool);
    function taxPeriodActive() external view returns (bool);

    /// @notice Mark the token as launched. Only callable by the launch hook.
    function markLaunched() external;

    /// @notice Toggle the anti-snipe tax period. Only callable by the launch hook.
    function setTaxPeriod(bool active) external;

    /// @notice Update the family vault address after vault creation. Only callable by the factory.
    function setFamilyVault(address familyVault) external;
}

/// @notice Factory surface for creating family tokens and their V4 pools.
interface IFamilyV4Factory is ILaunchMode {
    /// @notice Compute a pool key with currencies sorted for V4.
    function computePoolKey(address token, address quoteToken, uint24 fee, int24 tickSpacing)
        external
        view
        returns (PoolKey memory key);

    /// @notice Current succession module authorized to apply new heads.
    function succession() external view returns (address);

    /// @notice Update the succession module. Only callable by the owner.
    function setSuccession(address _succession) external;

    /// @notice Current launch creator (head) for a token, as recorded by the hook.
    function headOf(address token) external view returns (address);

    /// @notice Replace the launch creator (head) for a token. Only callable by
    ///         the succession module.
    function applySuccessionHead(address token, address newHead) external;
}

/// @notice Simple router surface for V4 swaps.
interface IFamilyV4Router {
    /// @notice Execute either swap mode with an explicit maximum input.
    function swapWithLimit(
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData,
        uint256 minAmountOut,
        uint256 maxAmountIn,
        uint256 deadline
    ) external payable returns (BalanceDelta delta);

    /// @notice Execute an exact-input swap; use swapWithLimit for exact output.
    function swap(
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData,
        uint256 minAmountOut,
        uint256 deadline
    ) external payable returns (BalanceDelta delta);
}

/// @notice Minimal family vault factory surface required by the launch system.
interface IFamilyVaultFactory {
    function createVault(address familyToken, address founder, address quoteToken) external returns (address vault);
}

/// @notice Minimal family vault surface required by the launch system.
interface IFamilyVault {
    function receiveEndowment(uint256 amount) external;
    function setHead(address newHead) external;
}

/// @notice Minimal succession surface required by the launch system.
interface IFamilySuccession {
    function onTokenLaunched(address token, address head) external;
    function feesFrozen(address token) external view returns (bool);
}
