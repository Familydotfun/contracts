// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ILaunchHook, IFamilyTokenV4, IFamilyVault, IFamilySuccession, IFamilyV4Factory, FeeSplit} from "./interfaces/IFamilyV4.sol";

/// @title FamilyLaunchHook
/// @notice Uniswap V4 hook that manages family token launches, anti-snipe tax,
///         and fee routing to creator, family vault, and protocol treasury.
/// @dev New launches (seedQuoteAmount == 0) are V3-style: 100% of seed tokens are
///      placed as single-sided LP at initialize and held permanently by this hook
///      (no remove/withdraw path). Progressive tiers apply only to relaunches that
///      seed real quote. External LPs may still add/remove their own positions.
contract FamilyLaunchHook is BaseHook, ILaunchHook, IUnlockCallback, Ownable {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using BalanceDeltaLibrary for BalanceDelta;
    using StateLibrary for IPoolManager;
    using SafeCast for uint256;
    using SafeCast for int128;
    using SafeCast for int256;

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 private constant PRICE_PRECISION = 1e18;
    /// @notice Maximum buy or sell tax settable at launch (25%).
    uint16 public constant MAX_TAX_BPS = 2500;
    /// @notice Maximum combined platform swap fee plus directional tax (50%).
    uint16 public constant MAX_COMBINED_FEE_BPS = 5000;
    /// @notice Family vault share of collected LP fees (40%).
    uint16 public constant LP_FAMILY_BPS = 4000;
    /// @notice Creator share of collected LP fees (30%).
    uint16 public constant LP_CREATOR_BPS = 3000;

    /// @notice New-launch factory authorized to register launches.
    ///         Mutable to break deploy circular dependency.
    address public factory;

    /// @notice Standalone relaunch contract authorized to register launches.
    address public relaunch;

    /// @inheritdoc ILaunchHook
    uint256 public defaultAntiSnipeDuration;

    /// @notice Launch data per pool.
    mapping(PoolId => LaunchInfo) public launches;
    /// @notice Immutable per-pool registrar, retained when launch factories rotate.
    mapping(PoolId => address) public launchers;

    /// @notice Succession fallback for pools registered directly by an EOA.
    address public successionModule;

    /// @notice Market-cap tier: when mcap (quote token) crosses threshold, active liquidity rises to activeBps.
    struct LiquidityTier {
        uint256 marketCapQuote;
        uint16 activeBps;
    }

    /// @notice Default tiers applied to every new launch. Owner tunable.
    LiquidityTier[] public defaultTiers;

    /// @notice Current active bps per pool.
    mapping(PoolId => uint16) public activeBps;

    /// @notice Cumulative tokens already seeded into the active V4 position per pool.
    mapping(PoolId => uint256) public activeTokenAmount;

    /// @notice Cumulative quote tokens already seeded into the active V4 position per pool.
    mapping(PoolId => uint256) public activeQuoteAmount;

    /// @notice Reverse lookup: family token => its launch pool.
    mapping(address => PoolId) public tokenPool;

    /// @notice Tick range of the hook's own seeded liquidity position per pool.
    struct SeededRange {
        int24 tickLower;
        int24 tickUpper;
    }

    /// @notice The hook's own add-liquidity position range per pool (salt bytes32(0)).
    mapping(PoolId => SeededRange) public seededRanges;

    /// @dev Actual BalanceDelta of the most recent hook add-liquidity call, used to
    ///      record actual seeded amounts after poolManager.unlock returns.
    BalanceDelta private _lastAddLiquidityDelta;

    /// @dev Amounts collected by the most recent collectPoolFees call.
    uint256 private _collected0;
    uint256 private _collected1;

    /// @inheritdoc ILaunchHook
    function launchInfo(PoolKey calldata key) external view override returns (LaunchInfo memory) {
        return launches[key.toId()];
    }

    error OnlyFactory();
    error OnlyPoolManager();
    error AlreadyRegistered();
    error NotRegistered();
    error InvalidCurrencies();
    error InvalidHookAddress();
    error InvalidFeeSplit();
    error InvalidSwapFee();
    error InvalidTaxBps();
    error TaxIncreaseNotAllowed();
    error NotCreator();
    error ZeroAddress();
    error LaunchFailed();
    error InvalidTier();
    error NothingToDeepen();
    error TiersNotSorted();
    error NotAuthorized();
    /// @notice New launches seed 100% at init; progressive deepen is disabled.
    error NewLaunchFullySeeded();

    enum UnlockAction {
        Donate,
        AddLiquidity,
        Collect
    }

    struct UnlockData {
        UnlockAction action;
        PoolKey key;
        uint256 amount0;
        uint256 amount1;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidityDelta;
    }

    event FactoryUpdated(address indexed factory);
    event RelaunchUpdated(address indexed relaunch);
    event LaunchRegistered(PoolId indexed poolId, address indexed token, LaunchMode mode, address creator);
    event Launched(PoolId indexed poolId, address indexed token);
    event FeeSplitsUpdated(PoolId indexed poolId, uint16 headBps, uint16 familyVaultBps, uint16 protocolBps);
    event ProtocolTreasuryUpdated(PoolId indexed poolId, address treasury);
    event TaxPeriodActivated(PoolId indexed poolId, uint256 end);
    event TaxPeriodDeactivated(PoolId indexed poolId);
    event TaxUpdated(PoolId indexed poolId, uint16 buyTaxBps, uint16 sellTaxBps);
    event FeesRouted(PoolId indexed poolId, address currency, uint256 total);
    /// @notice Hook-captured swap/tax fees donated into the pool so they accrue on the seeded LP until claim.
    event FeesAccruedToLp(PoolId indexed poolId, address currency, uint256 amount);
    event LpFeesRouted(
        PoolId indexed poolId, address currency, uint256 vaultAmount, uint256 creatorAmount, uint256 protocolAmount
    );
    event SuccessionModuleUpdated(address module);
    event LiquidityTiersSet(uint256 count);
    event LiquidityDeepened(PoolId indexed poolId, uint16 oldBps, uint16 newBps, uint256 tokenAmount, uint256 quoteAmount);
    event FeesCollected(PoolId indexed poolId, uint256 amount0, uint256 amount1);
    event Swept(address indexed token, address indexed to, uint256 amount);
    event CreatorUpdated(PoolId indexed poolId, address indexed creator);

    constructor(IPoolManager _poolManager, address _factory, address _owner, uint256 _defaultAntiSnipeDuration)
        BaseHook(_poolManager)
        Ownable(_owner)
    {
        if (_factory == address(0)) revert ZeroAddress();
        if (_owner == address(0)) revert ZeroAddress();
        factory = _factory;
        defaultAntiSnipeDuration = _defaultAntiSnipeDuration;
    }

    /// @notice Update the new-launch factory authorized to register launches.
    function setFactory(address _factory) external onlyOwner {
        if (_factory == address(0)) revert ZeroAddress();
        factory = _factory;
        emit FactoryUpdated(_factory);
    }

    /// @notice Update the relaunch contract authorized to register launches.
    function setRelaunch(address _relaunch) external onlyOwner {
        if (_relaunch == address(0)) revert ZeroAddress();
        relaunch = _relaunch;
        emit RelaunchUpdated(_relaunch);
    }

    /// @notice Set the succession module. Only callable by the owner.
    function setSuccessionModule(address module) external onlyOwner {
        successionModule = module;
        emit SuccessionModuleUpdated(module);
    }

    /// @notice Set the default liquidity tiers applied to new launches. Only callable by the owner.
    ///         Tiers must be sorted by ascending marketCapQuote and activeBps.
    ///         Pass an empty array to disable progressive liquidity (100% active from launch).
    function setLiquidityTiers(LiquidityTier[] calldata tiers) external onlyOwner {
        for (uint256 i = 0; i < tiers.length; i++) {
            if (tiers[i].activeBps > BPS_DENOMINATOR) revert InvalidTier();
            if (i > 0) {
                if (
                    tiers[i].marketCapQuote < tiers[i - 1].marketCapQuote
                        || tiers[i].activeBps < tiers[i - 1].activeBps
                ) revert TiersNotSorted();
            }
        }
        delete defaultTiers;
        for (uint256 i = 0; i < tiers.length; i++) {
            defaultTiers.push(tiers[i]);
        }
        emit LiquidityTiersSet(tiers.length);
    }

    /// @notice View the configured default liquidity tiers.
    function getLiquidityTiers() external view returns (LiquidityTier[] memory) {
        return defaultTiers;
    }

    /// @inheritdoc ILaunchHook
    function getPoolId(PoolKey calldata key) external pure override returns (bytes32) {
        return PoolId.unwrap(key.toId());
    }

    /// @inheritdoc ILaunchHook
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
    ) external override {
        if (msg.sender != factory && msg.sender != relaunch) revert OnlyFactory();
        if (token == address(0)) revert ZeroAddress();
        if (creator == address(0)) revert ZeroAddress();
        if (familyVault == address(0)) revert ZeroAddress();
        if (protocolTreasury == address(0)) revert ZeroAddress();
        if (swapFeeBps > BPS_DENOMINATOR) revert InvalidSwapFee();
        if (buyTaxBps > MAX_TAX_BPS || sellTaxBps > MAX_TAX_BPS) revert InvalidTaxBps();
        if (
            uint256(swapFeeBps) + uint256(buyTaxBps) + uint256(antiSnipeBps) > MAX_COMBINED_FEE_BPS
                || uint256(swapFeeBps) + uint256(sellTaxBps) + uint256(antiSnipeBps) > MAX_COMBINED_FEE_BPS
        ) revert InvalidTaxBps();
        if (
            uint256(split.creatorBps) + uint256(split.familyBps) + uint256(split.protocolBps) != BPS_DENOMINATOR
        ) revert InvalidFeeSplit();
        if (!_containsToken(key, token)) revert InvalidCurrencies();

        PoolId pid = key.toId();
        if (launches[pid].token != address(0)) revert AlreadyRegistered();

        tokenPool[token] = pid;
        launchers[pid] = msg.sender;

        launches[pid] = LaunchInfo({
            token: token,
            mode: mode,
            creator: creator,
            familyVault: familyVault,
            launched: false,
            swapFeeBps: swapFeeBps,
            split: split,
            antiSnipeBps: antiSnipeBps,
            buyTaxBps: buyTaxBps,
            sellTaxBps: sellTaxBps,
            protocolTreasury: protocolTreasury,
            earlyTaxActive: false,
            earlyTaxEnd: 0,
            virtualTokenReserve: virtualTokenReserve,
            virtualQuoteReserve: virtualQuoteReserve,
            seedTokenAmount: seedTokenAmount,
            seedQuoteAmount: seedQuoteAmount,
            liquidityDelta: liquidityDelta
        });

        emit LaunchRegistered(pid, token, mode, creator);
    }

    /// @inheritdoc ILaunchHook
    function setFeeSplits(PoolKey calldata key, FeeSplit calldata split) external override onlyOwner {
        if (
            uint256(split.creatorBps) + uint256(split.familyBps) + uint256(split.protocolBps) != BPS_DENOMINATOR
        ) revert InvalidFeeSplit();
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        info.split = split;
        emit FeeSplitsUpdated(pid, split.creatorBps, split.familyBps, split.protocolBps);
    }

    /// @inheritdoc ILaunchHook
    function setProtocolTreasury(PoolKey calldata key, address treasury) external override onlyOwner {
        if (treasury == address(0)) revert ZeroAddress();
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        info.protocolTreasury = treasury;
        emit ProtocolTreasuryUpdated(pid, treasury);
    }

    /// @inheritdoc ILaunchHook
    function setDefaultAntiSnipeDuration(uint256 duration) external override onlyOwner {
        defaultAntiSnipeDuration = duration;
    }

    /// @inheritdoc ILaunchHook
    function activateTaxPeriod(PoolKey calldata key, uint256 duration) external override onlyOwner {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        uint256 end = block.timestamp + (duration == 0 ? defaultAntiSnipeDuration : duration);
        info.earlyTaxActive = true;
        info.earlyTaxEnd = end;
        IFamilyTokenV4(info.token).setTaxPeriod(true);
        emit TaxPeriodActivated(pid, end);
    }

    /// @inheritdoc ILaunchHook
    function deactivateTaxPeriod(PoolKey calldata key) external override onlyOwner {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        info.earlyTaxActive = false;
        info.earlyTaxEnd = 0;
        IFamilyTokenV4(info.token).setTaxPeriod(false);
        emit TaxPeriodDeactivated(pid);
    }

    /// @inheritdoc ILaunchHook
    function setTaxBps(PoolKey calldata key, uint16 newBuyTaxBps, uint16 newSellTaxBps) external override {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        if (msg.sender != info.creator) revert NotCreator();
        if (newBuyTaxBps > info.buyTaxBps || newSellTaxBps > info.sellTaxBps) revert TaxIncreaseNotAllowed();
        info.buyTaxBps = newBuyTaxBps;
        info.sellTaxBps = newSellTaxBps;
        emit TaxUpdated(pid, newBuyTaxBps, newSellTaxBps);
    }

    /// @inheritdoc ILaunchHook
    function setCreator(PoolKey calldata key, address newCreator) external override {
        if (msg.sender != launchers[key.toId()] && msg.sender != owner()) revert NotAuthorized();
        if (newCreator == address(0)) revert ZeroAddress();
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        info.creator = newCreator;
        emit CreatorUpdated(pid, newCreator);
    }

    /// @inheritdoc ILaunchHook
    function creatorOf(PoolKey calldata key) external view override returns (address) {
        return launches[key.toId()].creator;
    }

    /// @notice Collect LP fees accrued to the hook's seeded position (including
    ///         hook swap/tax fees previously donated into the pool) and route
    ///         them 40/30/30 to vault / creator / protocol. Permissionless —
    ///         anyone may trigger claim so fees cannot get stuck.
    function collectPoolFees(PoolKey calldata key) external {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        _collected0 = 0;
        _collected1 = 0;
        bytes memory data = abi.encode(
            UnlockData({
                action: UnlockAction.Collect,
                key: key,
                amount0: 0,
                amount1: 0,
                tickLower: 0,
                tickUpper: 0,
                liquidityDelta: 0
            })
        );
        poolManager.unlock(data);
        emit FeesCollected(pid, _collected0, _collected1);
    }

    /// @notice Sweep the hook's own ERC-20 balance residue (seed leftovers that never
    ///         became LP) to `to`. Safe because fee routing always takes from
    ///         PoolManager credits; anything sitting in this contract is residue.
    function sweep(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).transfer(to, amount);
        emit Swept(token, to, amount);
    }

    /// @notice Permissionlessly add more token liquidity when the pool's spot market cap
    ///         crosses a configured tier. Applies to launches with a real quote seed;
    ///         single-sided new launches revert with NewLaunchFullySeeded.
    function deepenLiquidity(PoolKey calldata key) external {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        // V3-on-V4 new launches: entire seed is already in the pool and permanently locked.
        if (info.seedQuoteAmount == 0) revert NewLaunchFullySeeded();

        uint256 mcap = _spotMarketcapQuote(key, info.token);
        uint16 targetBps = _targetActiveBps(mcap);
        uint16 currentBps = activeBps[pid];

        if (targetBps <= currentBps) revert NothingToDeepen();

        uint256 addToken = (info.seedTokenAmount * uint256(targetBps)) / BPS_DENOMINATOR - activeTokenAmount[pid];
        // Relaunch seed quote is fully active from launch; deepen only adds tokens.
        uint256 addQuote = 0;

        if (addToken == 0 && addQuote == 0) revert NothingToDeepen();

        _deepenRelaunchLiquidity(key, info, addToken, addQuote);

        activeBps[pid] = targetBps;

        emit LiquidityDeepened(pid, currentBps, targetBps, addToken, addQuote);
    }

    /// @notice Current spot market cap of the token in quote-token wei.
    function spotMarketcapQuote(PoolKey calldata key) external view returns (uint256) {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        return _spotMarketcapQuote(key, info.token);
    }

    /// @notice View the active liquidity amounts and bps for a pool.
    function activeLiquidity(PoolKey calldata key)
        external
        view
        returns (uint256 tokenAmount, uint256 quoteAmount, uint16 bps)
    {
        PoolId pid = key.toId();
        return (activeTokenAmount[pid], activeQuoteAmount[pid], activeBps[pid]);
    }

    /// @notice V4 hook permissions.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @dev Validate that the pool key matches a registered launch.
    function _beforeInitialize(address, PoolKey calldata key, uint160) internal view override returns (bytes4) {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (info.token == address(0)) revert NotRegistered();
        if (key.hooks != IHooks(this)) revert InvalidHookAddress();
        if (!_containsToken(key, info.token)) revert InvalidCurrencies();
        return IHooks.beforeInitialize.selector;
    }

    /// @dev Seed liquidity and mark the token as launched.
    function _afterInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96, int24)
        internal
        override
        returns (bytes4)
    {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        info.launched = true;

        IFamilyTokenV4(info.token).markLaunched();

        uint256 initialToken;
        uint256 initialQuote = info.seedQuoteAmount;
        if (info.seedQuoteAmount == 0) {
            initialToken = info.seedTokenAmount;
            activeBps[pid] = uint16(BPS_DENOMINATOR);
        } else {
            bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == info.token;
            uint256 pairedToken =
                (info.seedQuoteAmount * PRICE_PRECISION) / _quotePerToken(sqrtPriceX96, tokenIsCurrency0);
            uint256 targetToken = info.seedTokenAmount;
            if (info.mode == LaunchMode.Relaunch) {
                uint256 launchMcap = _spotMarketcapQuote(key, info.token);
                targetToken = (info.seedTokenAmount * uint256(_targetActiveBps(launchMcap))) / BPS_DENOMINATOR;
            }
            initialToken = pairedToken < targetToken ? pairedToken : targetToken;
            activeBps[pid] = uint16((initialToken * BPS_DENOMINATOR) / info.seedTokenAmount);
        }

        if (info.seedQuoteAmount == 0) {
            _seedNewLaunchLiquidity(key, info, sqrtPriceX96, initialToken);
        } else {
            _seedTwoSidedLiquidity(key, info, sqrtPriceX96, initialToken, initialQuote);
        }

        emit Launched(pid, info.token);
        return IHooks.afterInitialize.selector;
    }

    /// @dev Apply swap fee, directional buy/sell tax, and anti-snipe tax.
    ///      All three are captured on the specified side, so every amount is
    ///      denominated in the currency the user specified for the swap.
    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        view
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (!info.launched) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        uint256 specifiedAbs = params.amountSpecified < 0
            ? uint256(-params.amountSpecified)
            : uint256(params.amountSpecified);

        uint256 swapFeeAmount = specifiedAbs * uint256(info.swapFeeBps) / BPS_DENOMINATOR;
        if (swapFeeAmount > type(uint128).max) swapFeeAmount = type(uint128).max;

        uint256 directionalTaxAmount =
            specifiedAbs * _directionalTaxBps(info, key, params.zeroForOne) / BPS_DENOMINATOR;
        if (directionalTaxAmount > type(uint128).max) directionalTaxAmount = type(uint128).max;

        uint256 taxAmount = 0;
        if (info.earlyTaxActive && block.timestamp < info.earlyTaxEnd) {
            taxAmount = specifiedAbs * uint256(info.antiSnipeBps) / BPS_DENOMINATOR;
            if (taxAmount > type(uint128).max) taxAmount = type(uint128).max;
        }

        uint256 captured = swapFeeAmount + directionalTaxAmount + taxAmount;
        return (
            IHooks.beforeSwap.selector,
            toBeforeSwapDelta(int128(int256(captured)), 0),
            0
        );
    }

    /// @dev Accrue the swap fee, directional tax, and anti-snipe tax captured
    ///      on the specified side in beforeSwap into the pool as a donate so
    ///      they sit on the seeded LP until collectPoolFees. For exact-input
    ///      the specified side is the input; for exact-output it is the output.
    ///      The captured amount is a hook credit in this callback and pays the donate.
    function _afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        if (!info.launched) return (IHooks.afterSwap.selector, 0);

        uint256 specifiedAbs = params.amountSpecified < 0
            ? uint256(-params.amountSpecified)
            : uint256(params.amountSpecified);

        uint256 swapFeeAmount = specifiedAbs * uint256(info.swapFeeBps) / BPS_DENOMINATOR;
        uint256 directionalTaxAmount =
            specifiedAbs * _directionalTaxBps(info, key, params.zeroForOne) / BPS_DENOMINATOR;
        uint256 routedAmount = swapFeeAmount + directionalTaxAmount;
        if (info.earlyTaxActive && block.timestamp < info.earlyTaxEnd) {
            routedAmount += specifiedAbs * uint256(info.antiSnipeBps) / BPS_DENOMINATOR;
        }

        Currency inputCurrency = params.zeroForOne ? key.currency0 : key.currency1;
        Currency outputCurrency = params.zeroForOne ? key.currency1 : key.currency0;
        Currency specifiedCurrency = params.amountSpecified < 0 ? inputCurrency : outputCurrency;

        if (routedAmount > 0) {
            _accrueFeesToLp(pid, key, specifiedCurrency, routedAmount);
        }

        return (IHooks.afterSwap.selector, 0);
    }

    /// @dev Donate hook-captured fees into the pool so they accrue on LP until claim.
    ///      The beforeSwap fee credit funds the donate in the same unlock — no
    ///      external ERC-20 transfer is required when amounts match.
    function _accrueFeesToLp(PoolId pid, PoolKey calldata key, Currency currency, uint256 amount) internal {
        if (amount == 0) return;
        bool isCurrency0 = Currency.unwrap(currency) == Currency.unwrap(key.currency0);
        uint256 amount0 = isCurrency0 ? amount : 0;
        uint256 amount1 = isCurrency0 ? 0 : amount;
        poolManager.donate(key, amount0, amount1, "");
        emit FeesAccruedToLp(pid, Currency.unwrap(currency), amount);
    }

    /// @notice Buy or sell tax bps for a swap direction. Selling the family token
    ///         (token on the input side) uses sellTaxBps; buying uses buyTaxBps.
    function _directionalTaxBps(LaunchInfo storage info, PoolKey calldata key, bool zeroForOne)
        internal
        view
        returns (uint256)
    {
        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == info.token;
        bool tokenIn = zeroForOne == tokenIsCurrency0;
        return tokenIn ? uint256(info.sellTaxBps) : uint256(info.buyTaxBps);
    }

    /// @dev Callback from the pool poolManager during unlock.
    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        UnlockData memory u = abi.decode(data, (UnlockData));

        if (u.action == UnlockAction.Donate) {
            _donate(u.key, u.amount0, u.amount1);
        } else if (u.action == UnlockAction.AddLiquidity) {
            _addLiquidity(u.key, u.tickLower, u.tickUpper, u.liquidityDelta);
        } else if (u.action == UnlockAction.Collect) {
            _collectPoolFees(u.key);
        }

        return "";
    }

    /// @notice Add seed liquidity using only the active fraction of the reserves.
    function _seedTwoSidedLiquidity(
        PoolKey calldata key,
        LaunchInfo storage info,
        uint160 sqrtPriceX96,
        uint256 tokenAmount,
        uint256 quoteAmount
    ) internal {
        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == info.token;

        int24 tickLower = _alignTick(TickMath.MIN_TICK, key.tickSpacing);
        int24 tickUpper = _alignTick(TickMath.MAX_TICK, key.tickSpacing);
        uint160 sqrtPriceAX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceBX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        uint128 liquidity = _computeLiquidityForAmounts(
            sqrtPriceX96,
            sqrtPriceAX96,
            sqrtPriceBX96,
            tokenIsCurrency0 ? tokenAmount : quoteAmount,
            tokenIsCurrency0 ? quoteAmount : tokenAmount
        );

        bytes memory data = abi.encode(
            UnlockData({
                action: UnlockAction.AddLiquidity,
                key: key,
                amount0: 0,
                amount1: 0,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: liquidity
            })
        );
        poolManager.unlock(data);

        seededRanges[key.toId()] = SeededRange({tickLower: tickLower, tickUpper: tickUpper});
        _recordSeededAmounts(key, tokenIsCurrency0);
    }

    /// @notice Record the ACTUAL token/quote amounts deposited by the most recent
    ///         hook add-liquidity call so deepenLiquidity math matches balances.
    function _recordSeededAmounts(PoolKey calldata key, bool tokenIsCurrency0) internal {
        uint256 deposited0 = _lastAddLiquidityDelta.amount0() < 0
            ? uint256(-int256(_lastAddLiquidityDelta.amount0()))
            : 0;
        uint256 deposited1 = _lastAddLiquidityDelta.amount1() < 0
            ? uint256(-int256(_lastAddLiquidityDelta.amount1()))
            : 0;
        PoolId pid = key.toId();
        activeTokenAmount[pid] += tokenIsCurrency0 ? deposited0 : deposited1;
        activeQuoteAmount[pid] += tokenIsCurrency0 ? deposited1 : deposited0;
    }

    /// @notice Add additional full-range liquidity for a relaunch.
    function _deepenRelaunchLiquidity(
        PoolKey calldata key,
        LaunchInfo storage info,
        uint256 addToken,
        uint256 addQuote
    ) internal {
        if (addToken == 0 && addQuote == 0) return;
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        _seedTwoSidedLiquidity(key, info, sqrtPriceX96, addToken, addQuote);
    }

    /// @notice Seed single-sided token liquidity for a new launch, matching the V3 one-sided pattern.
    function _seedNewLaunchLiquidity(
        PoolKey calldata key,
        LaunchInfo storage info,
        uint160 sqrtPriceX96,
        uint256 tokenAmount
    ) internal {
        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == info.token;
        int24 currentTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);

        int24 tickLower;
        int24 tickUpper;
        uint256 amount0;
        uint256 amount1;
        if (tokenIsCurrency0) {
            tickLower = _nextUsableTick(currentTick, key.tickSpacing);
            if (TickMath.getSqrtPriceAtTick(tickLower) < sqrtPriceX96) tickLower += key.tickSpacing;
            tickUpper = _alignTick(TickMath.MAX_TICK, key.tickSpacing);
            amount0 = tokenAmount;
            amount1 = 0;
        } else {
            tickLower = _alignTick(TickMath.MIN_TICK, key.tickSpacing);
            tickUpper = _prevUsableTick(currentTick, key.tickSpacing);
            amount0 = 0;
            amount1 = tokenAmount;
        }

        uint160 sqrtPriceAX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceBX96 = TickMath.getSqrtPriceAtTick(tickUpper);
        uint128 liquidity = _computeLiquidityForAmounts(sqrtPriceX96, sqrtPriceAX96, sqrtPriceBX96, amount0, amount1);

        bytes memory data = abi.encode(
            UnlockData({
                action: UnlockAction.AddLiquidity,
                key: key,
                amount0: 0,
                amount1: 0,
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: liquidity
            })
        );
        poolManager.unlock(data);

        seededRanges[key.toId()] = SeededRange({tickLower: tickLower, tickUpper: tickUpper});
        _recordSeededAmounts(key, tokenIsCurrency0);
    }

    /// @notice Add additional single-sided token liquidity for a new launch above the current price.
    function _deepenNewLaunchLiquidity(PoolKey calldata key, LaunchInfo storage info, uint256 addToken) internal {
        if (addToken == 0) return;
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        _seedNewLaunchLiquidity(key, info, sqrtPriceX96, addToken);
    }

    /// @notice Align a tick to a multiple of the pool tick spacing, staying inside the valid range.
    function _alignTick(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        return (tick / tickSpacing) * tickSpacing;
    }

    /// @notice Round a tick up to the next multiple of the pool tick spacing.
    function _nextUsableTick(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        int24 rem = tick % tickSpacing;
        if (rem == 0) return tick;
        if (tick >= 0) {
            return tick + (tickSpacing - rem);
        } else {
            return tick - rem;
        }
    }

    /// @notice Round a tick down to the previous multiple of the pool tick spacing.
    function _prevUsableTick(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        int24 rem = tick % tickSpacing;
        if (rem == 0) return tick;
        if (tick >= 0) {
            return tick - rem;
        } else {
            return tick - (tickSpacing + rem);
        }
    }

    /// @notice Compute liquidity for a range from the provided seed amounts.
    function _computeLiquidityForAmounts(
        uint160 sqrtPriceX96,
        uint160 sqrtPriceAX96,
        uint160 sqrtPriceBX96,
        uint256 amount0,
        uint256 amount1
    ) internal pure returns (uint128) {
        return LiquidityAmounts.getLiquidityForAmounts(sqrtPriceX96, sqrtPriceAX96, sqrtPriceBX96, amount0, amount1);
    }

    /// @notice Execute a donate and settle the resulting deltas.
    function _donate(PoolKey memory key, uint256 amount0, uint256 amount1) internal {
        BalanceDelta delta = poolManager.donate(key, amount0, amount1, "");
        if (delta.amount0() < 0) {
            _settle(key.currency0, uint256(-int256(delta.amount0())));
        }
        if (delta.amount1() < 0) {
            _settle(key.currency1, uint256(-int256(delta.amount1())));
        }
    }

    /// @notice Execute a liquidity addition and settle the resulting deltas.
    function _addLiquidity(PoolKey memory key, int24 tickLower, int24 tickUpper, uint128 liquidityDelta) internal {
        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidityDelta: int256(uint256(liquidityDelta)),
            salt: bytes32(0)
        });
        (BalanceDelta delta, ) = poolManager.modifyLiquidity(key, params, "");
        _lastAddLiquidityDelta = delta;
        if (delta.amount0() < 0) {
            _settle(key.currency0, uint256(-int256(delta.amount0())));
        }
        if (delta.amount1() < 0) {
            _settle(key.currency1, uint256(-int256(delta.amount1())));
        }
    }

    /// @notice Claim the LP fees accrued to the hook's own seeded position
    ///         (owner address(this), stored tick range, salt bytes32(0)) and route
    ///         the collected amounts with the fixed LP fee ratio. Caller delta from a
    ///         zero-liquidity modifyLiquidity is the fee claim in this PoolManager.
    function _collectPoolFees(PoolKey memory key) internal {
        PoolId pid = key.toId();
        LaunchInfo storage info = launches[pid];
        SeededRange memory range = seededRanges[pid];
        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: range.tickLower,
            tickUpper: range.tickUpper,
            liquidityDelta: 0,
            salt: bytes32(0)
        });
        (BalanceDelta delta, ) = poolManager.modifyLiquidity(key, params, "");
        if (delta.amount0() < 0) {
            _settle(key.currency0, uint256(-int256(delta.amount0())));
        }
        if (delta.amount1() < 0) {
            _settle(key.currency1, uint256(-int256(delta.amount1())));
        }
        uint256 amount0 = delta.amount0() > 0 ? uint256(int256(delta.amount0())) : 0;
        uint256 amount1 = delta.amount1() > 0 ? uint256(int256(delta.amount1())) : 0;
        if (amount0 > 0) {
            _routeLpFees(pid, info, key.currency0, amount0);
        }
        if (amount1 > 0) {
            _routeLpFees(pid, info, key.currency1, amount1);
        }
        _collected0 = amount0;
        _collected1 = amount1;
    }

    /// @notice Split collected LP fees between family vault, creator, and protocol
    ///         treasury. Uses a fixed ratio independent of the swap fee split.
    function _routeLpFees(PoolId pid, LaunchInfo storage info, Currency currency, uint256 total) internal {
        uint256 vaultAmount = total * uint256(LP_FAMILY_BPS) / BPS_DENOMINATOR;
        uint256 creatorAmount = total * uint256(LP_CREATOR_BPS) / BPS_DENOMINATOR;
        uint256 protocolAmount = total - vaultAmount - creatorAmount;

        address recipient = _feeRecipient(pid, info);
        if (recipient == info.familyVault) {
            vaultAmount += creatorAmount;
            creatorAmount = 0;
        }
        _take(currency, info.familyVault, vaultAmount);
        _take(currency, recipient, creatorAmount);
        _take(currency, info.protocolTreasury, protocolAmount);
        emit LpFeesRouted(pid, Currency.unwrap(currency), vaultAmount, creatorAmount, protocolAmount);
    }

    /// @notice Settle a currency owed to the pool poolManager.
    function _settle(Currency currency, uint256 amount) internal {
        if (amount == 0) return;
        if (currency.isAddressZero()) {
            poolManager.settle{value: amount}();
        } else {
            poolManager.sync(currency);
            IERC20Minimal(Currency.unwrap(currency)).transfer(address(poolManager), amount);
            poolManager.settle();
        }
    }

    /// @notice Take a currency from the pool poolManager and route it to a recipient.
    function _take(Currency currency, address to, uint256 amount) internal {
        if (amount == 0 || to == address(0)) return;
        poolManager.take(currency, to, amount);
    }

    /// @notice Split and route fees to creator, family vault, and protocol treasury.
    function _routeFees(PoolId pid, LaunchInfo storage info, Currency currency, uint256 total) internal {
        FeeSplit memory split = info.split;
        uint256 headAmount = total * uint256(split.creatorBps) / BPS_DENOMINATOR;
        uint256 vaultAmount = total * uint256(split.familyBps) / BPS_DENOMINATOR;
        uint256 protocolAmount = total - headAmount - vaultAmount;

        _take(currency, _feeRecipient(pid, info), headAmount);
        _take(currency, info.familyVault, vaultAmount);
        _take(currency, info.protocolTreasury, protocolAmount);

        emit FeesRouted(pid, Currency.unwrap(currency), total);
    }

    function _feeRecipient(PoolId pid, LaunchInfo storage info) internal view returns (address) {
        address launcher = launchers[pid];
        address module = launcher.code.length == 0
            ? successionModule
            : IFamilyV4Factory(launcher).succession();
        if (module != address(0) && IFamilySuccession(module).feesFrozen(info.token)) return info.familyVault;
        return info.creator;
    }

    /// @notice Return true if the pool key contains the given token address.
    function _containsToken(PoolKey calldata key, address token) internal pure returns (bool) {
        return Currency.unwrap(key.currency0) == token || Currency.unwrap(key.currency1) == token;
    }

    /// @notice Target active bps for a given market cap based on default tiers.
    function _targetActiveBps(uint256 marketCapQuote) internal view returns (uint16) {
        uint16 target = defaultTiers.length > 0 ? defaultTiers[0].activeBps : 10_000;
        for (uint256 i = 0; i < defaultTiers.length; i++) {
            if (marketCapQuote >= defaultTiers[i].marketCapQuote) {
                target = defaultTiers[i].activeBps;
            } else {
                break;
            }
        }
        return target;
    }

    /// @notice Spot market cap in quote-token wei.
    function _spotMarketcapQuote(PoolKey memory key, address token) internal view returns (uint256) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == token;
        uint256 totalSupply = IERC20(token).totalSupply();
        uint256 qpt = _quotePerToken(sqrtPriceX96, tokenIsCurrency0);
        return FullMath.mulDiv(totalSupply, qpt, PRICE_PRECISION);
    }

    /// @notice Quote-token wei per token-wei, 18-decimal precision.
    function _quotePerToken(uint160 sqrtPriceX96, bool tokenIsCurrency0) internal pure returns (uint256) {
        uint256 sqrtPrice = uint256(sqrtPriceX96);
        if (tokenIsCurrency0) {
            return FullMath.mulDiv(sqrtPrice, sqrtPrice * PRICE_PRECISION, uint256(1) << 192);
        } else {
            if (sqrtPrice <= type(uint128).max) {
                return FullMath.mulDiv(uint256(1) << 192, PRICE_PRECISION, sqrtPrice * sqrtPrice);
            }
            uint256 ratioX128 = FullMath.mulDiv(sqrtPrice, sqrtPrice, uint256(1) << 64);
            return FullMath.mulDiv(uint256(1) << 128, PRICE_PRECISION, ratioX128);
        }
    }
}
