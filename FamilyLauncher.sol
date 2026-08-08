// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title FamilyLauncher — bonding-curve factory for FamilyToken with hardened V3 graduation.
/// @notice Production launcher. Deploys FamilyToken instances and manages the curve
///         until graduation to Uniswap V3 (1% fee). Security properties:
///         - Canonical V3 pool is create+initialized empty at FamilyToken launch
///           (planned graduation price). Graduation only mints liquidity — never
///           trusts a foreign pool (closes pre-create grief + hostile init theft).
///         - Vault fee payouts and endowment bookkeeping soft-fail into accrual /
///           pending state, so a misbehaving vault can never halt trading or graduation.
///         - Succession head changes hard-sync to the LP locker post-graduation and
///           soft-sync to the vault with a permissionless retry.
///         - Reserve counters (totalCurveEth / totalCreatorFees) back a guarded sweep
///           for non-reserve assets; plain ETH donations accrue to platform fees.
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
///         No further minting. Transfers locked until enableTrading() at graduation.
///         (Unchanged from Launcher.sol — audit found it clean.)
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
        revert("Transfers locked until graduation");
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

/// @notice Creates tokens and manages the launch bonding curve until DEX migration.
/// @dev Trading fee is 1% of volume. Of that fee: 70% to creator, 30% to platform.
contract FamilyLauncher is Ownable, ReentrancyGuard, Pausable {
    struct TokenInfo {
        address creator;
        address feeRecipient;
        address tokenAddress;
        uint256 vReserveEth;
        uint256 vReserveToken;
        uint256 rReserveEth;
        int256 rReserveToken;
        bool liquidityMigrated;
        uint16 treasuryBps;
        bool feesToVault;
        address familyVault;
        uint256 treasuryTokens;
        /// @notice Uniswap V3 pool after graduation
        address dexPool;
        /// @notice V3 position NFT id held by lpLocker
        uint256 positionTokenId;
        /// @notice LP unlock timestamp (~10y after graduation)
        uint64 lpUnlockTime;
    }

    mapping(address => TokenInfo) public tokens;
    /// @notice Accrued creator fee (wei) per token — claimable by feeRecipient.
    mapping(address => uint256) public creatorFees;

    /// @notice Uniswap V3 SwapRouter (post-grad swaps)
    address public swapRouter;
    /// @notice Uniswap V3 NonfungiblePositionManager
    address public positionManager;
    /// @notice Uniswap V3 factory
    address public uniswapFactory;
    address public WETH;
    /// @notice Holds graduated LP NFTs for 10 years
    address public lpLocker;

    /// @notice V3 fee tier = 1% (hundredths of a bip)
    uint24 public constant POOL_FEE = 10000;
    int24 public constant MIN_TICK = -887200;
    int24 public constant MAX_TICK = 887200;

    uint256 public V_ETH_RESERVE;
    uint256 public V_TOKEN_RESERVE;
    uint256 public R_TOKEN_RESERVE;
    uint256 public TRADE_FEE_BPS;
    /// @notice Share of the bonding-curve trading fee that goes to the creator (7000 = 70%).
    uint256 public CREATOR_FEE_SHARE_BPS;
    uint256 public constant BPS_DENOMINATOR = 10000;
    uint256 public GRADUATION_ETH_THRESHOLD;
    /// @notice Accrued platform fee (wei) — only claimable to `platformFeeRecipient`.
    uint256 public totalFee;
    /// @notice Platform treasury multisig — set once at deploy, cannot be changed.
    ///         Receives launch fees + bonding-curve platform share (30%).
    address public immutable platformFeeRecipient;

    /// @notice Slippage tolerance on the graduation mint (50 = 0.5%).
    /// @dev Pool is created+initialized by this contract in the same tx, so real
    ///      slippage is ~0; tight mins make a rigged mint impossible.
    uint256 public constant GRAD_SLIPPAGE_BPS = 50;

    /// @dev Legacy alias — prefer swapRouter
    address public uniswapRouter;

    /// @notice Fixed total supply (Pump.fun style): always 1B, 18 decimals.
    uint256 public constant DEFAULT_TOTAL_SUPPLY = 1_000_000_000 ether;
    uint256 public constant CURVE_SUPPLY = 793_100_000 ether;
    uint256 public constant LP_RESERVE_SUPPLY = 206_900_000 ether;
    /// @notice Hard cap on trade fee (500 = 5%) — prevents owner fee-rug.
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

    // ─── reserve counters backing sweepStuck ─────────────────────────
    /// @notice Σ rReserveEth across all live curves.
    uint256 public totalCurveEth;
    /// @notice Σ creatorFees across all tokens.
    uint256 public totalCreatorFees;

    // ─── head-sync failure bookkeeping ───────────────────────────────
    /// @notice token => a downstream head sync (locker and/or vault) failed.
    mapping(address => bool) public headSyncPending;

    // ─── soft-fail endowment bookkeeping ─────────────────────────────
    /// @notice token => endowment amount transferred to vault but not yet settled.
    mapping(address => uint256) public pendingEndowment;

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
    event EndowmentSettled(address indexed token, address indexed vault, uint256 amount);
    event EndowmentPending(address indexed token, address indexed vault, uint256 amount);
    event CurveBuy(address indexed token, address indexed buyer, uint256 amount, uint256 cost);
    event CurveSell(address indexed token, address indexed seller, uint256 amount, uint256 refund);
    event Graduated(
        address indexed token,
        address indexed pair,
        uint256 ethAmount,
        uint256 tokenAmount,
        uint256 liquidity
    );
    event GraduatedV3(
        address indexed token,
        address indexed pool,
        uint256 positionTokenId,
        uint64 unlockTime,
        uint256 amount0,
        uint256 amount1
    );
    /// @notice Empty canonical V3 pool reserved at FamilyToken creation (no liquidity yet).
    event DexPoolReserved(address indexed token, address indexed pool, uint160 sqrtPriceX96);
    /// @notice Leftover assets after the graduation mint (sweepable via sweepStuck).
    event GraduationDust(address indexed token, uint256 leftoverTokens, uint256 leftoverWeth);
    event ClaimedFee(uint256 amount);
    event ClaimedCreatorFee(address indexed token, address indexed recipient, uint256 amount);
    event FeeSplit(address indexed token, uint256 platformShare, uint256 creatorShare);
    /// @notice Vault refused an ETH fee payout; amount accrued to creatorFees instead.
    event VaultPayoutFailed(address indexed token, address indexed vault, uint256 amount);
    /// @notice A downstream head sync (locker or vault) reverted; call resyncHead().
    event HeadSyncFailed(address indexed token, address indexed target);
    event NativeReceived(address indexed from, uint256 amount);
    event SuccessionModuleUpdated(address indexed module);
    event LaunchPolicyUpdated(address indexed policy);
    event VaultFactoryUpdated(address indexed vaultFactory);
    event LpLockerUpdated(address indexed locker);
    event DexInfraUpdated(address positionManager, address swapRouter, address factoryV3);
    event Swept(address indexed token, address indexed to, uint256 amount);
    /// @notice Team snipe-exempt wallets fixed at launch (buy-only; creator always exempt).
    event SnipeExemptSet(
        address indexed token,
        address exempt1,
        address exempt2
    );

    /// @param _positionManager Uniswap V3 NonfungiblePositionManager (or mock)
    /// @param _swapRouter Uniswap V3 SwapRouter (or mock)
    /// @param _factoryV3 Uniswap V3 factory (or mock)
    /// @param _weth WETH9
    /// @param _lpLocker FamilyLpLocker
    /// @param _platformFeeRecipient Immutable platform treasury (launch + bonding platform share)
    constructor(
        address _positionManager,
        address _swapRouter,
        address _factoryV3,
        address _weth,
        address _lpLocker,
        address _platformFeeRecipient
    ) Ownable(msg.sender) {
        require(_positionManager != address(0) && _swapRouter != address(0), "dex=0");
        require(_factoryV3 != address(0) && _weth != address(0), "dex2=0");
        require(_lpLocker != address(0), "locker=0");
        require(_platformFeeRecipient != address(0), "treasury=0");
        positionManager = _positionManager;
        swapRouter = _swapRouter;
        uniswapRouter = _swapRouter;
        uniswapFactory = _factoryV3;
        WETH = _weth;
        lpLocker = _lpLocker;
        platformFeeRecipient = _platformFeeRecipient;

        // Virtual reserves calibrated so full CURVE_SUPPLY (793.1M) raises ~10 ETH.
        V_ETH_RESERVE = 353 ether / 100; // 3.53 ETH
        V_TOKEN_RESERVE = 1_073_000_000 ether;
        R_TOKEN_RESERVE = 793_100_000 ether;
        TRADE_FEE_BPS = 100; // 1% fee in basis points
        CREATOR_FEE_SHARE_BPS = 7000; // bonding: 70% creator, 30% platform
        GRADUATION_ETH_THRESHOLD = 4 ether; // mainnet: 4 ETH (test overrides via updateGraduationThreshold)
    }

    // ─── Admin (ops fix H1: owner should be a Safe multisig + Timelock) ─────

    function setDexInfra(
        address _positionManager,
        address _swapRouter,
        address _factoryV3,
        address _weth
    ) external onlyOwner {
        if (_positionManager != address(0)) positionManager = _positionManager;
        if (_swapRouter != address(0)) {
            swapRouter = _swapRouter;
            uniswapRouter = _swapRouter;
        }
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

    /// @notice Pause/unpause user entry points (launch window / incident response).
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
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

    /// @notice Collect Uniswap V3 fees and split 40% vault / 30% protocol / 30% creator.
    function collectDexFees(address token) external returns (uint256, uint256) {
        return IFamilyLpLocker(lpLocker).collectFees(token);
    }

    /// @notice ABI-compat views — values live on launchPolicy.
    function LAUNCH_FEE() external view returns (uint256) {
        if (launchPolicy == address(0)) return 0;
        return IFamilyLaunchPolicy(launchPolicy).launchFee();
    }

    function MIN_TREASURY_BPS() external view returns (uint16) {
        if (launchPolicy == address(0)) return 0;
        return IFamilyLaunchPolicy(launchPolicy).minTreasuryBps();
    }

    function MAX_TREASURY_BPS() external view returns (uint16) {
        if (launchPolicy == address(0)) return 0;
        return IFamilyLaunchPolicy(launchPolicy).maxTreasuryBps();
    }

    /// @notice Current fee/succession head for a family token.
    function headOf(address token) external view returns (address) {
        return tokens[token].feeRecipient;
    }

    /// @notice Whether fee claims are frozen (delegates to succession module).
    function feesFrozen(address token) public view returns (bool) {
        if (successionModule == address(0)) return false;
        return IFamilySuccession(successionModule).feesFrozen(token);
    }

    // ─── Succession head wiring (never fail silently) ────────────────

    /// @notice Only the succession module may reassign the head.
    /// @dev Hybrid sync: locker update HARD-fails post-graduation
    ///      (DEX fee integrity — fees must never stream to an old head); vault update
    ///      soft-fails into headSyncPending (a broken vault must not DoS succession).
    function applySuccessionHead(address token, address newHead) external {
        require(msg.sender == successionModule, "only succession");
        require(tokens[token].tokenAddress != address(0), "Invalid token");
        require(newHead != address(0), "zero addr");
        tokens[token].feeRecipient = newHead;
        // DEX fees: hard require if graduated (wrong head = stolen fee stream).
        if (lpLocker != address(0) && tokens[token].liquidityMigrated) {
            IFamilyLpLocker(lpLocker).updateFeeRecipient(token, newHead);
        }
        _syncVaultHead(token, newHead);
    }

    /// @dev Pushes the head to the vault. On failure: record + emit, never silent.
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

    /// @notice Permissionless retry of a failed vault head sync.
    function resyncHead(address token) external nonReentrant {
        require(headSyncPending[token], "sync ok");
        address head = tokens[token].feeRecipient;
        require(head != address(0), "no head");
        _syncVaultHead(token, head); // re-sets headSyncPending if still failing
    }

    // ─── Fee distribution (vault payout soft-fails into accrual) ─────

    /// @dev Send ETH to the vault; if the vault refuses it, accrue to creatorFees
    ///      instead of reverting — a broken vault must never halt trading.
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
            // During succession: creator share goes to Family Vault (not frozen / not
            // head claim). Also flush any pending personal accrual into the vault.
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

    // ─── Launch ──────────────────────────────────────────────────────

    /// @dev Reject empty/oversized/non-printable names (UI spoofing, gas griefing).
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

    /// @dev Launch fixed 1B FamilyToken. Endowment % from launchPolicy; vault from vaultFactory.
    ///      Creates + initializes the canonical empty Uniswap V3 pool in this tx (no liquidity).
    ///      msg.value = launchFee + optional initial buy ETH.
    /// @param salt CREATE2 salt — FamilyToken address must start with 0xbaba (Family brand id).
    /// @param minTokensOut Slippage bound for the optional initial buy. Pass 0 to skip.
    /// @param snipeExemptA Optional team wallet: pays base fee on buys during snipe window (not sells).
    /// @param snipeExemptB Optional second team wallet (ignored if zero or same as A).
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
        require(treasuryTokens <= LP_RESERVE_SUPPLY, "treasury > LP reserve");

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

        // Reserve the canonical empty V3 pool now so no third party can pre-create it.
        // Price = planned graduation book (threshold ETH + LP inventory after endowment).
        // Graduation only mints liquidity into this pool.
        address pool = _reserveDexPool(tokenAddr, treasuryTokens);

        TokenInfo storage info = tokens[tokenAddr];
        info.creator = msg.sender;
        info.feeRecipient = feeRecipient == address(0) ? msg.sender : feeRecipient;
        info.tokenAddress = tokenAddr;
        info.rReserveEth = 0;
        info.rReserveToken = int256(CURVE_SUPPLY);
        info.vReserveEth = V_ETH_RESERVE;
        info.vReserveToken = V_TOKEN_RESERVE;
        info.treasuryBps = treasuryBps;
        info.feesToVault = feesToVault;
        info.familyVault = vault;
        info.treasuryTokens = treasuryTokens;
        info.dexPool = pool;
        launchedAt[tokenAddr] = uint64(block.timestamp);
        // liquidityMigrated defaults false; do not force-reset after buy (would undo graduation).

        // Immutable team snipe-exempt wallets (buy-only). Creator is always exempt.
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
        emit SnipeExemptSet(
            tokenAddr,
            snipeExempt1[tokenAddr],
            snipeExempt2[tokenAddr]
        );

        if (buyValue > 0) {
            _initialBuyEth(token, info, buyValue, minTokensOut);
            // Same as curve buys: if the launch buy alone fills the threshold, migrate now.
            // Without this, small testnet thresholds leave "Graduation pending" after every launch-with-buy.
            if (info.rReserveEth >= GRADUATION_ETH_THRESHOLD) {
                _graduate(tokenAddr, info);
            }
        }

        if (successionModule != address(0)) {
            IFamilySuccession(successionModule).onTokenLaunched(
                tokenAddr,
                info.feeRecipient
            );
        }

        emit TokenLaunched(tokenAddr, _name, _symbol, msg.sender, supply);
        emit FamilyVaultCreated(
            tokenAddr,
            vault,
            treasuryBps,
            treasuryTokens,
            feesToVault
        );
    }

    /// @dev Create + initialize empty FamilyToken/WETH 1% pool at planned graduation price.
    ///      No liquidity is added. Must succeed in launchFamily — reverts if pool already exists.
    function _reserveDexPool(address familyToken, uint256 treasuryTokens)
        internal
        returns (address pool)
    {
        // Planned LP book: threshold ETH + LP-side tokens after endowment carve-out.
        uint256 ethPlan = GRADUATION_ETH_THRESHOLD;
        uint256 tokenPlan = LP_RESERVE_SUPPLY - treasuryTokens;
        require(ethPlan > 0 && tokenPlan > 0, "bad pool plan");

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

        (uint256 amount0, uint256 amount1) = familyToken < WETH
            ? (tokenPlan, ethPlan)
            : (ethPlan, tokenPlan);
        uint160 sqrtPriceX96 = _sqrtPriceX96(amount0, amount1);
        IUniswapV3PoolMinimal(pool).initialize(sqrtPriceX96);

        emit DexPoolReserved(familyToken, pool, sqrtPriceX96);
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

    function _initialBuyEth(
        FamilyToken token,
        TokenInfo storage info,
        uint256 ethAmount,
        uint256 minTokensOut
    ) internal {
        uint256 fee = (ethAmount * TRADE_FEE_BPS) / BPS_DENOMINATOR;
        uint256 netEthIn = ethAmount - fee;
        (uint256 newEth, uint256 newTok) = _calculateReserveAfterBuy(
            info.vReserveEth,
            info.vReserveToken,
            netEthIn
        );
        uint256 tokensOut = info.vReserveToken - newTok;
        require(tokensOut > 0, "bad initial buy");
        require(tokensOut >= minTokensOut, "slippage: initial buy");
        require(info.rReserveToken >= int256(tokensOut), "initial buy too large");
        info.vReserveEth = newEth;
        info.vReserveToken = newTok;
        info.rReserveEth = netEthIn;
        totalCurveEth += netEthIn;
        info.rReserveToken -= int256(tokensOut);
        require(token.transfer(msg.sender, tokensOut), "token transfer failed");
        _distributeFee(address(token), fee);
        emit CurveBuy(address(token), msg.sender, tokensOut, ethAmount);
    }

    // ─── Curve trading ───────────────────────────────────────────────────────

    /// @dev Buy from curve — transfer fixed-supply inventory (no mint).
    /// @param minTokensOut Minimum tokens expected (slippage / sandwich protection). Pass 0 to skip.
    function buyToken(address _token, uint256 minTokensOut)
        external
        payable
        nonReentrant
        whenNotPaused
    {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(msg.value > 0, "Must send ETH");
        require(!info.liquidityMigrated, "Trading moved to DEX");

        // Buy-only snipe exemption: creator + up to 2 launch-time team wallets.
        uint256 fee = (msg.value * _effectiveFeeBps(_token, msg.sender, true)) /
            BPS_DENOMINATOR;
        uint256 netEthIn = msg.value - fee;

        (uint256 newReserveEth, uint256 newReserveToken) = _calculateReserveAfterBuy(
            info.vReserveEth,
            info.vReserveToken,
            netEthIn
        );

        uint256 tokensOut = info.vReserveToken - newReserveToken;
        require(tokensOut > 0, "Slippage: zero tokens out");
        require(tokensOut >= minTokensOut, "slippage: minTokensOut");
        require(info.rReserveToken >= int256(tokensOut), "not enough on curve");

        // Effects before interactions
        info.vReserveEth = newReserveEth;
        info.vReserveToken = newReserveToken;
        info.rReserveEth += netEthIn;
        totalCurveEth += netEthIn;
        info.rReserveToken -= int256(tokensOut);
        _distributeFee(_token, fee);

        FamilyToken token = FamilyToken(_token);
        require(token.balanceOf(address(this)) >= tokensOut, "insufficient inventory");
        require(token.transfer(msg.sender, tokensOut), "token transfer failed");

        emit CurveBuy(_token, msg.sender, tokensOut, msg.value);

        // Auto-graduate when threshold met (permissionless; matches Pump.fun/Four.meme)
        if (info.rReserveEth >= GRADUATION_ETH_THRESHOLD) {
            _graduate(_token, info);
        }
    }

    /// @notice True if account pays base fee (not snipe tax) on curve buys for this family.
    function isSnipeExemptBuy(address token, address account)
        external
        view
        returns (bool)
    {
        return _isSnipeExemptBuy(token, account);
    }

    /// @dev Creator + optional launch-time team wallets (buy path only).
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

    /// @dev Anti-snipe fee: SNIPE_FEE_BPS (99%) at launch, decaying linearly to
    ///      TRADE_FEE_BPS over SNIPE_DECAY_SECONDS (60s). Hardcoded constants, so the
    ///      owner cannot raise it — the owner-tunable TRADE_FEE_BPS stays capped at 5%.
    ///      Buy-only: creator + snipeExempt1/2 pay TRADE_FEE_BPS during the window.
    ///      Sells always use the decay schedule (no team dump privilege).
    ///      Initial buy inside launchFamily always uses TRADE_FEE_BPS via _initialBuyEth.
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

    function _calculateReserveAfterBuy(
        uint256 reserveEth,
        uint256 reserveToken,
        uint256 ethIn
    ) internal pure returns (uint256, uint256) {
        uint256 newReserveEth = ethIn + reserveEth;
        uint256 newReserveToken = (reserveEth * reserveToken) / newReserveEth;
        return (newReserveEth, newReserveToken);
    }

    /// @param minEthOut Minimum ETH expected after fee (slippage protection). Pass 0 to skip.
    function sellToken(address _token, uint256 tokenAmount, uint256 minEthOut)
        external
        nonReentrant
        whenNotPaused
    {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(tokenAmount > 0, "Amount must be greater than 0");
        require(!info.liquidityMigrated, "Trading moved to DEX");

        uint256 newReserveToken = info.vReserveToken + tokenAmount;
        // Round the post-sell ETH reserve UP (against the seller by dust) so the
        // payout can never exceed real reserves on rounding.
        uint256 newReserveEth = Math.mulDiv(
            info.vReserveEth,
            info.vReserveToken,
            newReserveToken,
            Math.Rounding.Ceil
        );

        uint256 grossEthOut = info.vReserveEth - newReserveEth;
        // Dust guard: never pay out more than the real reserve holds.
        if (grossEthOut > info.rReserveEth) grossEthOut = info.rReserveEth;
        // Sells: no snipe exemption (team wallets pay the same sell fee as everyone).
        uint256 fee = (grossEthOut * _effectiveFeeBps(_token, msg.sender, false)) /
            BPS_DENOMINATOR;
        uint256 netEthOut = grossEthOut - fee;

        require(grossEthOut > 0, "Insufficient native in contract");
        require(netEthOut >= minEthOut, "slippage: minEthOut");

        // strict CEI — effects before interactions.
        info.vReserveEth = newReserveEth;
        info.vReserveToken = newReserveToken;
        info.rReserveEth -= grossEthOut;
        totalCurveEth -= grossEthOut;
        info.rReserveToken += int256(tokenAmount);

        bool success = IERC20(_token).transferFrom(
            msg.sender,
            address(this),
            tokenAmount
        );
        require(success, "Transfer failed");

        _distributeFee(_token, fee);
        _safeTransferETH(msg.sender, netEthOut);

        emit CurveSell(_token, msg.sender, tokenAmount, netEthOut);
    }

    // ─── Graduation (Fixes C1, C2, C3, M2) ───────────────────────────────────

    /// @notice Permissionless graduation when curve threshold is met.
    function graduateFamily(address _token) external nonReentrant whenNotPaused {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(!info.liquidityMigrated, "Already graduated");
        require(info.rReserveEth >= GRADUATION_ETH_THRESHOLD, "Curve not full");
        _graduate(_token, info);
    }

    /// @dev Graduate: settle endowment → vault, unlock trading, mint into the
    ///      empty pool reserved at launch, lock LP NFT ~10y (40% vault / 30% protocol / 30% creator).
    function _graduate(address _token, TokenInfo storage info) internal {
        if (info.liquidityMigrated) return;
        require(info.rReserveEth >= GRADUATION_ETH_THRESHOLD, "Curve not full");

        FamilyToken token = FamilyToken(_token);
        info.liquidityMigrated = true;
        token.enableTrading();

        // endowment transfer is hard (FamilyToken cannot fail silently),
        // but vault bookkeeping soft-fails — a broken vault must not brick graduation.
        uint256 factoryTokenBalance = token.balanceOf(address(this));
        uint256 endow = info.treasuryTokens;
        if (endow > 0 && info.familyVault != address(0)) {
            require(factoryTokenBalance >= endow, "endowment inventory");
            require(
                token.transfer(info.familyVault, endow),
                "endowment transfer failed"
            );
            factoryTokenBalance -= endow;
            try IFamilyVault(info.familyVault).receiveEndowment(endow) {
                emit EndowmentSettled(_token, info.familyVault, endow);
            } catch {
                pendingEndowment[_token] = endow;
                emit EndowmentPending(_token, info.familyVault, endow);
            }
        }

        require(factoryTokenBalance > 0, "no tokens for LP");
        uint256 ethForLP = info.rReserveEth;
        require(address(this).balance >= ethForLP, "insufficient eth for LP");
        info.rReserveEth = 0;
        totalCurveEth -= ethForLP;

        // Wrap ETH → WETH for V3
        IWETH(WETH).deposit{value: ethForLP}();

        (address token0, address token1) = _token < WETH ? (_token, WETH) : (WETH, _token);
        uint256 amount0 = _token < WETH ? factoryTokenBalance : ethForLP;
        uint256 amount1 = _token < WETH ? ethForLP : factoryTokenBalance;

        // Only mint into the pool this factory reserved at FamilyToken launch.
        address pool = info.dexPool;
        require(pool != address(0), "no reserved pool");
        require(
            IUniswapV3Factory(uniswapFactory).getPool(_token, WETH, POOL_FEE) == pool,
            "pool mismatch"
        );

        token.approve(positionManager, factoryTokenBalance);
        IWETH(WETH).approve(positionManager, ethForLP);

        // Pool was reserved empty at launch at planned graduation price. Actual deposits
        // differ (threshold overshoot, residual curve inventory). NPM full-range mint uses
        // the ratio at slot0 and returns leftovers as dust — mins of 0 are correct:
        // the pool is empty, we alone control it until tradingEnabled, and we already
        // require info.dexPool == factory.getPool (no hostile pool swap).
        (uint256 tokenId, uint128 liquidity, uint256 a0, uint256 a1) = INonfungiblePositionManager(
            positionManager
        ).mint(
            INonfungiblePositionManager.MintParams({
                token0: token0,
                token1: token1,
                fee: POOL_FEE,
                tickLower: MIN_TICK,
                tickUpper: MAX_TICK,
                amount0Desired: amount0,
                amount1Desired: amount1,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(this),
                deadline: block.timestamp + 300
            })
        );

        // Transfer NFT to locker and register fee split metadata
        INonfungiblePositionManager(positionManager).transferFrom(
            address(this),
            lpLocker,
            tokenId
        );
        IFamilyLpLocker(lpLocker).lockPosition(
            _token,
            tokenId,
            token0,
            token1,
            info.familyVault,
            info.feeRecipient
        );

        info.positionTokenId = tokenId;
        info.lpUnlockTime = uint64(block.timestamp + 3650 days);

        // Surface any leftovers (rounding / tick snapping) — sweepable via sweepStuck.
        uint256 leftoverTokens = token.balanceOf(address(this));
        uint256 leftoverWeth = IWETH(WETH).balanceOf(address(this));
        if (leftoverTokens > 0 || leftoverWeth > 0) {
            emit GraduationDust(_token, leftoverTokens, leftoverWeth);
        }

        emit Graduated(_token, pool, ethForLP, factoryTokenBalance, uint256(liquidity));
        emit GraduatedV3(_token, pool, tokenId, info.lpUnlockTime, a0, a1);
    }

    /// @dev sqrtPriceX96 = sqrt(amount1/amount0) * 2^96, overflow-safe.
    ///      Used at launch for planned pool init and as the price math primitive.
    function _sqrtPriceX96(uint256 amount0, uint256 amount1) internal pure returns (uint160) {
        require(amount0 > 0 && amount1 > 0, "bad amounts");
        uint256 ratioX192 = Math.mulDiv(amount1, uint256(1) << 192, amount0);
        uint256 root = Math.sqrt(ratioX192);
        require(root > 0, "price zero"); // ratio rounds to 0 edge
        require(root <= type(uint160).max, "price overflow");
        return uint160(root);
    }

    /// @notice retry endowment bookkeeping after a vault-side failure.
    ///         Tokens are already in the vault; this only settles the record.
    function settleEndowment(address _token) external nonReentrant {
        uint256 amount = pendingEndowment[_token];
        require(amount > 0, "no pending endowment");
        address vault = tokens[_token].familyVault;
        require(vault != address(0), "no vault");
        pendingEndowment[_token] = 0;
        IFamilyVault(vault).receiveEndowment(amount); // hard revert if still failing
        emit EndowmentSettled(_token, vault, amount);
    }

    // ─── Admin: economics ────────────────────────────────────────────────────

    function _safeTransferETH(address to, uint256 amount) internal {
        (bool ok, ) = to.call{value: amount}("");
        require(ok, "ETH transfer failed");
    }

    /// @notice Updates reserve DEFAULTS — affects NEW launches only (reserves are
    ///         copied into TokenInfo at launch; live curves are unaffected).
    function updateReserves(
        uint256 _vEthReserve,
        uint256 _vTokenReserve,
        uint256 _rTokenReserve
    ) external onlyOwner {
        V_ETH_RESERVE = _vEthReserve;
        V_TOKEN_RESERVE = _vTokenReserve;
        R_TOKEN_RESERVE = _rTokenReserve;
    }

    function updateFeeRate(uint256 value) external onlyOwner {
        require(value <= MAX_TRADE_FEE_BPS, "fee too high");
        TRADE_FEE_BPS = value;
    }

    function updateCreatorFeeShare(uint256 value) external onlyOwner {
        require(value <= BPS_DENOMINATOR, "share > 100%");
        CREATOR_FEE_SHARE_BPS = value;
    }

    function updateGraduationThreshold(uint256 value) external onlyOwner {
        GRADUATION_ETH_THRESHOLD = value;
    }

    // LIQUIDITY_MIGRATION_FEE removed (was dead code — never charged).

    /// @notice Push accrued platform fees (launch + bonding 30%) to the immutable treasury.
    /// @dev Permissionless — destination is fixed at deploy; cannot be redirected.
    function claimFee() external nonReentrant {
        address to = platformFeeRecipient;
        uint256 feeAmount = totalFee;
        require(feeAmount > 0, "no fees");
        totalFee = 0;
        _safeTransferETH(to, feeAmount);
        emit ClaimedFee(feeAmount);
    }

    /// @notice Current head claims accrued creator share.
    /// @dev Blocked while succession is open — creator share routes to Family Vault instead.
    function claimCreatorFees(address _token) external nonReentrant {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(!feesFrozen(_token), "in succession: fees to vault");
        address recipient = info.feeRecipient;
        // Only the active head — creator cannot claim after succession.
        require(msg.sender == recipient, "not head");

        uint256 amount = creatorFees[_token];
        require(amount > 0, "no fees");
        creatorFees[_token] = 0;
        totalCreatorFees -= amount;

        if (successionModule != address(0)) {
            IFamilySuccession(successionModule).noteHeadAction(_token);
        }

        _safeTransferETH(recipient, amount);
        emit ClaimedCreatorFee(_token, recipient, amount);
    }

    /// @notice Anyone may flush pending personal creator fees into the Family Vault while succession is open.
    function flushCreatorFeesToVault(address _token) external nonReentrant {
        require(feesFrozen(_token), "not in succession");
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        address vault = info.familyVault;
        require(vault != address(0), "no vault");
        uint256 amount = creatorFees[_token];
        require(amount > 0, "no fees");
        creatorFees[_token] = 0;
        totalCreatorFees -= amount;
        _safeTransferETH(vault, amount);
        emit ClaimedCreatorFee(_token, vault, amount);
    }

    // ─── recovery of non-reserve assets ──────────────────────────────

    /// @notice ETH that must never leave the contract: live curve reserves +
    ///         platform accrual + creator accruals.
    /// @dev INVARIANT: address(this).balance == lockedEth() in normal operation —
    ///      every inflow/outflow updates balance and counters together (graduation
    ///      wraps curve ETH to WETH, donations route to totalFee). The ETH branch of
    ///      sweepStuck is therefore unreachable in normal operation BY DESIGN: it
    ///      exists solely to recover force-fed ETH (selfdestruct), which bypasses
    ///      receive(). Graduation dust is WETH/tokens and uses the ERC20 branch.
    function lockedEth() public view returns (uint256) {
        return totalCurveEth + totalFee + totalCreatorFees;
    }

    /// @notice ETH recoverable via sweepStuck — non-zero only after force-feeding.
    function sweepableEth() external view returns (uint256) {
        uint256 locked_ = lockedEth();
        uint256 bal = address(this).balance;
        return bal > locked_ ? bal - locked_ : 0;
    }

    /// @notice Sweep assets that are NOT backing live curves, accruals, or platform fees
    ///         (graduation dust, mistaken transfers). Cannot touch reserves.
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
            // Never pull unsold inventory of a live (non-graduated) family token.
            TokenInfo storage info = tokens[token];
            require(
                info.tokenAddress == address(0) || info.liquidityMigrated,
                "active curve token"
            );
            require(IERC20(token).transfer(to, amount), "transfer failed");
        }
        emit Swept(token, to, amount);
    }

    /// @notice plain ETH donations become claimable platform fees
    ///         instead of being stuck forever.
    receive() external payable {
        totalFee += msg.value;
        emit NativeReceived(msg.sender, msg.value);
    }
}
