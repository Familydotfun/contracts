// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title FamilyLauncher — direct Uniswap V3 launcher for FamilyToken.
/// @notice Mints 1B FamilyTokens, sends the user-chosen treasury (1-5%) to a FamilyVault,
///         and launches the remainder directly into a locked Uniswap V3 (1% fee) pool at a
///         $10,000 USD starting market cap. An anti-snipe wrapper taxes early V3 buys/sells
///         (99% -> 1% over 60s) while the underlying liquidity lives on Uniswap V3.
/// @dev Owner is expected to be a Safe multisig behind a TimelockController.

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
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
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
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
}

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
        require(msg.sender == factory, "Only factory");
        _;
    }

    constructor(string memory _name, string memory _symbol, uint256 _totalSupply) {
        require(_totalSupply > 0, "supply=0");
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
        revert("Transfers locked until launch");
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _checkTransfer(msg.sender, to);
        require(balanceOf[msg.sender] >= amount, "Insufficient balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        _checkTransfer(from, to);
        require(balanceOf[from] >= amount, "Insufficient balance");
        require(allowance[from][msg.sender] >= amount, "Insufficient allowance");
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
contract FamilyLauncher is Ownable, ReentrancyGuard, Pausable {
    struct TokenInfo {
        address creator;
        address feeRecipient;
        address tokenAddress;
        bool liquidityMigrated;
        uint16 treasuryBps;
        bool feesToVault;
        address familyVault;
        uint256 treasuryTokens;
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
    /// @notice Accrued platform fee (wei) — only claimable to `platformFeeRecipient`.
    uint256 public totalFee;
    /// @notice Platform treasury multisig — set once at deploy, cannot be changed.
    address public immutable platformFeeRecipient;
    /// @notice ETH/USD price used to target a $10k market cap, 18 decimals.
    uint256 public ethUsdPrice;

    /// @notice Fixed total supply: always 1B, 18 decimals.
    uint256 public constant DEFAULT_TOTAL_SUPPLY = 1_000_000_000 ether;
    /// @notice Target starting market cap in USD, 18 decimals.
    uint256 public constant TARGET_MC_USD = 10_000 * 1e18;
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

    /// @notice Σ creatorFees across all tokens.
    uint256 public totalCreatorFees;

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
    event V3Buy(address indexed token, address indexed buyer, uint256 ethIn, uint256 tokensOut);
    event V3Sell(address indexed token, address indexed seller, uint256 tokensIn, uint256 ethOut);
    event ClaimedFee(uint256 amount);
    event ClaimedCreatorFee(address indexed token, address indexed recipient, uint256 amount);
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
    event EthUsdPriceUpdated(uint256 price);
    event Swept(address token, address indexed to, uint256 amount);

    /// @param _positionManager Uniswap V3 NonfungiblePositionManager (or mock)
    /// @param _swapRouter Uniswap V3 SwapRouter (or mock)
    /// @param _factoryV3 Uniswap V3 factory (or mock)
    /// @param _weth WETH9
    /// @param _lpLocker FamilyLpLocker
    /// @param _platformFeeRecipient Immutable platform treasury
    /// @param _ethUsdPrice Initial ETH/USD price, 18 decimals
    constructor(
        address _positionManager,
        address _swapRouter,
        address _factoryV3,
        address _weth,
        address _lpLocker,
        address _platformFeeRecipient,
        uint256 _ethUsdPrice
    ) Ownable(msg.sender) {
        require(_positionManager != address(0) && _swapRouter != address(0), "dex=0");
        require(_factoryV3 != address(0) && _weth != address(0), "dex2=0");
        require(_lpLocker != address(0), "locker=0");
        require(_platformFeeRecipient != address(0), "treasury=0");
        require(_ethUsdPrice > 0, "ethUsdPrice=0");
        positionManager = _positionManager;
        swapRouter = _swapRouter;
        uniswapFactory = _factoryV3;
        WETH = _weth;
        lpLocker = _lpLocker;
        platformFeeRecipient = _platformFeeRecipient;
        ethUsdPrice = _ethUsdPrice;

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
        require(_lpLocker != address(0), "locker=0");
        lpLocker = _lpLocker;
        emit LpLockerUpdated(_lpLocker);
    }

    function setSuccessionModule(address module) external onlyOwner {
        successionModule = module;
        emit SuccessionModuleUpdated(module);
    }

    function setLaunchPolicy(address policy) external onlyOwner {
        require(policy != address(0), "zero policy");
        launchPolicy = policy;
        emit LaunchPolicyUpdated(policy);
    }

    function setVaultFactory(address factory_) external onlyOwner {
        require(factory_ != address(0), "zero vault factory");
        vaultFactory = factory_;
        emit VaultFactoryUpdated(factory_);
    }

    function updateEthUsdPrice(uint256 _ethUsdPrice) external onlyOwner {
        require(_ethUsdPrice > 0, "ethUsdPrice=0");
        ethUsdPrice = _ethUsdPrice;
        emit EthUsdPriceUpdated(_ethUsdPrice);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function updateFeeRate(uint256 value) external onlyOwner {
        require(value <= MAX_TRADE_FEE_BPS, "fee too high");
        TRADE_FEE_BPS = value;
    }

    function updateCreatorFeeShare(uint256 value) external onlyOwner {
        require(value <= BPS_DENOMINATOR, "share > 100%");
        CREATOR_FEE_SHARE_BPS = value;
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
        require(msg.sender == successionModule, "only succession");
        require(tokens[token].tokenAddress != address(0), "Invalid token");
        require(newHead != address(0), "zero addr");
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
        require(headSyncPending[token], "sync ok");
        address head = tokens[token].feeRecipient;
        require(head != address(0), "no head");
        _syncVaultHead(token, head);
    }

    // ─── Fee distribution ────────────────────────────────────────────────────

    function _payVaultOrAccrue(address token, address vault, uint256 amount) internal {
        (bool ok, ) = vault.call{value: amount}("");
        if (!ok) {
            creatorFees[token] += amount;
            totalCreatorFees += amount;
            emit VaultPayoutFailed(token, vault, amount);
        }
    }

    function _distributeFee(address token, uint256 fee) internal {
        if (fee == 0) return;
        uint256 creatorShare = (fee * CREATOR_FEE_SHARE_BPS) / BPS_DENOMINATOR;
        uint256 platformShare = fee - creatorShare;
        TokenInfo storage info = tokens[token];
        if (creatorShare > 0) {
            bool inSuccession = feesFrozen(token);
            address vault = info.familyVault;
            if (inSuccession && vault != address(0)) {
                uint256 pending = creatorFees[token];
                if (pending > 0) {
                    creatorFees[token] = 0;
                    totalCreatorFees -= pending;
                    creatorShare += pending;
                }
                _payVaultOrAccrue(token, vault, creatorShare);
            } else if (info.feesToVault && vault != address(0)) {
                _payVaultOrAccrue(token, vault, creatorShare);
            } else {
                creatorFees[token] += creatorShare;
                totalCreatorFees += creatorShare;
            }
        }
        if (platformShare > 0) {
            totalFee += platformShare;
        }
        emit FeeSplit(token, platformShare, creatorShare);
    }

    // ─── Launch ──────────────────────────────────────────────────────────────

    function _checkNameSymbol(string memory _name, string memory _symbol) internal pure {
        bytes memory n = bytes(_name);
        bytes memory s = bytes(_symbol);
        require(n.length > 0 && n.length <= 32, "name length");
        require(s.length > 0 && s.length <= 11, "symbol length");
        for (uint256 i = 0; i < n.length; i++) {
            require(n[i] >= 0x20 && n[i] <= 0x7e, "name charset");
        }
        for (uint256 i = 0; i < s.length; i++) {
            require(s[i] >= 0x20 && s[i] <= 0x7e, "symbol charset");
        }
    }

    /// @notice Launch a 1B FamilyToken directly into a locked Uniswap V3 pool.
    /// @param salt CREATE2 salt — FamilyToken address must start with 0xbaba.
    /// @param minTokensOut Slippage bound for the optional dev buy. Pass 0 to skip.
    /// @param snipeExemptA Optional team wallet: pays base fee on buys during snipe window.
    /// @param snipeExemptB Optional second team wallet.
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
        address snipeExemptB
    ) external payable nonReentrant whenNotPaused {
        require(launchPolicy != address(0), "no launch policy");
        require(vaultFactory != address(0), "no vault factory");
        require(uniswapFactory != address(0) && WETH != address(0), "dex not set");
        require(positionManager != address(0) && swapRouter != address(0), "router not set");
        _checkNameSymbol(_name, _symbol);
        require(
            totalSupply_ == 0 || totalSupply_ == DEFAULT_TOTAL_SUPPLY,
            "supply fixed 1B"
        );
        IFamilyLaunchPolicy(launchPolicy).requireValidTreasuryBps(treasuryBps);
        uint256 fee = IFamilyLaunchPolicy(launchPolicy).launchFee();
        require(msg.value >= fee, "launch fee");
        uint256 supply = DEFAULT_TOTAL_SUPPLY;
        uint256 treasuryTokens = (supply * uint256(treasuryBps)) / BPS_DENOMINATOR;

        totalFee += fee;
        uint256 buyValue = msg.value - fee;

        FamilyToken token = new FamilyToken{salt: salt}(_name, _symbol, supply);
        address tokenAddr = address(token);
        require(_isBabaAddress(tokenAddr), "token must be 0xbaba");

        address vault = IFamilyVaultFactory(vaultFactory).createVault(
            tokenAddr,
            msg.sender,
            address(0)
        );

        // Transfer treasury to vault and notify it.
        if (treasuryTokens > 0 && vault != address(0)) {
            require(token.transfer(vault, treasuryTokens), "endowment transfer failed");
            try IFamilyVault(vault).receiveEndowment(treasuryTokens) {
                emit EndowmentSettled(tokenAddr, vault, treasuryTokens);
            } catch {
                pendingEndowment[tokenAddr] = treasuryTokens;
                emit EndowmentPending(tokenAddr, vault, treasuryTokens);
            }
        }

        // Enable trading immediately.
        token.enableTrading();

        // Create the canonical V3 pool at the $10k USD starting market cap and add
        // the remaining tokens as single-sided liquidity.
        (address pool, uint256 positionTokenId, , ) = _launchV3Liquidity(
            tokenAddr,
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
            uint256 tokensOut = _devBuy(tokenAddr, buyValue, minTokensOut);
            emit V3Buy(tokenAddr, msg.sender, buyValue, tokensOut);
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

    /// @dev Create + initialize the V3 pool, add single-sided token liquidity, lock NFT.
    function _launchV3Liquidity(
        address familyToken,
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
        uint160 sqrtPriceX96 = _startingSqrtPriceX96(familyToken);

        require(
            IUniswapV3Factory(uniswapFactory).getPool(familyToken, WETH, POOL_FEE) ==
                address(0),
            "pool exists: unsafe"
        );
        pool = IUniswapV3Factory(uniswapFactory).createPool(
            familyToken,
            WETH,
            POOL_FEE
        );
        IUniswapV3PoolMinimal(pool).initialize(sqrtPriceX96);
        emit DexPoolReserved(familyToken, pool, sqrtPriceX96);

        // Read the initialized tick and round to a usable boundary so the position
        // can be single-sided (token-only).
        (, int24 tick, , , , , ) = IUniswapV3PoolMinimal(pool).slot0();
        int24 boundTick;
        bool familyIsToken0 = familyToken < WETH;
        if (familyIsToken0) {
            boundTick = _nextUsableTick(tick);
        } else {
            boundTick = _prevUsableTick(tick);
        }

        uint256 tokenBalance = IERC20(familyToken).balanceOf(address(this));
        require(tokenBalance > 0, "no tokens for LP");

        (address token0, address token1) = familyIsToken0
            ? (familyToken, WETH)
            : (WETH, familyToken);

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
        uint256 leftoverWeth = IWETH(WETH).balanceOf(address(this));
        if (leftoverTokens > 0 || leftoverWeth > 0) {
            emit LaunchDust(familyToken, leftoverTokens, leftoverWeth);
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

    /// @dev Starting sqrtPriceX96 for a $10k USD market cap.
    function _startingSqrtPriceX96(address familyToken) internal view returns (uint160) {
        // priceUsd_wei = TARGET_MC_USD * 1e18 / totalSupply
        // priceEth_wei_per_token_wei = priceUsd_wei * 1e18 / ethUsdPrice
        uint256 priceEth = Math.mulDiv(TARGET_MC_USD, 1e36, DEFAULT_TOTAL_SUPPLY * ethUsdPrice);
        require(priceEth > 0, "price zero");

        bool familyIsToken0 = familyToken < WETH;
        uint256 ratioX192;
        if (familyIsToken0) {
            // token1/token0 = WETH/FamilyToken = priceEth
            ratioX192 = Math.mulDiv(priceEth, uint256(1) << 192, 1e18);
        } else {
            // token1/token0 = FamilyToken/WETH = 1 / priceEth
            ratioX192 = Math.mulDiv(1e18, uint256(1) << 192, priceEth);
        }
        uint256 root = Math.sqrt(ratioX192);
        require(root > 0, "price zero");
        require(root <= type(uint160).max, "price overflow");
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
        uint256 ethAmount,
        uint256 minTokensOut
    ) internal returns (uint256 tokensOut) {
        IWETH(WETH).deposit{value: ethAmount}();
        IWETH(WETH).approve(swapRouter, ethAmount);

        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter
            .ExactInputSingleParams({
                tokenIn: WETH,
                tokenOut: tokenAddr,
                fee: POOL_FEE,
                recipient: msg.sender,
                deadline: block.timestamp + 300,
                amountIn: ethAmount,
                amountOutMinimum: minTokensOut,
                sqrtPriceLimitX96: 0
            });

        tokensOut = ISwapRouter(swapRouter).exactInputSingle{value: 0}(params);
        require(tokensOut > 0, "dev buy zero");
    }

    // ─── V3 trading wrapper (anti-snipe tax) ─────────────────────────────────

    /// @notice Buy tokens through the Uniswap V3 pool with an anti-snipe tax.
    /// @param minTokensOut Minimum tokens received after the wrapper tax + Uniswap fee.
    function buyTokenV3(
        address tokenAddr,
        uint256 minTokensOut
    ) external payable nonReentrant whenNotPaused {
        TokenInfo storage info = tokens[tokenAddr];
        require(info.tokenAddress != address(0), "Invalid token");
        require(msg.value > 0, "Must send ETH");

        uint256 fee = (msg.value * _effectiveFeeBps(tokenAddr, msg.sender, true)) /
            BPS_DENOMINATOR;
        uint256 netEth = msg.value - fee;
        require(netEth > 0, "fee exceeds payment");

        _distributeFee(tokenAddr, fee);

        uint256 tokensOut = _devBuy(tokenAddr, netEth, minTokensOut);
        emit V3Buy(tokenAddr, msg.sender, msg.value, tokensOut);
    }


    /// @notice Sell tokens through the Uniswap V3 pool with an anti-snipe tax.
    /// @param tokenAmount Tokens to sell.
    /// @param minEthOut Minimum ETH received after the wrapper tax + Uniswap fee.
    function sellTokenV3(
        address tokenAddr,
        uint256 tokenAmount,
        uint256 minEthOut
    ) external nonReentrant whenNotPaused {
        TokenInfo storage info = tokens[tokenAddr];
        require(info.tokenAddress != address(0), "Invalid token");
        require(tokenAmount > 0, "Amount must be greater than 0");

        require(
            IERC20(tokenAddr).transferFrom(msg.sender, address(this), tokenAmount),
            "Transfer failed"
        );
        IERC20(tokenAddr).approve(swapRouter, tokenAmount);

        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter
            .ExactInputSingleParams({
                tokenIn: tokenAddr,
                tokenOut: WETH,
                fee: POOL_FEE,
                recipient: address(this),
                deadline: block.timestamp + 300,
                amountIn: tokenAmount,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            });

        // The V3 router returns WETH for token->WETH swaps; unwrap it here.
        uint256 wethOut = ISwapRouter(swapRouter).exactInputSingle{value: 0}(params);
        require(wethOut > 0, "swap zero");
        IWETH(WETH).withdraw(wethOut);

        uint256 fee = (wethOut * _effectiveFeeBps(tokenAddr, msg.sender, false)) /
            BPS_DENOMINATOR;
        uint256 netEth = wethOut - fee;
        require(netEth >= minEthOut, "slippage: minEthOut");

        _distributeFee(tokenAddr, fee);
        _safeTransferETH(msg.sender, netEth);

        emit V3Sell(tokenAddr, msg.sender, tokenAmount, netEth);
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
        require(ok, "ETH transfer failed");
    }

    /// @notice Push accrued platform fees to the immutable treasury.
    function claimFee() external nonReentrant {
        address to = platformFeeRecipient;
        uint256 feeAmount = totalFee;
        require(feeAmount > 0, "no fees");
        totalFee = 0;
        _safeTransferETH(to, feeAmount);
        emit ClaimedFee(feeAmount);
    }

    /// @notice Current head claims accrued creator share.
    function claimCreatorFees(address tokenAddr) external nonReentrant {
        TokenInfo storage info = tokens[tokenAddr];
        require(info.tokenAddress != address(0), "Invalid token");
        require(!feesFrozen(tokenAddr), "in succession: fees to vault");
        address recipient = info.feeRecipient;
        require(msg.sender == recipient, "not head");

        uint256 amount = creatorFees[tokenAddr];
        require(amount > 0, "no fees");
        creatorFees[tokenAddr] = 0;
        totalCreatorFees -= amount;

        if (successionModule != address(0)) {
            IFamilySuccession(successionModule).noteHeadAction(tokenAddr);
        }

        _safeTransferETH(recipient, amount);
        emit ClaimedCreatorFee(tokenAddr, recipient, amount);
    }

    /// @notice Flush pending creator fees into the FamilyVault during succession.
    function flushCreatorFeesToVault(address tokenAddr) external nonReentrant {
        require(feesFrozen(tokenAddr), "not in succession");
        TokenInfo storage info = tokens[tokenAddr];
        require(info.tokenAddress != address(0), "Invalid token");
        address vault = info.familyVault;
        require(vault != address(0), "no vault");
        uint256 amount = creatorFees[tokenAddr];
        require(amount > 0, "no fees");
        creatorFees[tokenAddr] = 0;
        totalCreatorFees -= amount;
        _safeTransferETH(vault, amount);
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
        require(to != address(0), "zero addr");
        require(amount > 0, "amount=0");
        if (token == address(0)) {
            require(
                address(this).balance >= lockedEth() + amount,
                "touches reserves"
            );
            _safeTransferETH(to, amount);
        } else {
            require(IERC20(token).transfer(to, amount), "transfer failed");
        }
        emit Swept(token, to, amount);
    }

    /// @notice Accept native ETH (WETH withdrawals, direct donations).
    /// @dev Must stay cheap: WETH9 uses .transfer() with only 2300 gas.
    receive() external payable {}
}
