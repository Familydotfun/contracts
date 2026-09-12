// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IWETH {
    function deposit() external payable;
}

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {
    ILaunchHook, IFamilyTokenV4, IFamilyVaultFactory, IFamilyVault, IFamilySuccession, ILaunchMode, IFamilyV4Router, FeeSplit
} from "./interfaces/IFamilyV4.sol";
import {FamilyTokenV4} from "./FamilyTokenV4.sol";
import {FamilyTokenMigrator} from "./FamilyTokenMigrator.sol";

/// @title FamilyRelaunch
/// @notice Standalone launcher for migrating an existing family onto V4:
///         new token, merkle airdrop, and a single-sided virtual pool. The
///         creator buy executes as the first swap on the pool.
contract FamilyRelaunch is Ownable {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint16 public constant MIN_TREASURY_BPS = 500;
    uint16 public constant MAX_TREASURY_BPS = 1000;

    address public launchHook;
    address public immutable poolManager;
    address public immutable weth;
    address public vaultFactory;
    address public immutable succession;
    address public immutable protocolTreasury;
    uint256 public immutable launchFee;
    /// @notice Router used for the same-tx creator buy on a new pool.
    address public router;

    FeeSplit public defaultFeeSplit;

    /// @notice Migrator contract deployed for each relaunch that reserves an airdrop.
    mapping(address token => address migrator) public launchMigrator;
    mapping(address => PoolKey) public tokenPoolKeys;

    error ZeroAddress();
    error InvalidBps();
    error InvalidTreasuryBps();
    error InvalidFeeSplit();
    error FeeMismatch();
    error LaunchFailed();
    error SeedTransferFailed();
    error ZeroVirtualReserves();
    error InvalidVirtualReserves();
    error InvalidSqrtPrice();
    error MissingMerkleRoot();
    error MissingVault();
    error InvalidAirdropExpiry();
    error OnlySuccession();

    event Launched(
        address indexed token,
        PoolId indexed poolId,
        ILaunchMode.LaunchMode mode,
        address indexed creator,
        address familyVault,
        address quoteToken,
        address migrator
    );
    event LaunchHookUpdated(address indexed launchHook);
    event VaultFactoryUpdated(address indexed vaultFactory);
    event RouterUpdated(address indexed router);

    constructor(
        address _launchHook,
        address _poolManager,
        address _weth,
        address _vaultFactory,
        address _succession,
        address _protocolTreasury,
        uint256 _launchFee,
        FeeSplit memory _defaultFeeSplit
    ) Ownable(msg.sender) {
        if (_launchHook == address(0)) revert ZeroAddress();
        if (_poolManager == address(0)) revert ZeroAddress();
        if (_weth == address(0)) revert ZeroAddress();
        if (_protocolTreasury == address(0)) revert ZeroAddress();
        if (
            uint256(_defaultFeeSplit.creatorBps) + uint256(_defaultFeeSplit.familyBps)
                + uint256(_defaultFeeSplit.protocolBps) != BPS_DENOMINATOR
        ) revert InvalidFeeSplit();

        launchHook = _launchHook;
        poolManager = _poolManager;
        weth = _weth;
        vaultFactory = _vaultFactory;
        succession = _succession;
        protocolTreasury = _protocolTreasury;
        launchFee = _launchFee;
        defaultFeeSplit = _defaultFeeSplit;
    }

    /// @notice Relaunch an existing family as a new V4 token with merkle airdrop
    ///         and a single-sided virtual pool. `seedAmount` is an optional
    ///         creator buy executed as the first swap on the pool; hook fees
    ///         apply like on any other swap.
    function relaunch(
        string calldata name,
        string calldata symbol,
        uint8 decimals,
        uint256 totalSupply,
        uint16 treasuryBps,
        uint16 airdropBps,
        address oldToken,
        address quoteToken,
        uint256 seedAmount,
        uint24 poolFee,
        int24 tickSpacing,
        uint160 sqrtPriceX96,
        uint16 swapFeeBps,
        uint16 antiSnipeBps,
        bytes32 merkleRoot,
        uint256 airdropExpiry,
        FeeSplit calldata feeSplit,
        uint256 virtualTokenReserve,
        uint256 virtualQuoteReserve
    ) external payable returns (address token, PoolKey memory key) {
        if (treasuryBps < MIN_TREASURY_BPS || treasuryBps > MAX_TREASURY_BPS) revert InvalidTreasuryBps();
        if (uint256(treasuryBps) + uint256(airdropBps) > BPS_DENOMINATOR) revert InvalidBps();
        if (virtualTokenReserve == 0 || virtualQuoteReserve == 0) revert ZeroVirtualReserves();
        if (airdropBps > 0 && merkleRoot == bytes32(0)) revert MissingMerkleRoot();
        if (airdropBps > 0 && airdropExpiry <= block.timestamp) revert InvalidAirdropExpiry();

        if (quoteToken == address(0)) quoteToken = weth;
        uint256 expectedValue = launchFee + (quoteToken == weth ? seedAmount : 0);
        if (msg.value != expectedValue) revert FeeMismatch();

        address creator = msg.sender;

        token = _deployToken(name, symbol, decimals, totalSupply, treasuryBps, quoteToken);

        address familyVault = _createVault(token, creator, quoteToken);
        if (familyVault == address(0)) revert MissingVault();
        IFamilyTokenV4(token).setFamilyVault(familyVault);

        uint256 treasuryTokens = (totalSupply * uint256(treasuryBps)) / BPS_DENOMINATOR;
        uint256 airdropTokens = (totalSupply * uint256(airdropBps)) / BPS_DENOMINATOR;
        uint256 lpTokens = totalSupply - treasuryTokens - airdropTokens;

        _transferTreasury(token, familyVault, treasuryTokens);
        if (treasuryTokens > 0) IFamilyVault(familyVault).receiveEndowment(treasuryTokens);

        address migrator = address(0);
        if (airdropTokens > 0) {
            migrator = address(new FamilyTokenMigrator(token, oldToken, familyVault, airdropExpiry, address(this)));
            launchMigrator[token] = migrator;
            IERC20(token).transfer(migrator, airdropTokens);
            FamilyTokenMigrator(migrator).setMerkleRoot(merkleRoot);
            FamilyTokenMigrator(migrator).transferOwnership(creator);
        }

        // The creator buy executes as the first swap on the pool after initialize.
        uint256 minBuyTokens = 0;
        bool tokenIsCurrency0 = token < quoteToken;
        if (seedAmount > 0) {
            if (virtualTokenReserve != lpTokens) revert InvalidVirtualReserves();
            uint256 impliedX192 = tokenIsCurrency0
                ? FullMath.mulDiv(virtualQuoteReserve, uint256(1) << 192, virtualTokenReserve)
                : FullMath.mulDiv(virtualTokenReserve, uint256(1) << 192, virtualQuoteReserve);
            uint256 priceRatio = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96) * 1e6, impliedX192);
            if (priceRatio < 995_000 || priceRatio > 1_005_000) revert InvalidSqrtPrice();
            uint256 expectedBuyTokens = (virtualTokenReserve * seedAmount) / (virtualQuoteReserve + seedAmount);
            uint256 feeBps = uint256(swapFeeBps) + uint256(antiSnipeBps);
            if (feeBps < BPS_DENOMINATOR) {
                minBuyTokens = (expectedBuyTokens * (BPS_DENOMINATOR - feeBps)) / BPS_DENOMINATOR;
            }
        }

        _prepareSeed(quoteToken, seedAmount);
        _fundHook(token, quoteToken, lpTokens, 0);

        key = _buildPoolKey(token, quoteToken, poolFee, tickSpacing);
        tokenPoolKeys[token] = key;

        _registerLaunch(
            key,
            token,
            creator,
            familyVault,
            feeSplit,
            swapFeeBps,
            antiSnipeBps,
            virtualTokenReserve,
            virtualQuoteReserve,
            lpTokens,
            0
        );

        IPoolManager(poolManager).initialize(key, sqrtPriceX96);
        if (seedAmount > 0) {
            _executeCreatorBuy(key, token, quoteToken, creator, seedAmount, tokenIsCurrency0, minBuyTokens);
        }

        // Register with succession AFTER the creator buy (head balance snapshot).
        if (succession != address(0)) {
            IFamilySuccession(succession).onTokenLaunched(token, creator);
        }

        if (launchFee > 0) {
            (bool ok,) = protocolTreasury.call{value: launchFee}("");
            if (!ok) revert LaunchFailed();
        }

        emit Launched(
            token, key.toId(), ILaunchMode.LaunchMode.Relaunch, creator, familyVault, quoteToken, migrator
        );
    }

    function headOf(address token) external view returns (address) {
        PoolKey memory key = tokenPoolKeys[token];
        if (address(key.hooks) == address(0)) return address(0);
        return ILaunchHook(address(key.hooks)).creatorOf(key);
    }

    function applySuccessionHead(address token, address newHead) external {
        if (msg.sender != succession) revert OnlySuccession();
        PoolKey memory key = tokenPoolKeys[token];
        ILaunchHook hook = ILaunchHook(address(key.hooks));
        hook.setCreator(key, newHead);
        IFamilyVault(hook.launchInfo(key).familyVault).setHead(newHead);
    }

    function computePoolKey(address token, address quoteToken, uint24 fee, int24 tickSpacing)
        external
        view
        returns (PoolKey memory key)
    {
        return _buildPoolKey(token, quoteToken, fee, tickSpacing);
    }

    function setLaunchHook(address _launchHook) external onlyOwner {
        if (_launchHook == address(0)) revert ZeroAddress();
        launchHook = _launchHook;
        emit LaunchHookUpdated(_launchHook);
    }

    function setVaultFactory(address _vaultFactory) external onlyOwner {
        if (_vaultFactory == address(0)) revert ZeroAddress();
        vaultFactory = _vaultFactory;
        emit VaultFactoryUpdated(_vaultFactory);
    }

    /// @notice Update the router used for same-tx creator buys. Only callable by the owner.
    function setRouter(address _router) external onlyOwner {
        if (_router == address(0)) revert ZeroAddress();
        router = _router;
        emit RouterUpdated(_router);
    }

    function setDefaultFeeSplit(FeeSplit calldata split) external onlyOwner {
        if (uint256(split.creatorBps) + split.familyBps + split.protocolBps != BPS_DENOMINATOR) {
            revert InvalidFeeSplit();
        }
        defaultFeeSplit = split;
    }

    function _buildPoolKey(address token, address quoteToken, uint24 fee, int24 tickSpacing)
        internal
        view
        returns (PoolKey memory key)
    {
        (Currency currency0, Currency currency1) = token < quoteToken
            ? (Currency.wrap(token), Currency.wrap(quoteToken))
            : (Currency.wrap(quoteToken), Currency.wrap(token));
        key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: fee,
            tickSpacing: tickSpacing,
            hooks: IHooks(launchHook)
        });
    }

    function _createVault(address familyToken, address founder, address quoteToken) internal returns (address vault) {
        if (vaultFactory == address(0)) return address(0);
        vault = IFamilyVaultFactory(vaultFactory).createVault(familyToken, founder, quoteToken);
    }

    function _deployToken(
        string memory name,
        string memory symbol,
        uint8 decimals,
        uint256 totalSupply,
        uint16 treasuryBps,
        address quoteToken
    ) internal returns (address token) {
        IFamilyTokenV4.LaunchParams memory params = IFamilyTokenV4.LaunchParams({
            name: name,
            symbol: symbol,
            decimals: decimals,
            totalSupply: totalSupply,
            treasuryBps: treasuryBps,
            familyVault: address(this),
            quoteToken: quoteToken,
            launchHook: launchHook
        });
        FamilyTokenV4 t = new FamilyTokenV4(params, ILaunchMode.LaunchMode.Relaunch, address(this));
        token = address(t);
    }

    function _transferTreasury(address token, address familyVault, uint256 treasuryTokens) internal {
        if (treasuryTokens > 0 && familyVault != address(0)) {
            IERC20(token).transfer(familyVault, treasuryTokens);
        }
    }

    function _prepareSeed(address quoteToken, uint256 amount) internal {
        if (amount == 0) return;
        if (quoteToken == weth) {
            IWETH(weth).deposit{value: amount}();
        } else {
            bool ok = IERC20(quoteToken).transferFrom(msg.sender, address(this), amount);
            if (!ok) revert SeedTransferFailed();
        }
    }

    /// @notice Transfer LP tokens to the hook. Quote tokens are never seeded:
    ///         the pool starts single-sided and the creator buy is the first swap.
    function _fundHook(address token, address quoteToken, uint256 tokenAmount, uint256 quoteAmount) internal {
        if (tokenAmount > 0) {
            IERC20(token).transfer(launchHook, tokenAmount);
        }
        if (quoteAmount > 0) {
            IERC20(quoteToken).transfer(launchHook, quoteAmount);
        }
    }

    /// @notice Execute the creator buy as the first swap on the pool and forward
    ///         the received tokens to the creator. Fees configured on the hook
    ///         apply like on any other swap. This contract must already hold the
    ///         quote tokens (see _prepareSeed); the router pulls them by approval.
    function _executeCreatorBuy(
        PoolKey memory key,
        address token,
        address quoteToken,
        address creator,
        uint256 amount,
        bool tokenIsCurrency0,
        uint256 minTokensOut
    ) internal {
        if (router == address(0)) revert ZeroAddress();
        SwapParams memory params = SwapParams({
            zeroForOne: !tokenIsCurrency0,
            amountSpecified: -int256(amount),
            sqrtPriceLimitX96: tokenIsCurrency0 ? TickMath.MAX_SQRT_PRICE - 1 : TickMath.MIN_SQRT_PRICE + 1
        });
        IERC20(quoteToken).approve(router, amount);
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        uint256 quoteBefore = IERC20(quoteToken).balanceOf(address(this));
        IFamilyV4Router(router).swap(key, params, "", minTokensOut, block.timestamp);
        uint256 received = IERC20(token).balanceOf(address(this)) - balanceBefore;
        if (received > 0) {
            IERC20(token).transfer(creator, received);
        }
        uint256 refund = IERC20(quoteToken).balanceOf(address(this)) - (quoteBefore - amount);
        if (refund > 0) {
            require(IERC20(quoteToken).transfer(creator, refund), "refund failed");
        }
    }

    function _registerLaunch(
        PoolKey memory key,
        address token,
        address creator,
        address familyVault,
        FeeSplit calldata split,
        uint16 swapFeeBps,
        uint16 antiSnipeBps,
        uint256 virtualTokenReserve,
        uint256 virtualQuoteReserve,
        uint256 seedTokenAmount,
        uint256 seedQuoteAmount
    ) internal {
        FeeSplit memory s = split;
        if (s.creatorBps == 0 && s.familyBps == 0 && s.protocolBps == 0) {
            s = defaultFeeSplit;
        }

        ILaunchHook(launchHook).registerLaunch(
            token,
            key,
            ILaunchMode.LaunchMode.Relaunch,
            creator,
            familyVault,
            swapFeeBps,
            s,
            antiSnipeBps,
            0,
            0,
            protocolTreasury,
            virtualTokenReserve,
            virtualQuoteReserve,
            seedTokenAmount,
            seedQuoteAmount,
            0
        );
    }
}
