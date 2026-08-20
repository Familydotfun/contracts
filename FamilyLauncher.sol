// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title FamilyLauncher — direct Uniswap V3 launcher for FamilyToken.
/// @notice Mints 1B FamilyTokens, sends the user-chosen treasury (5-10%) to a FamilyVault,
///         and launches the remainder directly into a locked Uniswap V3 (1% fee) pool at a
///         fixed quote-token reserve (e.g. 16 ETH / 30,000 USDG). An anti-snipe wrapper taxes
///         early V3 buys/sells (99% -> 1% over 60s) while the underlying liquidity lives on Uniswap V3.
/// @dev Owner is expected to be a Safe multisig behind a TimelockController.

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

// Shared external interfaces used by the launcher.

interface IFamilyVault {
    function receiveEndowment(uint256 amount) external;
    function setHead(address newHead) external;
}

interface IFamilyVaultFactory {
    function createVault(
        address familyToken,
        address founder,
        address quoteToken
    ) external returns (address vault);
}

interface IFamilyLaunchPolicy {
    function launchFee() external view returns (uint256);
    function minTreasuryBps() external view returns (uint16);
    function maxTreasuryBps() external view returns (uint16);
    function requireValidTreasuryBps(uint16 treasuryBps) external view;
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256) external;
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 value) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
}

interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
    function createPool(address tokenA, address tokenB, uint24 fee) external returns (address pool);
}

interface IUniswapV3PoolMinimal {
    function initialize(uint160 sqrtPriceX96) external;
    function token0() external view returns (address);
    function token1() external view returns (address);
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );
}

interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);

    function transferFrom(address from, address to, uint256 tokenId) external;
}

interface ISwapRouter {
    // Robinhood Chain's SwapRouter02 omits the deadline field; match it so the
    // encoded calldata lines up with the deployed router.
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut);
}

interface IFamilyLpLocker {
    function lockPosition(
        address familyToken,
        uint256 tokenId,
        address token0,
        address token1,
        address familyVault,
        address feeRecipient
    ) external;
    function collectFees(address familyToken) external returns (uint256, uint256);
    function updateFeeRecipient(address familyToken, address newHead) external;
}

interface IFamilySuccession {
    function feesFrozen(address token) external view returns (bool);
    function onTokenLaunched(address token, address head) external;
    function noteHeadAction(address token) external;
}

interface IERC20 {
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function decimals() external view returns (uint8);
}

// ─── Shared custom errors (used by FamilyToken + FamilyLauncher) ───────────
error OnlyFactory();
error SupplyZero();
error InsufficientBalance();
error InsufficientAllowance();
error TransfersLocked();
error ZeroAddress();
error DexNotSet();
error RouterNotSet();
error LockerZero();
error TreasuryZero();
error ZeroPolicy();
error ZeroVaultFactory();
error ZeroToken();
error PriceZero();
error PriceOverflow();
error FeeTooHigh();
error ShareTooHigh();
error OnlySuccession();
error InvalidToken();
error ZeroAddr();
error SyncOk();
error NoHead();
error NameLength();
error SymbolLength();
error NameCharset();
error SymbolCharset();
error NoLaunchPolicy();
error NoVaultFactory();
error QuoteNotAllowed();
error LaunchFeeInsufficient();
error TokenMustBeBaba();
error EndowmentTransferFailed();
error NoTokensForLp();
error DevBuyZero();
error EthMismatch();
error MustSendEth();
error FeeExceedsPayment();
error DoNotSendEth();
error QuoteInZero();
error BuyZero();
error AmountZero();
error SwapZero();
error Slippage();
error QuoteTransferFailed();
error EthTransferFailed();
error TokenTransferFailed();
error TransferFailed();
error NoFees();
error SupplyFixed();
error PoolExistsUnsafe();
error NoQuoteToken();
error TouchesReserves();
error NotHead();
error FeesFrozen();
error NotInSuccession();
error NoVault();

/// @notice Fixed-supply ERC20-like token. Entire supply minted once to the factory.
///         No further minting. Transfers locked until enableTrading() at launch.
contract FamilyToken {
    string public name;
    string public symbol;
    uint8 public decimals = 18;
    uint256 public immutable totalSupply;
    address public factory;
    bool public tradingEnabled;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event TradingEnabled();

    modifier onlyFactory() {
        if (msg.sender != factory) revert OnlyFactory();
        _;
    }

    constructor(string memory _name, string memory _symbol, uint256 _totalSupply) {
        if (_totalSupply == 0) revert SupplyZero();
        name = _name;
        symbol = _symbol;
        factory = msg.sender;
        totalSupply = _totalSupply;
        balanceOf[msg.sender] = _totalSupply;
        emit Transfer(address(0), msg.sender, _totalSupply);
    }

    function enableTrading() external onlyFactory {
        tradingEnabled = true;
        emit TradingEnabled();
    }

    function _checkTransfer(address from, address to) internal view {
        if (tradingEnabled) return;
        if (from == address(0) || to == address(0)) return;
        if (from == factory || to == factory) return;
        revert TransfersLocked();
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _checkTransfer(msg.sender, to);
        if (balanceOf[msg.sender] < amount) revert InsufficientBalance();
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        _checkTransfer(from, to);
        if (balanceOf[from] < amount) revert InsufficientBalance();
        if (allowance[from][msg.sender] < amount) revert InsufficientAllowance();
        balanceOf[from] -= amount;
        allowance[from][msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

/// @notice Creates tokens and launches them directly into a locked Uniswap V3 pool.
/// @dev Trading fee wrapper tax is 1% base, 99% at launch decaying to 1% over 60s.
///      The underlying Uniswap V3 pool fee is a separate 1% that accrues to the LP NFT.
contract FamilyLauncher is Ownable2Step, ReentrancyGuard, Pausable {
    struct TokenInfo {
        address creator;
        address feeRecipient;
        address tokenAddress;
        bool liquidityMigrated;
        uint16 treasuryBps;
        bool feesToVault;
        address familyVault;
        uint256 treasuryTokens;
        /// @notice Quote token for the V3 pool (WETH, USDG, etc.)
        address quoteToken;
        /// @notice Uniswap V3 pool after launch
        address dexPool;
        /// @notice V3 position NFT id held by lpLocker
        uint256 positionTokenId;
        /// @notice LP unlock timestamp (~10y after launch)
        uint64 lpUnlockTime;
    }

    mapping(address => TokenInfo) public tokens;
    /// @notice Accrued creator fee (wei) per token — claimable by feeRecipient.
    mapping(address => uint256) public creatorFees;

    /// @notice Uniswap V3 SwapRouter (in-app swaps + dev buy at launch)
    address public swapRouter;
    /// @notice Uniswap V3 NonfungiblePositionManager
    address public positionManager;
    /// @notice Uniswap V3 factory
    address public uniswapFactory;
    address public WETH;
    /// @notice Holds LP NFTs for 10 years
    address public lpLocker;

    /// @notice V3 fee tier = 1% (hundredths of a bip)
    uint24 public constant POOL_FEE = 10000;
    int24 public constant MIN_TICK = -887200;
    int24 public constant MAX_TICK = 887200;
    /// @notice Tick spacing for the 1% fee tier.
    int24 public constant TICK_SPACING = 200;

    uint256 public TRADE_FEE_BPS;
    /// @notice Share of the wrapper tax that goes to the creator (7000 = 70%).
    uint256 public CREATOR_FEE_SHARE_BPS;
    uint256 public constant BPS_DENOMINATOR = 10000;
    /// @notice Share of the platform fee that funds Family Land rewards (2000 = 20%).
    uint256 public constant LAND_REWARD_SHARE_BPS = 2000;
    /// @notice Accrued platform fee (wei) — only claimable to `platformFeeRecipient`.
    uint256 public totalFee;
    /// @notice Platform treasury multisig — set once at deploy, cannot be changed.
    address public immutable platformFeeRecipient;
    /// @notice Family Land rewards contract that receives a share of ETH platform fees.
    address public familyPlotRewards;

    /// @notice Fixed total supply: always 1B, 18 decimals.
    uint256 public constant DEFAULT_TOTAL_SUPPLY = 1_000_000_000 ether;
    /// @notice Target quote-token reserve for the starting V3 price, per quote token.
    ///         e.g. 16 ETH for WETH, 30_000 USDG for USDG. Set by owner after deploy.
    /// @notice Hard cap on wrapper fee (500 = 5%) — prevents owner fee-rug.
    uint256 public constant MAX_TRADE_FEE_BPS = 500;
    /// @notice Anti-snipe fee: 99% at launch, decaying linearly to the base fee
    ///         over SNIPE_DECAY_SECONDS. Hardcoded — NOT owner-adjustable.
    uint256 public constant SNIPE_FEE_BPS = 9900;
    uint256 public constant SNIPE_DECAY_SECONDS = 60;
    /// @notice Launch timestamp per token — drives the anti-snipe fee decay.
    mapping(address => uint64) public launchedAt;
    /// @notice Optional team wallets (max 2) set at launch — buy-only snipe exemption.
    /// @dev Creator is always exempt on buys. Sells always use the normal fee schedule.
    mapping(address => address) public snipeExempt1;
    mapping(address => address) public snipeExempt2;

    /// @notice External succession module (policy + inactive period live there).
    address public successionModule;
    /// @notice Launch fee + treasury bounds (swappable).
    address public launchPolicy;
    /// @notice Deploys FamilyVault per family (swappable implementation).
    address public vaultFactory;

    /// @notice Σ creatorFees across all tokens (ETH-denominated only).
    uint256 public totalCreatorFees;

    /// @notice Allowed quote tokens for new V3 pools.
    mapping(address => bool) public allowedQuoteTokens;
    /// @notice Target reserve amount per quote token (raw units) used to set the launch price.
    mapping(address => uint256) public targetReserve;
    /// @notice Accrued platform fees per non-ETH quote token.
    mapping(address => uint256) public platformFeeByToken;

    /// @notice token => endowment amount transferred to vault but not yet settled.
    mapping(address => uint256) public pendingEndowment;
    /// @notice token => a downstream head sync (locker and/or vault) failed.
    mapping(address => bool) public headSyncPending;

    event TokenLaunched(
        address indexed token,
        string name,
        string symbol,
        address indexed creator,
        uint256 totalSupply
    );
    event FamilyVaultCreated(
        address indexed token,
        address indexed vault,
        uint16 treasuryBps,
        uint256 treasuryTokens,
        bool feesToVault
    );
    event LaunchedV3(
        address indexed token,
        address indexed pool,
        uint256 positionTokenId,
        uint64 unlockTime,
        uint256 amount0,
        uint256 amount1
    );
    event DexPoolReserved(address indexed token, address indexed pool, uint160 sqrtPriceX96);
    event LaunchDust(address indexed token, uint256 leftoverTokens, uint256 leftoverWeth);
    event Buy(address indexed token, address indexed buyer, uint256 ethIn, uint256 tokensOut);
    event Sell(address indexed token, address indexed seller, uint256 tokensIn, uint256 ethOut);
    event ClaimedFee(uint256 amount);
    event ClaimedPlatformFee(address indexed quoteToken, uint256 amount);
    event ClaimedCreatorFee(address indexed token, address indexed recipient, uint256 amount);
    event QuoteTokenUpdated(address indexed token, bool allowed);
    event TargetReserveUpdated(address indexed token, uint256 amount);
    event FeeSplit(address indexed token, uint256 platformShare, uint256 creatorShare);
    /// @notice Vault refused an ETH fee payout; amount accrued to creatorFees instead.
    event VaultPayoutFailed(address indexed token, address indexed vault, uint256 amount);
    /// @notice A downstream head sync (locker and/or vault) reverted; call resyncHead().
    event HeadSyncFailed(address indexed token, address indexed target);
    event SnipeExemptSet(
        address indexed token,
        address exempt1,
        address exempt2
    );
    event SuccessionModuleUpdated(address indexed module);
    event LaunchPolicyUpdated(address indexed policy);
    event VaultFactoryUpdated(address factory_);
    event LpLockerUpdated(address indexed locker);
    event DexInfraUpdated(address positionManager, address swapRouter, address factoryV3);
    event Swept(address token, address indexed to, uint256 amount);
    event FeeRateUpdated(uint256 value);
    event CreatorFeeShareUpdated(uint256 value);
    event FamilyPlotRewardsUpdated(address indexed rewards);

    /// @param _positionManager Uniswap V3 NonfungiblePositionManager (or mock)
    /// @param _swapRouter Uniswap V3 SwapRouter (or mock)
    /// @param _factoryV3 Uniswap V3 factory (or mock)
    /// @param _weth WETH9
    /// @param _lpLocker FamilyLpLocker
    /// @param _platformFeeRecipient Immutable platform treasury
    constructor(
        address _positionManager,
        address _swapRouter,
        address _factoryV3,
        address _weth,
        address _lpLocker,
        address _platformFeeRecipient
    ) Ownable(msg.sender) {
                if (!(_positionManager != address(0) && _swapRouter != address(0))) revert DexNotSet();
                if (!(_factoryV3 != address(0) && _weth != address(0))) revert DexNotSet();
                if (!(_lpLocker != address(0))) revert LockerZero();
                if (!(_platformFeeRecipient != address(0))) revert TreasuryZero();
        positionManager = _positionManager;
        swapRouter = _swapRouter;
        uniswapFactory = _factoryV3;
        WETH = _weth;
        lpLocker = _lpLocker;
        platformFeeRecipient = _platformFeeRecipient;

        // WETH is always allowed as a quote token.
        allowedQuoteTokens[_weth] = true;

        TRADE_FEE_BPS = 100; // 1% base
        CREATOR_FEE_SHARE_BPS = 7000; // 70% creator, 30% platform
    }

    // ─── Admin ───────────────────────────────────────────────────────────────

    function setDexInfra(
        address _positionManager,
        address _swapRouter,
        address _factoryV3,
        address _weth
    ) external onlyOwner {
        if (_positionManager != address(0)) positionManager = _positionManager;
        if (_swapRouter != address(0)) swapRouter = _swapRouter;
        if (_factoryV3 != address(0)) uniswapFactory = _factoryV3;
        if (_weth != address(0)) WETH = _weth;
        emit DexInfraUpdated(positionManager, swapRouter, uniswapFactory);
    }

    function setLpLocker(address _lpLocker) external onlyOwner {
                if (!(_lpLocker != address(0))) revert LockerZero();
        lpLocker = _lpLocker;
        emit LpLockerUpdated(_lpLocker);
    }

    function setSuccessionModule(address module) external onlyOwner {
        successionModule = module;
        emit SuccessionModuleUpdated(module);
    }

    function setLaunchPolicy(address policy) external onlyOwner {
                if (!(policy != address(0))) revert ZeroPolicy();
        launchPolicy = policy;
        emit LaunchPolicyUpdated(policy);
    }

    function setVaultFactory(address factory_) external onlyOwner {
                if (!(factory_ != address(0))) revert ZeroVaultFactory();
        vaultFactory = factory_;
        emit VaultFactoryUpdated(factory_);
    }

    /// @notice Add or remove an allowed quote token. Only allowed tokens can be used in launchFamily.
    function setAllowedQuoteToken(address token, bool allowed) external onlyOwner {
                if (!(token != address(0))) revert ZeroToken();
        allowedQuoteTokens[token] = allowed;
        emit QuoteTokenUpdated(token, allowed);
    }

    /// @notice Set the target reserve for a quote token. This determines the starting V3 price.
    /// @param token Quote token address.
    /// @param amount Target reserve in raw quote units (e.g. 16 ether for WETH, 30000 ether for USDG).
    function setTargetReserve(address token, uint256 amount) external onlyOwner {
                if (!(token != address(0))) revert ZeroToken();
                if (!(amount > 0)) revert PriceZero();
        targetReserve[token] = amount;
        emit TargetReserveUpdated(token, amount);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function updateFeeRate(uint256 value) external onlyOwner {
                if (!(value <= MAX_TRADE_FEE_BPS)) revert FeeTooHigh();
        TRADE_FEE_BPS = value;
        emit FeeRateUpdated(value);
    }

    function updateCreatorFeeShare(uint256 value) external onlyOwner {
                if (!(value <= BPS_DENOMINATOR)) revert ShareTooHigh();
        CREATOR_FEE_SHARE_BPS = value;
        emit CreatorFeeShareUpdated(value);
    }

    function setFamilyPlotRewards(address rewards) external onlyOwner {
        familyPlotRewards = rewards;
        emit FamilyPlotRewardsUpdated(rewards);
    }

    // ─── Views ───────────────────────────────────────────────────────────────

    function dexPool(address token) external view returns (address) {
        return tokens[token].dexPool;
    }

    function positionId(address token) external view returns (uint256) {
        return tokens[token].positionTokenId;
    }

    function lpUnlockTime(address token) external view returns (uint64) {
        return tokens[token].lpUnlockTime;
    }

    function headOf(address token) external view returns (address) {
        return tokens[token].feeRecipient;
    }

    function quoteTokenOf(address token) external view returns (address) {
        return tokens[token].quoteToken;
    }

    function feesFrozen(address token) public view returns (bool) {
        if (successionModule == address(0)) return false;
        return IFamilySuccession(successionModule).feesFrozen(token);
    }

    /// @notice Collect Uniswap V3 fees and split 40% vault / 30% protocol / 30% creator.
    function collectDexFees(address token) external returns (uint256, uint256) {
        return IFamilyLpLocker(lpLocker).collectFees(token);
    }

    /// @notice ABI-compat view — launch fee lives on launchPolicy.
    function LAUNCH_FEE() external view returns (uint256) {
        if (launchPolicy == address(0)) return 0;
        return IFamilyLaunchPolicy(launchPolicy).launchFee();
    }

    // ─── Succession head wiring ──────────────────────────────────────────────

    function applySuccessionHead(address token, address newHead) external {
                if (!(msg.sender == successionModule)) revert OnlySuccession();
                if (!(tokens[token].tokenAddress != address(0))) revert InvalidToken();
                if (!(newHead != address(0))) revert ZeroAddr();
        tokens[token].feeRecipient = newHead;
        if (lpLocker != address(0) && tokens[token].liquidityMigrated) {
            IFamilyLpLocker(lpLocker).updateFeeRecipient(token, newHead);
        }
        _syncVaultHead(token, newHead);
    }

    function _syncVaultHead(address token, address newHead) internal {
        address vault = tokens[token].familyVault;
        if (vault == address(0)) {
            headSyncPending[token] = false;
            return;
        }
        try IFamilyVault(vault).setHead(newHead) {
            headSyncPending[token] = false;
        } catch {
            headSyncPending[token] = true;
            emit HeadSyncFailed(token, vault);
        }
    }

    function resyncHead(address token) external nonReentrant {
                if (!(headSyncPending[token])) revert SyncOk();
        address head = tokens[token].feeRecipient;
                if (!(head != address(0))) revert NoHead();
        _syncVaultHead(token, head);
    }

    // ─── Fee distribution ────────────────────────────────────────────────────

    function _payVaultOrAccrue(
        address token,
        address vault,
        address feeToken,
        uint256 amount,
        bool isEthFee
    ) internal {
        bool ok;
        if (isEthFee) {
            (ok, ) = vault.call{value: amount}("");
        } else {
            ok = IERC20(feeToken).transfer(vault, amount);
        }
        if (!ok) {
            creatorFees[token] += amount;
            if (isEthFee) totalCreatorFees += amount;
            emit VaultPayoutFailed(token, vault, amount);
        }
    }

    function _distributeFee(address token, address feeToken, uint256 fee) internal {
        if (fee == 0) return;
        uint256 creatorShare = (fee * CREATOR_FEE_SHARE_BPS) / BPS_DENOMINATOR;
        uint256 platformShare = fee - creatorShare;
        TokenInfo storage info = tokens[token];
        bool isEthFee = feeToken == WETH;
        if (creatorShare > 0) {
            bool inSuccession = feesFrozen(token);
            address vault = info.familyVault;
            if ((inSuccession || info.feesToVault) && vault != address(0)) {
                if (inSuccession) {
                    uint256 pending = creatorFees[token];
                    if (pending > 0) {
                        creatorFees[token] = 0;
                        if (isEthFee) totalCreatorFees -= pending;
                        creatorShare += pending;
                    }
                }
                _payVaultOrAccrue(token, vault, feeToken, creatorShare, isEthFee);
            } else {
                creatorFees[token] += creatorShare;
                if (isEthFee) totalCreatorFees += creatorShare;
            }
        }
        if (platformShare > 0) {
            if (isEthFee) {
                // Route a share of ETH platform fees to Family Land rewards.
                address rewards = familyPlotRewards;
                if (rewards != address(0)) {
                    uint256 rewardShare = (platformShare * LAND_REWARD_SHARE_BPS) / BPS_DENOMINATOR;
                    if (rewardShare > 0) {
                        platformShare -= rewardShare;
                        (bool ok, ) = payable(rewards).call{value: rewardShare}("");
                        if (!ok) {
                            // If rewards contract fails, fall back to platform treasury.
                            platformShare += rewardShare;
                        }
                    }
                }
                totalFee += platformShare;
            } else {
                platformFeeByToken[feeToken] += platformShare;
            }
        }
        emit FeeSplit(token, platformShare, creatorShare);
    }

    // ─── Launch ──────────────────────────────────────────────────────────────

    function _checkNameSymbol(string memory _name, string memory _symbol) internal pure {
        bytes memory n = bytes(_name);
        bytes memory s = bytes(_symbol);
                if (!(n.length > 0 && n.length <= 32)) revert NameLength();
                if (!(s.length > 0 && s.length <= 11)) revert SymbolLength();
        for (uint256 i = 0; i < n.length; i++) {
                        if (!(n[i] >= 0x20 && n[i] <= 0x7e)) revert NameCharset();
        }
        for (uint256 i = 0; i < s.length; i++) {
                        if (!(s[i] >= 0x20 && s[i] <= 0x7e)) revert SymbolCharset();
        }
    }

    /// @notice Launch a 1B FamilyToken directly into a locked Uniswap V3 pool.
    /// @param salt CREATE2 salt — FamilyToken address must start with 0xbaba.
    /// @param minTokensOut Slippage bound for the optional dev buy. Pass 0 to skip.
    /// @param snipeExemptA Optional team wallet: pays base fee on buys during snipe window.
    /// @param snipeExemptB Optional second team wallet.
    /// @param quoteToken Quote asset for the V3 pool (must be allowlisted).
    /// @param quoteIn Optional dev-buy amount in the quote token. For WETH this must match
    ///        msg.value minus the launch fee; for ERC20 quotes it is pulled from the caller.
    function launchFamily(
        string memory _name,
        string memory _symbol,
        address feeRecipient,
        uint256 totalSupply_,
        uint16 treasuryBps,
        bool feesToVault,
        bytes32 salt,
        uint256 minTokensOut,
        address snipeExemptA,
        address snipeExemptB,
        address quoteToken,
        uint256 quoteIn
    ) external payable nonReentrant whenNotPaused {
                if (!(launchPolicy != address(0))) revert NoLaunchPolicy();
                if (!(vaultFactory != address(0))) revert NoVaultFactory();
                if (!(uniswapFactory != address(0) && WETH != address(0))) revert DexNotSet();
                if (!(positionManager != address(0) && swapRouter != address(0))) revert RouterNotSet();
                if (!(allowedQuoteTokens[quoteToken])) revert QuoteNotAllowed();
        _checkNameSymbol(_name, _symbol);
                if (!(
            totalSupply_ == 0 || totalSupply_ == DEFAULT_TOTAL_SUPPLY)) revert SupplyFixed();
        IFamilyLaunchPolicy(launchPolicy).requireValidTreasuryBps(treasuryBps);
        uint256 fee = IFamilyLaunchPolicy(launchPolicy).launchFee();
                if (!(msg.value >= fee)) revert LaunchFeeInsufficient();
        uint256 supply = DEFAULT_TOTAL_SUPPLY;
        uint256 treasuryTokens = (supply * uint256(treasuryBps)) / BPS_DENOMINATOR;

        totalFee += fee;

        // Validate launch fee + optional dev-buy value for the selected quote pair.
        uint256 buyValue;
        if (quoteToken == WETH) {
            if (!(msg.value == fee + quoteIn)) revert EthMismatch();
            buyValue = quoteIn;
        } else {
            if (!(msg.value == fee)) revert EthMismatch();
            buyValue = quoteIn;
        }

        FamilyToken token = new FamilyToken{salt: salt}(_name, _symbol, supply);
        address tokenAddr = address(token);
                if (!(_isBabaAddress(tokenAddr))) revert TokenMustBeBaba();

        address vault = IFamilyVaultFactory(vaultFactory).createVault(
            tokenAddr,
            msg.sender,
            quoteToken
        );

        // Transfer treasury to vault and notify it.
        if (treasuryTokens > 0 && vault != address(0)) {
                        if (!(token.transfer(vault, treasuryTokens))) revert EndowmentTransferFailed();
            try IFamilyVault(vault).receiveEndowment(treasuryTokens) {
                emit EndowmentSettled(tokenAddr, vault, treasuryTokens);
            } catch {
                pendingEndowment[tokenAddr] = treasuryTokens;
                emit EndowmentPending(tokenAddr, vault, treasuryTokens);
            }
        }

        // Enable trading immediately.
        token.enableTrading();

        // Create the canonical V3 pool at the quote-token target reserve price and add
        // the remaining tokens as single-sided liquidity.
        (address pool, uint256 positionTokenId, , ) = _launchV3Liquidity(
            tokenAddr,
            quoteToken,
            vault,
            feeRecipient == address(0) ? msg.sender : feeRecipient
        );

        TokenInfo storage info = tokens[tokenAddr];
        info.creator = msg.sender;
        info.feeRecipient = feeRecipient == address(0) ? msg.sender : feeRecipient;
        info.tokenAddress = tokenAddr;
        info.liquidityMigrated = true;
        info.treasuryBps = treasuryBps;
        info.feesToVault = feesToVault;
        info.familyVault = vault;
        info.treasuryTokens = treasuryTokens;
        info.quoteToken = quoteToken;
        info.dexPool = pool;
        info.positionTokenId = positionTokenId;
        info.lpUnlockTime = uint64(block.timestamp + 3650 days);
        launchedAt[tokenAddr] = uint64(block.timestamp);

        if (snipeExemptA != address(0) && snipeExemptA != msg.sender) {
            snipeExempt1[tokenAddr] = snipeExemptA;
        }
        if (
            snipeExemptB != address(0) &&
            snipeExemptB != msg.sender &&
            snipeExemptB != snipeExemptA
        ) {
            snipeExempt2[tokenAddr] = snipeExemptB;
        }
        emit SnipeExemptSet(tokenAddr, snipeExempt1[tokenAddr], snipeExempt2[tokenAddr]);

        // Optional dev buy against the new V3 pool.
        if (buyValue > 0) {
            uint256 tokensOut = _devBuy(tokenAddr, quoteToken, buyValue, minTokensOut);
            emit Buy(tokenAddr, msg.sender, buyValue, tokensOut);
        }

        if (successionModule != address(0)) {
            IFamilySuccession(successionModule).onTokenLaunched(
                tokenAddr,
                info.feeRecipient
            );
        }

        emit TokenLaunched(tokenAddr, _name, _symbol, msg.sender, supply);
        emit FamilyVaultCreated(tokenAddr, vault, treasuryBps, treasuryTokens, feesToVault);
    }

    event EndowmentSettled(address indexed token, address indexed vault, uint256 amount);
    event EndowmentPending(address indexed token, address indexed vault, uint256 amount);

    /// @notice Retry settling an endowment that the vault initially refused.
    function settleEndowment(address tokenAddr) external nonReentrant {
        uint256 amount = pendingEndowment[tokenAddr];
        if (!(amount > 0)) revert AmountZero();
        address vault = tokens[tokenAddr].familyVault;
        if (!(vault != address(0))) revert NoVault();
        IFamilyVault(vault).receiveEndowment(amount);
        pendingEndowment[tokenAddr] = 0;
        emit EndowmentSettled(tokenAddr, vault, amount);
    }

    /// @dev Create or reuse the canonical V3 pool, verify/start the target price,
    ///      add single-sided token liquidity, and lock the LP NFT.
    function _launchV3Liquidity(
        address familyToken,
        address quoteToken,
        address familyVault,
        address feeRecipient
    )
        internal
        returns (
            address pool,
            uint256 positionTokenId,
            uint256 amount0,
            uint256 amount1
        )
    {
        uint160 sqrtPriceX96 = _startingSqrtPriceX96(familyToken, quoteToken);

        pool = IUniswapV3Factory(uniswapFactory).getPool(
            familyToken,
            quoteToken,
            POOL_FEE
        );
        if (pool == address(0)) {
            // Normal path: create and initialize the canonical pool.
            pool = IUniswapV3Factory(uniswapFactory).createPool(
                familyToken,
                quoteToken,
                POOL_FEE
            );
            IUniswapV3PoolMinimal(pool).initialize(sqrtPriceX96);
        } else {
            // Front-run recovery path: pool already exists. Only accept it if the
            // price matches the target $30k market cap, preventing price manipulation.
            (uint160 existingSqrtPriceX96, , , , , , ) = IUniswapV3PoolMinimal(pool)
                .slot0();
            if (existingSqrtPriceX96 != sqrtPriceX96) revert PoolExistsUnsafe();
        }
        emit DexPoolReserved(familyToken, pool, sqrtPriceX96);

        // Read the initialized tick and round to a usable boundary so the position
        // can be single-sided (token-only).
        (, int24 tick, , , , , ) = IUniswapV3PoolMinimal(pool).slot0();
        int24 boundTick;
        bool familyIsToken0 = familyToken < quoteToken;
        if (familyIsToken0) {
            boundTick = _nextUsableTick(tick);
        } else {
            boundTick = _prevUsableTick(tick);
        }

        uint256 tokenBalance = IERC20(familyToken).balanceOf(address(this));
                if (!(tokenBalance > 0)) revert NoTokensForLp();

        (address token0, address token1) = familyIsToken0
            ? (familyToken, quoteToken)
            : (quoteToken, familyToken);

        INonfungiblePositionManager.MintParams memory params = INonfungiblePositionManager
            .MintParams({
                token0: token0,
                token1: token1,
                fee: POOL_FEE,
                tickLower: familyIsToken0 ? boundTick : MIN_TICK,
                tickUpper: familyIsToken0 ? MAX_TICK : boundTick,
                amount0Desired: familyIsToken0 ? tokenBalance : 0,
                amount1Desired: familyIsToken0 ? 0 : tokenBalance,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp + 300
            });

        IERC20(familyToken).approve(positionManager, tokenBalance);
        (positionTokenId, , amount0, amount1) = INonfungiblePositionManager(
            positionManager
        ).mint(params);

        INonfungiblePositionManager(positionManager).transferFrom(
            address(this),
            lpLocker,
            positionTokenId
        );
        IFamilyLpLocker(lpLocker).lockPosition(
            familyToken,
            positionTokenId,
            token0,
            token1,
            familyVault,
            feeRecipient
        );

        uint256 leftoverTokens = IERC20(familyToken).balanceOf(address(this));
        uint256 leftoverQuote = IERC20(quoteToken).balanceOf(address(this));
        if (leftoverTokens > 0 || leftoverQuote > 0) {
            emit LaunchDust(familyToken, leftoverTokens, leftoverQuote);
        }

        emit LaunchedV3(
            familyToken,
            pool,
            positionTokenId,
            uint64(block.timestamp + 3650 days),
            amount0,
            amount1
        );

        return (pool, positionTokenId, amount0, amount1);
    }

    /// @notice True if address starts with 0xbaba (Familycoin brand id).
    function _isBabaAddress(address a) internal pure returns (bool) {
        return (uint160(a) >> 144) == 0xbaba;
    }

    /// @notice Predict CREATE2 FamilyToken address for a salt + constructor args.
    function predictTokenAddress(
        bytes32 salt,
        string memory _name,
        string memory _symbol,
        uint256 totalSupply_
    ) external view returns (address predicted) {
        uint256 supply = totalSupply_ == 0 ? DEFAULT_TOTAL_SUPPLY : totalSupply_;
        bytes memory initCode = abi.encodePacked(
            type(FamilyToken).creationCode,
            abi.encode(_name, _symbol, supply)
        );
        predicted = address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(
                            bytes1(0xff),
                            address(this),
                            salt,
                            keccak256(initCode)
                        )
                    )
                )
            )
        );
    }

    /// @dev Starting sqrtPriceX96 from the quote token's target reserve.
    ///      The launch price is set so the full 1B supply is valued at the target reserve.
    function _startingSqrtPriceX96(address familyToken, address quoteToken)
        internal
        view
        returns (uint160)
    {
        uint256 reserve = targetReserve[quoteToken];
                if (!(reserve > 0)) revert PriceZero();

        // Quote-token raw units per family-token raw unit.
        uint256 priceQuotePerUnit = Math.mulDiv(reserve, 1e18, DEFAULT_TOTAL_SUPPLY);
                if (!(priceQuotePerUnit > 0)) revert PriceZero();

        bool familyIsToken0 = familyToken < quoteToken;
        uint256 ratioX192;
        if (familyIsToken0) {
            // token1/token0 = Quote/FamilyToken = priceQuotePerUnit
            ratioX192 = Math.mulDiv(priceQuotePerUnit, uint256(1) << 192, 1e18);
        } else {
            // token1/token0 = FamilyToken/Quote = 1 / priceQuotePerUnit
            ratioX192 = Math.mulDiv(1e18, uint256(1) << 192, priceQuotePerUnit);
        }
        uint256 root = Math.sqrt(ratioX192);
                if (!(root > 0)) revert PriceZero();
                if (!(root <= type(uint160).max)) revert PriceOverflow();
        return uint160(root);
    }

    function _nextUsableTick(int24 tick) internal pure returns (int24) {
        int24 rem = tick % TICK_SPACING;
        if (rem == 0) return tick;
        if (tick >= 0) {
            return tick + (TICK_SPACING - rem);
        } else {
            return tick - rem;
        }
    }

    function _prevUsableTick(int24 tick) internal pure returns (int24) {
        int24 rem = tick % TICK_SPACING;
        if (rem == 0) return tick;
        if (tick >= 0) {
            return tick - rem;
        } else {
            return tick - (TICK_SPACING + rem);
        }
    }

    function _devBuy(
        address tokenAddr,
        address quoteToken,
        uint256 quoteAmount,
        uint256 minTokensOut
    ) internal returns (uint256 tokensOut) {
        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter
            .ExactInputSingleParams({
                tokenIn: quoteToken,
                tokenOut: tokenAddr,
                fee: POOL_FEE,
                recipient: msg.sender,
                amountIn: quoteAmount,
                amountOutMinimum: minTokensOut,
                sqrtPriceLimitX96: 0
            });

        if (quoteToken == WETH) {
            // Native-ETH quote: send ETH with the router call. The router wraps
            // it to WETH and pays the pool, so we never touch aeWETH approvals.
            tokensOut = ISwapRouter(swapRouter).exactInputSingle{value: quoteAmount}(
                params
            );
        } else {
            // ERC-20 quote: pull the dev-buy amount from the creator and approve the router.
            if (!IERC20(quoteToken).transferFrom(msg.sender, address(this), quoteAmount))
                revert QuoteTransferFailed();
            IERC20(quoteToken).approve(swapRouter, quoteAmount);
            tokensOut = ISwapRouter(swapRouter).exactInputSingle{value: 0}(params);
        }
                if (!(tokensOut > 0)) revert DevBuyZero();
    }

    // ─── Trading wrapper (anti-snipe tax) ────────────────────────────────────

    /// @notice Buy tokens through the Uniswap V3 pool with an anti-snipe tax.
    /// @param quoteIn Amount of quote token to spend (ETH value must match for WETH quote).
    /// @param minTokensOut Minimum tokens received after the wrapper tax + Uniswap fee.
    function buyToken(
        address tokenAddr,
        uint256 quoteIn,
        uint256 minTokensOut
    ) external payable nonReentrant whenNotPaused {
        TokenInfo storage info = tokens[tokenAddr];
                if (!(info.tokenAddress != address(0))) revert InvalidToken();
        address quoteToken = info.quoteToken;
                if (!(quoteToken != address(0))) revert NoQuoteToken();

        uint256 tokensOut;
        if (quoteToken == WETH) {
                        if (!(msg.value == quoteIn)) revert EthMismatch();
                        if (!(msg.value > 0)) revert MustSendEth();

            uint256 fee = (msg.value * _effectiveFeeBps(tokenAddr, msg.sender, true)) /
                BPS_DENOMINATOR;
            uint256 netEth = msg.value - fee;
                        if (!(netEth > 0)) revert FeeExceedsPayment();

            _distributeFee(tokenAddr, WETH, fee);
            tokensOut = _devBuy(tokenAddr, WETH, netEth, minTokensOut);
            emit Buy(tokenAddr, msg.sender, msg.value, tokensOut);
        } else {
                        if (!(msg.value == 0)) revert DoNotSendEth();
                        if (!(quoteIn > 0)) revert QuoteInZero();

            uint256 fee = (quoteIn * _effectiveFeeBps(tokenAddr, msg.sender, true)) /
                BPS_DENOMINATOR;
            uint256 netQuote = quoteIn - fee;
                        if (!(netQuote > 0)) revert FeeExceedsPayment();

                        if (!(
                IERC20(quoteToken).transferFrom(msg.sender, address(this), quoteIn))) revert QuoteTransferFailed();
            _distributeFee(tokenAddr, quoteToken, fee);

            IERC20(quoteToken).approve(swapRouter, netQuote);
            ISwapRouter.ExactInputSingleParams memory params = ISwapRouter
                .ExactInputSingleParams({
                    tokenIn: quoteToken,
                    tokenOut: tokenAddr,
                    fee: POOL_FEE,
                    recipient: msg.sender,
                    amountIn: netQuote,
                    amountOutMinimum: minTokensOut,
                    sqrtPriceLimitX96: 0
                });
            tokensOut = ISwapRouter(swapRouter).exactInputSingle{value: 0}(params);
                        if (!(tokensOut > 0)) revert BuyZero();
            emit Buy(tokenAddr, msg.sender, quoteIn, tokensOut);
        }
    }


    /// @notice Sell tokens through the Uniswap V3 pool with an anti-snipe tax.
    /// @param tokenAmount Tokens to sell.
    /// @param minQuoteOut Minimum quote token received after the wrapper tax + Uniswap fee.
    function sellToken(
        address tokenAddr,
        uint256 tokenAmount,
        uint256 minQuoteOut
    ) external nonReentrant whenNotPaused {
        TokenInfo storage info = tokens[tokenAddr];
                if (!(info.tokenAddress != address(0))) revert InvalidToken();
                if (!(tokenAmount > 0)) revert AmountZero();
        address quoteToken = info.quoteToken;
                if (!(quoteToken != address(0))) revert NoQuoteToken();

                if (!(
            IERC20(tokenAddr).transferFrom(msg.sender, address(this), tokenAmount))) revert TransferFailed();
        IERC20(tokenAddr).approve(swapRouter, tokenAmount);

        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter
            .ExactInputSingleParams({
                tokenIn: tokenAddr,
                tokenOut: quoteToken,
                fee: POOL_FEE,
                recipient: address(this),
                amountIn: tokenAmount,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            });

        uint256 quoteOut = ISwapRouter(swapRouter).exactInputSingle{value: 0}(params);
                if (!(quoteOut > 0)) revert SwapZero();

        // For native-ETH quote, unwrap the entire swap output immediately. Wrapper fees
        // are accounted as ETH (totalFee / creatorFees), so the contract must hold ETH
        // matching those accruals; otherwise claimFee() reverts with insufficient ETH.
        if (quoteToken == WETH) {
            IWETH(WETH).withdraw(quoteOut);
        }

        uint256 fee = (quoteOut * _effectiveFeeBps(tokenAddr, msg.sender, false)) /
            BPS_DENOMINATOR;
        uint256 netQuote = quoteOut - fee;
                if (!(netQuote >= minQuoteOut)) revert Slippage();

        _distributeFee(tokenAddr, quoteToken, fee);

        if (quoteToken == WETH) {
            _safeTransferETH(msg.sender, netQuote);
        } else {
                        if (!(IERC20(quoteToken).transfer(msg.sender, netQuote))) revert QuoteTransferFailed();
        }

        emit Sell(tokenAddr, msg.sender, tokenAmount, netQuote);
    }

    /// @notice True if account pays base fee (not snipe tax) on buys for this family.
    function isSnipeExemptBuy(address token, address account)
        external
        view
        returns (bool)
    {
        return _isSnipeExemptBuy(token, account);
    }

    function _isSnipeExemptBuy(address token, address account)
        internal
        view
        returns (bool)
    {
        if (account == address(0)) return false;
        TokenInfo storage info = tokens[token];
        if (info.tokenAddress == address(0)) return false;
        if (account == info.creator) return true;
        if (account == snipeExempt1[token]) return true;
        if (account == snipeExempt2[token]) return true;
        return false;
    }

    function _effectiveFeeBps(address token, address trader, bool isBuy)
        internal
        view
        returns (uint256)
    {
        if (isBuy && _isSnipeExemptBuy(token, trader)) {
            return TRADE_FEE_BPS;
        }
        uint64 launched = launchedAt[token];
        if (launched == 0) return TRADE_FEE_BPS;
        uint256 elapsed = block.timestamp - launched;
        if (elapsed >= SNIPE_DECAY_SECONDS) return TRADE_FEE_BPS;
        uint256 bonus = ((SNIPE_FEE_BPS - TRADE_FEE_BPS) *
            (SNIPE_DECAY_SECONDS - elapsed)) / SNIPE_DECAY_SECONDS;
        return TRADE_FEE_BPS + bonus;
    }

    // ─── Claims / recovery ───────────────────────────────────────────────────

    function _safeTransferETH(address to, uint256 amount) internal {
        (bool ok, ) = to.call{value: amount}("");
                if (!(ok)) revert EthTransferFailed();
    }

    function _safeTransferToken(address token, address to, uint256 amount) internal {
        if (token == WETH) {
            _safeTransferETH(to, amount);
        } else {
                        if (!(IERC20(token).transfer(to, amount))) revert TokenTransferFailed();
        }
    }

    /// @notice Push accrued ETH platform fees to the immutable treasury.
    function claimFee() external nonReentrant {
        address to = platformFeeRecipient;
        uint256 feeAmount = totalFee;
                if (!(feeAmount > 0)) revert NoFees();
        totalFee = 0;
        _safeTransferETH(to, feeAmount);
        emit ClaimedFee(feeAmount);
    }

    /// @notice Push accrued non-ETH platform fees for a specific quote token to the treasury.
    function claimPlatformFee(address quoteToken) external nonReentrant {
        uint256 feeAmount = platformFeeByToken[quoteToken];
                if (!(feeAmount > 0)) revert NoFees();
        platformFeeByToken[quoteToken] = 0;
                if (!(IERC20(quoteToken).transfer(platformFeeRecipient, feeAmount))) revert TokenTransferFailed();
        emit ClaimedPlatformFee(quoteToken, feeAmount);
    }

    /// @notice Current head claims accrued creator share.
    function claimCreatorFees(address tokenAddr) external nonReentrant {
        TokenInfo storage info = tokens[tokenAddr];
                if (!(info.tokenAddress != address(0))) revert InvalidToken();
                if (!(!feesFrozen(tokenAddr))) revert FeesFrozen();
        address recipient = info.feeRecipient;
                if (!(msg.sender == recipient)) revert NotHead();

        uint256 amount = creatorFees[tokenAddr];
                if (!(amount > 0)) revert NoFees();
        creatorFees[tokenAddr] = 0;
        if (info.quoteToken == WETH) totalCreatorFees -= amount;

        if (successionModule != address(0)) {
            IFamilySuccession(successionModule).noteHeadAction(tokenAddr);
        }

        _safeTransferToken(info.quoteToken, recipient, amount);
        emit ClaimedCreatorFee(tokenAddr, recipient, amount);
    }

    /// @notice Flush pending creator fees into the FamilyVault during succession.
    function flushCreatorFeesToVault(address tokenAddr) external nonReentrant {
                if (!(feesFrozen(tokenAddr))) revert NotInSuccession();
        TokenInfo storage info = tokens[tokenAddr];
                if (!(info.tokenAddress != address(0))) revert InvalidToken();
        address vault = info.familyVault;
                if (!(vault != address(0))) revert NoVault();
        uint256 amount = creatorFees[tokenAddr];
                if (!(amount > 0)) revert NoFees();
        creatorFees[tokenAddr] = 0;
        if (info.quoteToken == WETH) totalCreatorFees -= amount;
        _safeTransferToken(info.quoteToken, vault, amount);
        emit ClaimedCreatorFee(tokenAddr, vault, amount);
    }

    /// @notice ETH that must never leave the contract: platform accrual + creator accruals.
    function lockedEth() public view returns (uint256) {
        return totalFee + totalCreatorFees;
    }

    function sweepableEth() external view returns (uint256) {
        uint256 locked_ = lockedEth();
        uint256 bal = address(this).balance;
        return bal > locked_ ? bal - locked_ : 0;
    }

    /// @notice Sweep assets that are NOT backing accruals.
    /// @param token ERC20 address, or address(0) for native ETH.
    function sweepStuck(address token, address to, uint256 amount)
        external
        onlyOwner
        nonReentrant
    {
                if (!(to != address(0))) revert ZeroAddr();
                if (!(amount > 0)) revert AmountZero();
        if (token == address(0)) {
                        if (!(
                address(this).balance >= lockedEth() + amount)) revert TouchesReserves();
            _safeTransferETH(to, amount);
        } else {
            require(token != WETH, "sweep: weth reserve");
            require(platformFeeByToken[token] == 0, "sweep: fee reserve");
                        if (!(IERC20(token).transfer(to, amount))) revert TokenTransferFailed();
        }
        emit Swept(token, to, amount);
    }

    /// @notice Accept native ETH only from WETH9 (withdrawals). Direct donations are
    ///         rejected so they cannot be swept as "stuck" ETH.
    /// @dev Must stay cheap: WETH9 uses .transfer() with only 2300 gas.
    receive() external payable {
        require(msg.sender == WETH, "no donations");
    }
}
