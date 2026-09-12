// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {
    ILaunchHook, IFamilyTokenV4, IFamilyVault, IFamilyVaultFactory, IFamilySuccession, ILaunchMode, IFamilyV4Router, FeeSplit
} from "./interfaces/IFamilyV4.sol";
import {FamilyTokenV4} from "./FamilyTokenV4.sol";
import {FamilyTokenVesting} from "./FamilyTokenVesting.sol";
import {FamilyAirdrop} from "./FamilyAirdrop.sol";

/// @title FamilyV4Factory
/// @notice Deploys new family tokens and seeds their V4 pools as single-sided
///         virtual LP. Airdrop / migration relaunches live on FamilyRelaunch.
contract FamilyV4Factory is Ownable {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using SafeCast for uint256;

    uint256 public constant BPS_DENOMINATOR = 10_000;
    /// @notice Minimum Family Vault endowment (5% of supply).
    uint16 public constant MIN_TREASURY_BPS = 500;
    /// @notice Maximum Family Vault endowment (10% of supply).
    uint16 public constant MAX_TREASURY_BPS = 1000;
    /// @notice Maximum team vesting allocation (30% of supply).
    uint16 public constant MAX_VESTING_BPS = 3000;
    /// @notice Minimum vesting lockup (cliff) from launch.
    uint64 public constant MIN_VESTING_CLIFF = 90 days;
    /// @notice Minimum linear release period after the cliff.
    uint64 public constant MIN_VESTING_DURATION = 90 days;
    /// @notice Maximum linear release period after the cliff.
    uint64 public constant MAX_VESTING_DURATION = 1460 days;
    /// @notice Maximum buy or sell tax at launch (25%).
    uint16 public constant MAX_TAX_BPS = 2500;

    /// @notice Optional team vesting selected at launch. Zero bps disables it.
    struct VestingParams {
        uint16 bps;
        uint64 cliff;
        uint64 duration;
        address beneficiary;
    }

    /// @notice Optional community airdrop selected at launch. Zero bps disables it.
    ///         The factory deploys a FamilyAirdrop contract holding the allocation
    ///         with the merkle root published in the launch tx.
    ///         Send-to-migrate (old → new) uses FamilyRelaunch → FamilyTokenMigrator.
    struct AirdropParams {
        uint16 bps;
        /// @notice Claim window in seconds; deadline = launch timestamp + durationSec.
        uint64 durationSec;
        /// @notice Merkle root of (account, allocation) leaves.
        bytes32 merkleRoot;
    }

    address public launchHook;
    address public immutable poolManager;
    address public immutable weth;
    address public vaultFactory;
    address public succession;
    address public immutable protocolTreasury;
    uint256 public immutable launchFee;
    /// @notice Router used for the same-tx creator buy on a new pool.
    address public router;

    /// @notice Pool key per launched token, used to reach the hook for succession.
    mapping(address => PoolKey) public tokenPoolKeys;

    /// @notice Default fee split used when the caller does not provide overrides.
    FeeSplit public defaultFeeSplit;

    error ZeroAddress();
    error InvalidBps();
    error InvalidTreasuryBps();
    error InvalidVestingBps();
    error InvalidVestingCliff();
    error InvalidVestingDuration();
    error InvalidTaxBps();
    error MissingMerkleRoot();
    error InvalidFeeSplit();
    error FeeMismatch();
    error AlreadyInitialized();
    error LaunchFailed();
    error NativeNotAllowed();
    error SeedTransferFailed();
    error ZeroVirtualReserves();
    error InvalidSqrtPrice();
    error InvalidAirdropDuration();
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
    event SuccessionUpdated(address indexed succession);
    event RouterUpdated(address indexed router);
    event VestingCreated(
        address indexed token,
        address indexed vesting,
        address indexed beneficiary,
        uint256 amount,
        uint64 cliff,
        uint64 duration
    );
    event AirdropCreated(
        address indexed token, address indexed airdrop, address indexed owner, uint256 amount, uint256 deadline
    );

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

    function createNewLaunch(
        string calldata name,
        string calldata symbol,
        uint8 decimals,
        uint256 totalSupply,
        uint16 treasuryBps,
        address quoteToken,
        uint256 seedAmount,
        uint24 poolFee,
        int24 tickSpacing,
        uint160 sqrtPriceX96,
        uint16 swapFeeBps,
        uint16 antiSnipeBps,
        uint16 buyTaxBps,
        uint16 sellTaxBps,
        FeeSplit calldata feeSplit,
        uint256 virtualTokenReserve,
        uint256 virtualQuoteReserve,
        VestingParams calldata vesting,
        AirdropParams calldata airdrop
    ) external payable returns (address token, PoolKey memory key) {
        // V3-style endowment: 5–10% of supply to the Family Vault.
        if (treasuryBps < MIN_TREASURY_BPS || treasuryBps > MAX_TREASURY_BPS) revert InvalidTreasuryBps();

        if (vesting.bps > 0) {
            if (vesting.bps > MAX_VESTING_BPS) revert InvalidVestingBps();
            if (vesting.cliff < MIN_VESTING_CLIFF) revert InvalidVestingCliff();
            if (vesting.duration < MIN_VESTING_DURATION || vesting.duration > MAX_VESTING_DURATION) {
                revert InvalidVestingDuration();
            }
        }
        if (airdrop.bps > 0 && airdrop.durationSec == 0) revert InvalidAirdropDuration();
        if (airdrop.bps > 0 && airdrop.merkleRoot == bytes32(0)) revert MissingMerkleRoot();
        if (buyTaxBps > MAX_TAX_BPS || sellTaxBps > MAX_TAX_BPS) revert InvalidTaxBps();
        if (uint256(treasuryBps) + uint256(vesting.bps) + uint256(airdrop.bps) > BPS_DENOMINATOR) {
            revert InvalidBps();
        }

        uint256 devBuyAmount = seedAmount;
        if (quoteToken == address(0)) quoteToken = weth;
        uint256 expectedValue = launchFee + (quoteToken == weth ? devBuyAmount : 0);
        if (msg.value != expectedValue) revert FeeMismatch();
        address creator = msg.sender;

        token = _deployToken(
            name,
            symbol,
            decimals,
            totalSupply,
            treasuryBps,
            address(this),
            quoteToken
        );

        address familyVault = _createVault(token, creator, quoteToken);
        IFamilyTokenV4(token).setFamilyVault(familyVault);

        uint256 treasuryTokens = (totalSupply * uint256(treasuryBps)) / BPS_DENOMINATOR;
        uint256 vestingTokens = vesting.bps > 0 ? (totalSupply * uint256(vesting.bps)) / BPS_DENOMINATOR : 0;
        uint256 airdropTokens = airdrop.bps > 0 ? (totalSupply * uint256(airdrop.bps)) / BPS_DENOMINATOR : 0;
        uint256 lpTokens = totalSupply - treasuryTokens - vestingTokens - airdropTokens;

        _transferTreasury(token, familyVault, treasuryTokens);
        try IFamilyVault(familyVault).receiveEndowment(treasuryTokens) {} catch {}

        // Team vesting: allocation minted to an immutable cliff + linear contract.
        if (vestingTokens > 0) {
            address beneficiary = vesting.beneficiary == address(0) ? creator : vesting.beneficiary;
            FamilyTokenVesting v =
                new FamilyTokenVesting(token, beneficiary, block.timestamp, vesting.cliff, vesting.duration);
            IERC20(token).transfer(address(v), vestingTokens);
            emit VestingCreated(token, address(v), beneficiary, vestingTokens, vesting.cliff, vesting.duration);
        }

        // Community airdrop: allocation held by a merkle-claim contract whose
        // root is published in this launch tx.
        if (airdropTokens > 0) {
            FamilyAirdrop a = new FamilyAirdrop(
                token,
                familyVault,
                block.timestamp + airdrop.durationSec,
                creator,
                airdrop.merkleRoot
            );
            IERC20(token).transfer(address(a), airdropTokens);
            emit AirdropCreated(
                token, address(a), creator, airdropTokens, block.timestamp + airdrop.durationSec
            );
        }

        key = _buildPoolKey(token, quoteToken, poolFee, tickSpacing);
        tokenPoolKeys[token] = key;

        if (devBuyAmount > 0 && quoteToken != weth) {
            bool ok = IERC20(quoteToken).transferFrom(creator, address(this), devBuyAmount);
            if (!ok) revert SeedTransferFailed();
        }

        // The creator buy executes as the first swap on the pool after initialize.
        uint256 expectedBuyTokens = 0;
        uint256 minBuyTokens = 0;
        bool tokenIsCurrency0 = token < quoteToken;
        if (devBuyAmount > 0) {
            if (virtualTokenReserve == 0 || virtualQuoteReserve == 0) revert ZeroVirtualReserves();
            // The passed sqrtPriceX96 must match the price implied by the virtual
            // reserves (within 0.5%) so the creator buy cannot be decoupled from
            // the pool price. ratio = 1e6 * passedPrice / impliedPrice.
            uint256 impliedX192 = tokenIsCurrency0
                ? FullMath.mulDiv(virtualQuoteReserve, uint256(1) << 192, virtualTokenReserve)
                : FullMath.mulDiv(virtualTokenReserve, uint256(1) << 192, virtualQuoteReserve);
            uint256 priceRatio = FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96) * 1e6, impliedX192);
            if (priceRatio < 995_000 || priceRatio > 1_005_000) revert InvalidSqrtPrice();
            expectedBuyTokens = _devBuyTokens(virtualTokenReserve, virtualQuoteReserve, devBuyAmount);
            uint256 feeBps = uint256(swapFeeBps) + uint256(buyTaxBps) + uint256(antiSnipeBps);
            if (feeBps < BPS_DENOMINATOR) {
                minBuyTokens = (expectedBuyTokens * (BPS_DENOMINATOR - feeBps)) / BPS_DENOMINATOR;
            }
        }

        uint256 hookTokens = lpTokens;
        _fundHook(token, quoteToken, hookTokens, 0);

        _registerLaunch(
            key,
            token,
            creator,
            familyVault,
            ILaunchMode.LaunchMode.NewLaunch,
            feeSplit,
            swapFeeBps,
            antiSnipeBps,
            buyTaxBps,
            sellTaxBps,
            virtualTokenReserve,
            virtualQuoteReserve,
            hookTokens,
            0,
            0
        );

        _initializePool(key, sqrtPriceX96);
        if (devBuyAmount > 0) {
            _executeCreatorBuy(key, token, quoteToken, creator, devBuyAmount, tokenIsCurrency0, minBuyTokens, quoteToken == weth);
        }

        // Register with succession AFTER the creator buy so the head's launch
        // balance snapshot captures the dev-buy tokens (dump-abandonment signal).
        if (succession != address(0)) {
            IFamilySuccession(succession).onTokenLaunched(token, creator);
        }

        if (launchFee > 0) {
            (bool ok,) = protocolTreasury.call{value: launchFee}("");
            if (!ok) revert LaunchFailed();
        }

        emit Launched(token, key.toId(), ILaunchMode.LaunchMode.NewLaunch, creator, familyVault, quoteToken, address(0));
    }

    function computePoolKey(address token, address quoteToken, uint24 fee, int24 tickSpacing)
        external
        view
        returns (PoolKey memory key)
    {
        return _buildPoolKey(token, quoteToken, fee, tickSpacing);
    }

    /// @notice Update the launch hook address. Only callable by the owner.
    function setLaunchHook(address _launchHook) external onlyOwner {
        if (_launchHook == address(0)) revert ZeroAddress();
        launchHook = _launchHook;
        emit LaunchHookUpdated(_launchHook);
    }

    /// @notice Update the vault factory used to create family vaults. Only callable by the owner.
    function setVaultFactory(address _vaultFactory) external onlyOwner {
        if (_vaultFactory == address(0)) revert ZeroAddress();
        vaultFactory = _vaultFactory;
        emit VaultFactoryUpdated(_vaultFactory);
    }

    /// @notice Update the succession module authorized to replace launch heads.
    function setSuccession(address _succession) external onlyOwner {
        if (_succession == address(0)) revert ZeroAddress();
        succession = _succession;
        emit SuccessionUpdated(_succession);
    }

    /// @notice Update the router used for same-tx creator buys. Only callable by the owner.
    function setRouter(address _router) external onlyOwner {
        if (_router == address(0)) revert ZeroAddress();
        router = _router;
        emit RouterUpdated(_router);
    }

    /// @notice Current launch creator (head) for a token, as recorded by the hook.
    function headOf(address token) external view returns (address) {
        PoolKey memory key = tokenPoolKeys[token];
        if (address(key.hooks) == address(0)) return address(0);
        return ILaunchHook(address(key.hooks)).creatorOf(key);
    }

    /// @notice Replace the launch creator (head) for a token. Only callable by the
    ///         succession module.
    function applySuccessionHead(address token, address newHead) external {
        if (msg.sender != succession) revert OnlySuccession();
        PoolKey memory key = tokenPoolKeys[token];
        ILaunchHook hook = ILaunchHook(address(key.hooks));
        hook.setCreator(key, newHead);
        IFamilyVault(hook.launchInfo(key).familyVault).setHead(newHead);
    }

    /// @notice Update the default fee split. Only callable by the owner.
    function setDefaultFeeSplit(FeeSplit calldata split) external onlyOwner {
        if (uint256(split.creatorBps) + split.familyBps + split.protocolBps != BPS_DENOMINATOR) {
            revert InvalidFeeSplit();
        }
        defaultFeeSplit = split;
    }

    /// @notice Build a sorted pool key for V4.
    function _buildPoolKey(address token, address quoteToken, uint24 fee, int24 tickSpacing)
        internal
        view
        returns (PoolKey memory key)
    {
        (Currency currency0, Currency currency1) = token < quoteToken
            ? (Currency.wrap(token), Currency.wrap(quoteToken))
            : (Currency.wrap(quoteToken), Currency.wrap(token));
        key = PoolKey({currency0: currency0, currency1: currency1, fee: fee, tickSpacing: tickSpacing, hooks: IHooks(launchHook)});
    }

    /// @notice Create a family vault for the new token.
    function _createVault(address familyToken, address founder, address quoteToken) internal returns (address vault) {
        if (vaultFactory == address(0)) return address(0);
        vault = IFamilyVaultFactory(vaultFactory).createVault(familyToken, founder, quoteToken);
    }

    /// @notice Deploy a FamilyTokenV4 with the given parameters.
    function _deployToken(
        string memory name,
        string memory symbol,
        uint8 decimals,
        uint256 totalSupply,
        uint16 treasuryBps,
        address familyVault,
        address quoteToken
    ) internal returns (address token) {
        IFamilyTokenV4.LaunchParams memory params = IFamilyTokenV4.LaunchParams({
            name: name,
            symbol: symbol,
            decimals: decimals,
            totalSupply: totalSupply,
            treasuryBps: treasuryBps,
            familyVault: familyVault,
            quoteToken: quoteToken,
            launchHook: launchHook
        });

        FamilyTokenV4 t = new FamilyTokenV4(params, ILaunchMode.LaunchMode.NewLaunch, address(this));
        token = address(t);
    }

    /// @notice Transfer treasury tokens from the factory to the family vault.
    function _transferTreasury(address token, address familyVault, uint256 treasuryTokens) internal {
        if (treasuryTokens > 0 && familyVault != address(0)) {
            IERC20(token).transfer(familyVault, treasuryTokens);
        }
    }

    function _devBuyTokens(uint256 virtualTokenReserve, uint256 virtualQuoteReserve, uint256 quoteIn)
        internal
        pure
        returns (uint256)
    {
        if (quoteIn == 0 || virtualTokenReserve == 0 || virtualQuoteReserve == 0) return 0;
        return (virtualTokenReserve * quoteIn) / (virtualQuoteReserve + quoteIn);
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
    ///         apply like on any other swap.
    /// @param nativeInput True when the quote is paid from this contract's ETH
    ///        balance (router wraps it); false when this contract already holds
    ///        the quote token (approval path).
    function _executeCreatorBuy(
        PoolKey memory key,
        address token,
        address quoteToken,
        address creator,
        uint256 amount,
        bool tokenIsCurrency0,
        uint256 minTokensOut,
        bool nativeInput
    ) internal {
        if (router == address(0)) revert ZeroAddress();
        SwapParams memory params = SwapParams({
            zeroForOne: !tokenIsCurrency0,
            amountSpecified: -int256(amount),
            sqrtPriceLimitX96: tokenIsCurrency0 ? TickMath.MAX_SQRT_PRICE - 1 : TickMath.MIN_SQRT_PRICE + 1
        });
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        uint256 quoteBefore = nativeInput ? address(this).balance : IERC20(quoteToken).balanceOf(address(this));
        if (nativeInput) {
            IFamilyV4Router(router).swap{value: amount}(key, params, "", minTokensOut, block.timestamp);
        } else {
            IERC20(quoteToken).approve(router, amount);
            IFamilyV4Router(router).swap(key, params, "", minTokensOut, block.timestamp);
        }
        uint256 received = IERC20(token).balanceOf(address(this)) - balanceBefore;
        if (received > 0) {
            IERC20(token).transfer(creator, received);
        }
        uint256 quoteAfter = nativeInput ? address(this).balance : IERC20(quoteToken).balanceOf(address(this));
        uint256 refund = quoteAfter - (quoteBefore - amount);
        if (refund > 0) {
            if (nativeInput) {
                (bool ok,) = creator.call{value: refund}("");
                if (!ok) revert LaunchFailed();
            } else {
                require(IERC20(quoteToken).transfer(creator, refund), "refund failed");
            }
        }
    }

    /// @notice Register the launch with the hook using the caller's fee split or the default.
    function _registerLaunch(
        PoolKey memory key,
        address token,
        address creator,
        address familyVault,
        ILaunchMode.LaunchMode mode,
        FeeSplit calldata split,
        uint16 swapFeeBps,
        uint16 antiSnipeBps,
        uint16 buyTaxBps,
        uint16 sellTaxBps,
        uint256 virtualTokenReserve,
        uint256 virtualQuoteReserve,
        uint256 seedTokenAmount,
        uint256 seedQuoteAmount,
        uint128 liquidityDelta
    ) internal {
        FeeSplit memory s = split;
        if (s.creatorBps == 0 && s.familyBps == 0 && s.protocolBps == 0) {
            s = defaultFeeSplit;
        }

        ILaunchHook(launchHook).registerLaunch(
            token,
            key,
            mode,
            creator,
            familyVault,
            swapFeeBps,
            s,
            antiSnipeBps,
            buyTaxBps,
            sellTaxBps,
            protocolTreasury,
            virtualTokenReserve,
            virtualQuoteReserve,
            seedTokenAmount,
            seedQuoteAmount,
            liquidityDelta
        );
    }

    /// @notice Initialize the V4 pool through the pool manager.
    function _initializePool(PoolKey memory key, uint160 sqrtPriceX96) internal {
        IPoolManager(poolManager).initialize(key, sqrtPriceX96);
    }

    receive() external payable {
        if (msg.sender != router) revert NativeNotAllowed();
    }
}
