// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title grokfix — LauncherFactory with security fixes (audit P0–P2)
/// @notice Fixed-supply bonding curve → Uniswap V3 graduation.
/// @dev Unified Grok+Kimi plan, plus polish pulled from kimifix.sol:
///      - P0: never mint into pre-existing V3 pool; hard initialize; real sqrtPriceX96;
///        0.5% mint mins; GraduationDust event (sweep leftovers)
///      - P1: soft vault fee/endowment; hybrid head sync (hard locker, soft vault + resync);
///        optional minTokensOut on launch; Pausable entry points
///      - P2: donations → totalFee; guarded sweep; name/symbol length+charset; CEI on sell;
///        LIQUIDITY_MIGRATION_FEE removed (was dead)
/// @custom:audit docs/auditgrok.md + auditkimi.md §7

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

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

    function safeTransferFrom(address from, address to, uint256 tokenId) external;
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
    function transferFrom(
        address from,
        address to,
        uint256 value
    ) external returns (bool);
}

/// @notice Fixed-supply ERC20-like token. Entire supply minted once to the factory.
///         No further minting. Transfers locked until enableTrading() at graduation.
contract GrokFixLaunchToken {
    string public name;
    string public symbol;
    uint8 public decimals = 18;
    uint256 public immutable totalSupply;
    address public factory;
    bool public tradingEnabled;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(
        address indexed owner,
        address indexed spender,
        uint256 value
    );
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

    function transferFrom(
        address from,
        address to,
        uint256 amount
    ) external returns (bool) {
        _checkTransfer(from, to);
        require(balanceOf[from] >= amount, "Insufficient balance");
        require(
            allowance[from][msg.sender] >= amount,
            "Insufficient allowance"
        );
        balanceOf[from] -= amount;
        allowance[from][msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

/// @notice Creates tokens and manages the launch bonding curve until DEX migration.
/// @dev Trading fee is 1% of volume. Of that fee: 70% to creator, 30% to platform.
contract GrokFixLauncherFactory is Ownable, ReentrancyGuard, Pausable {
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
    int24 public constant TICK_SPACING = 200;
    int24 public constant MIN_TICK = -887200;
    int24 public constant MAX_TICK = 887200;

    uint256 public V_ETH_RESERVE;
    uint256 public V_TOKEN_RESERVE;
    uint256 public R_TOKEN_RESERVE;
    uint256 public TRADE_FEE_BPS;
    /// @notice Share of the bonding-curve trading fee that goes to the creator (7000 = 70%).
    uint256 public CREATOR_FEE_SHARE_BPS;
    uint256 public BPS_DENOMINATOR;
    uint256 public GRADUATION_ETH_THRESHOLD;
    /// @notice Accrued platform fee (wei) — claimable by owner.
    uint256 public totalFee;

    /// @dev Legacy alias — prefer swapRouter
    address public uniswapRouter;

    /// @notice Fixed total supply (Pump.fun style): always 1B, 18 decimals.
    uint256 public constant DEFAULT_TOTAL_SUPPLY = 1_000_000_000 ether;
    uint256 public constant CURVE_SUPPLY = 793_100_000 ether;
    uint256 public constant LP_RESERVE_SUPPLY = 206_900_000 ether;
    /// @notice Hard cap on trade fee (500 = 5%) — prevents owner fee-rug.
    uint256 public constant MAX_TRADE_FEE_BPS = 500;

    /// @notice External succession module (policy + inactive period live there).
    address public successionModule;
    /// @notice Launch fee + treasury bounds (swappable).
    address public launchPolicy;
    /// @notice Deploys FamilyVault per family (swappable implementation).
    address public vaultFactory;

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
    event CurveBuy(
        address indexed token,
        address indexed buyer,
        uint256 amount,
        uint256 cost
    );
    event CurveSell(
        address indexed token,
        address indexed seller,
        uint256 amount,
        uint256 refund
    );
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
    event ClaimedFee(uint256 amount);
    event ClaimedCreatorFee(address indexed token, address indexed recipient, uint256 amount);
    event FeeSplit(address indexed token, uint256 platformShare, uint256 creatorShare);
    event SuccessionModuleUpdated(address indexed module);
    event LaunchPolicyUpdated(address indexed policy);
    event VaultFactoryUpdated(address indexed vaultFactory);
    event LpLockerUpdated(address indexed locker);
    event DexInfraUpdated(address positionManager, address swapRouter, address factoryV3);
    event VaultPayoutFailed(address indexed token, address indexed vault, uint256 amount);
    event EndowmentPending(address indexed token, address indexed vault, uint256 amount);
    event HeadSyncFailed(address indexed token, address indexed target);
    event NativeDonated(address indexed from, uint256 amount);
    event StuckSwept(address indexed token, address indexed to, uint256 amount);
    /// @notice Leftover assets after graduation mint (sweepable via sweepStuck).
    event GraduationDust(
        address indexed token,
        uint256 leftoverTokens,
        uint256 leftoverWeth
    );

    /// @notice Max mint slippage at graduation (50 = 0.5%). Same-tx self-init → tight OK.
    uint256 public constant GRAD_MINT_SLIPPAGE_BPS = 50;

    /// @notice Incremental locked ETH: Σ rReserveEth (for safe sweeps).
    uint256 public sumRReserveEth;
    /// @notice Incremental locked ETH: Σ creatorFees[token].
    uint256 public sumCreatorFees;
    /// @notice True if locker/vault head sync failed after succession (vault soft path).
    mapping(address => bool) public headSyncPending;
    /// @notice Endowment tokens sitting in vault (or factory) if receiveEndowment failed.
    mapping(address => uint256) public pendingEndowment;

    /// @param _positionManager Uniswap V3 NonfungiblePositionManager (or mock)
    /// @param _swapRouter Uniswap V3 SwapRouter (or mock)
    /// @param _factoryV3 Uniswap V3 factory (or mock)
    /// @param _weth WETH9
    /// @param _lpLocker FamilyLpLocker
    constructor(
        address _positionManager,
        address _swapRouter,
        address _factoryV3,
        address _weth,
        address _lpLocker
    ) Ownable(msg.sender) {
        require(_positionManager != address(0) && _swapRouter != address(0), "dex=0");
        require(_factoryV3 != address(0) && _weth != address(0), "dex2=0");
        require(_lpLocker != address(0), "locker=0");
        positionManager = _positionManager;
        swapRouter = _swapRouter;
        uniswapRouter = _swapRouter;
        uniswapFactory = _factoryV3;
        WETH = _weth;
        lpLocker = _lpLocker;

        // Virtual reserves calibrated so full CURVE_SUPPLY (793.1M) raises ~10 ETH.
        V_ETH_RESERVE = 353 ether / 100; // 3.53 ETH
        V_TOKEN_RESERVE = 1_073_000_000 ether;
        R_TOKEN_RESERVE = 793_100_000 ether;
        TRADE_FEE_BPS = 100; // 1% fee in basis points
        CREATOR_FEE_SHARE_BPS = 7000; // bonding: 70% creator, 30% platform
        BPS_DENOMINATOR = 10000;
        GRADUATION_ETH_THRESHOLD = 45 ether / 10; // 4.5 ETH
    }

    /// @notice Pause/unpause user entry (launch window / incident response).
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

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

    function _distributeFee(address token, uint256 fee) internal {
        if (fee == 0) return;
        uint256 creatorShare = (fee * CREATOR_FEE_SHARE_BPS) / BPS_DENOMINATOR;
        uint256 platformShare = fee - creatorShare;
        TokenInfo storage info = tokens[token];
        if (creatorShare > 0) {
            // During succession: creator share goes to Family Vault (not frozen / not head claim).
            // Also flush any pending personal accrual into the vault.
            bool inSuccession = feesFrozen(token);
            address vault = info.familyVault;
            if (inSuccession && vault != address(0)) {
                uint256 pending = creatorFees[token];
                if (pending > 0) {
                    creatorFees[token] = 0;
                    sumCreatorFees -= pending;
                    creatorShare += pending;
                }
                _payoutCreatorToVaultOrAccrue(token, vault, creatorShare);
            } else if (info.feesToVault && vault != address(0)) {
                _payoutCreatorToVaultOrAccrue(token, vault, creatorShare);
            } else {
                creatorFees[token] += creatorShare;
                sumCreatorFees += creatorShare;
            }
        }
        if (platformShare > 0) {
            totalFee += platformShare;
        }
        emit FeeSplit(token, platformShare, creatorShare);
    }

    /// @dev Soft vault payout: never revert trading if vault receive() fails.
    function _payoutCreatorToVaultOrAccrue(
        address token,
        address vault,
        uint256 amount
    ) internal {
        if (amount == 0) return;
        (bool ok, ) = vault.call{value: amount}("");
        if (!ok) {
            creatorFees[token] += amount;
            sumCreatorFees += amount;
            emit VaultPayoutFailed(token, vault, amount);
        }
    }

    /// @dev Launch fixed 1B. Endowment % from launchPolicy; vault from vaultFactory.
    ///      msg.value = launchFee + optional initial buy ETH.
    /// @param salt CREATE2 salt — token address must start with 0xbaba (Family brand id).
    /// @param minTokensOut Min tokens for optional initial buy (0 = skip check). Same-tx; defense-in-depth.
    function launchToken(
        string memory _name,
        string memory _symbol,
        address feeRecipient,
        uint256 totalSupply_,
        uint16 treasuryBps,
        bool feesToVault,
        bytes32 salt,
        uint256 minTokensOut
    ) external payable nonReentrant whenNotPaused {
        require(launchPolicy != address(0), "no launch policy");
        require(vaultFactory != address(0), "no vault factory");
        require(
            totalSupply_ == 0 || totalSupply_ == DEFAULT_TOTAL_SUPPLY,
            "supply fixed 1B"
        );
        _requireValidNameSymbol(_name, _symbol);
        IFamilyLaunchPolicy(launchPolicy).requireValidTreasuryBps(treasuryBps);
        uint256 fee = IFamilyLaunchPolicy(launchPolicy).launchFee();
        require(msg.value >= fee, "launch fee");
        uint256 supply = DEFAULT_TOTAL_SUPPLY;
        uint256 treasuryTokens = (supply * uint256(treasuryBps)) / BPS_DENOMINATOR;
        require(treasuryTokens <= LP_RESERVE_SUPPLY, "treasury > LP reserve");

        totalFee += fee;
        uint256 buyValue = msg.value - fee;

        GrokFixLaunchToken token = new GrokFixLaunchToken{salt: salt}(_name, _symbol, supply);
        address tokenAddr = address(token);
        require(_isBabaAddress(tokenAddr), "token must be 0xbaba");
        address vault = IFamilyVaultFactory(vaultFactory).createVault(
            tokenAddr,
            msg.sender,
            address(0)
        );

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

        if (buyValue > 0) {
            _initialBuyEth(token, info, buyValue, minTokensOut);
        }
        info.liquidityMigrated = false;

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

    function _requireValidNameSymbol(
        string memory _name,
        string memory _symbol
    ) internal pure {
        bytes memory n = bytes(_name);
        bytes memory s = bytes(_symbol);
        require(n.length > 0 && n.length <= 32, "bad name len");
        require(s.length > 0 && s.length <= 11, "bad symbol len");
        for (uint256 i = 0; i < n.length; i++) {
            require(n[i] >= 0x20 && n[i] <= 0x7e, "name charset");
        }
        for (uint256 i = 0; i < s.length; i++) {
            require(s[i] >= 0x20 && s[i] <= 0x7e, "symbol charset");
        }
    }

    /// @notice True if address starts with 0xbaba (Familycoin brand id).
    function _isBabaAddress(address a) internal pure returns (bool) {
        return (uint160(a) >> 144) == 0xbaba;
    }

    /// @notice Predict CREATE2 GrokFixLaunchToken address for a salt + constructor args.
    function predictTokenAddress(
        bytes32 salt,
        string memory _name,
        string memory _symbol,
        uint256 totalSupply_
    ) external view returns (address predicted) {
        uint256 supply = totalSupply_ == 0 ? DEFAULT_TOTAL_SUPPLY : totalSupply_;
        bytes memory initCode = abi.encodePacked(
            type(GrokFixLaunchToken).creationCode,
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

    /// @notice Wire / swap succession module (period + policy live on the module).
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

    /// @notice Only the succession module may reassign the head.
    /// @dev Hybrid: hard-fail locker update post-grad (DEX fee integrity);
    ///      soft vault setHead + headSyncPending (succession not DoS'd by vault).
    function applySuccessionHead(address token, address newHead) external {
        require(msg.sender == successionModule, "only succession");
        require(tokens[token].tokenAddress != address(0), "Invalid token");
        require(newHead != address(0), "zero addr");
        tokens[token].feeRecipient = newHead;
        // DEX fees: hard require if graduated (wrong head = stolen fee stream)
        if (lpLocker != address(0) && tokens[token].liquidityMigrated) {
            IFamilyLpLocker(lpLocker).updateFeeRecipient(token, newHead);
        }
        // Vault: soft — mark pending for resyncHead
        address vault = tokens[token].familyVault;
        if (vault != address(0)) {
            try IFamilyVault(vault).setHead(newHead) {
                // ok
            } catch {
                headSyncPending[token] = true;
                emit HeadSyncFailed(token, vault);
            }
        }
    }

    /// @notice Permissionless retry of vault head sync after soft failure.
    /// @dev Locker is hard-synced in applySuccessionHead; this only retries vault.
    function resyncHead(address token) external {
        require(tokens[token].tokenAddress != address(0), "Invalid token");
        require(headSyncPending[token], "no pending");
        address newHead = tokens[token].feeRecipient;
        address vault = tokens[token].familyVault;
        require(vault != address(0), "no vault");
        IFamilyVault(vault).setHead(newHead);
        headSyncPending[token] = false;
    }

    /// @notice Whether fee claims are frozen (delegates to succession module).
    function feesFrozen(address token) public view returns (bool) {
        if (successionModule == address(0)) return false;
        return IFamilySuccession(successionModule).feesFrozen(token);
    }

    function _initialBuyEth(
        GrokFixLaunchToken token,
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
        require(
            info.rReserveToken >= int256(tokensOut),
            "initial buy too large"
        );
        info.vReserveEth = newEth;
        info.vReserveToken = newTok;
        info.rReserveEth = netEthIn;
        sumRReserveEth += netEthIn;
        info.rReserveToken -= int256(tokensOut);
        require(token.transfer(msg.sender, tokensOut), "token transfer failed");
        _distributeFee(address(token), fee);
        emit CurveBuy(address(token), msg.sender, tokensOut, ethAmount);
    }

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

        uint256 fee = (msg.value * TRADE_FEE_BPS) / BPS_DENOMINATOR;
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
        sumRReserveEth += netEthIn;
        info.rReserveToken -= int256(tokensOut);
        _distributeFee(_token, fee);

        GrokFixLaunchToken token = GrokFixLaunchToken(_token);
        require(token.balanceOf(address(this)) >= tokensOut, "insufficient inventory");
        require(token.transfer(msg.sender, tokensOut), "token transfer failed");

        emit CurveBuy(_token, msg.sender, tokensOut, msg.value);

        // Auto-graduate when threshold met (safe only with P0 pool ownership + mins)
        if (info.rReserveEth >= GRADUATION_ETH_THRESHOLD) {
            _graduate(_token, info);
        }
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
    function sellToken(
        address _token,
        uint256 tokenAmount,
        uint256 minEthOut
    ) external nonReentrant whenNotPaused {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(tokenAmount > 0, "Amount must be greater than 0");
        require(!info.liquidityMigrated, "Trading moved to DEX");

        uint256 newReserveToken = info.vReserveToken + tokenAmount;
        uint256 newReserveEth = (info.vReserveEth * info.vReserveToken) /
            newReserveToken;

        uint256 grossEthOut = info.vReserveEth - newReserveEth;
        uint256 fee = (grossEthOut * TRADE_FEE_BPS) / BPS_DENOMINATOR;
        uint256 netEthOut = grossEthOut - fee;

        require(
            grossEthOut > 0 && grossEthOut <= info.rReserveEth,
            "Insufficient native in contract"
        );
        require(netEthOut >= minEthOut, "slippage: minEthOut");

        // Effects first (strict CEI; GrokFixLaunchToken is hookless)
        info.vReserveEth = newReserveEth;
        info.vReserveToken = newReserveToken;
        info.rReserveEth -= grossEthOut;
        sumRReserveEth -= grossEthOut;
        info.rReserveToken += int256(tokenAmount);
        _distributeFee(_token, fee);

        bool success = IERC20(_token).transferFrom(
            msg.sender,
            address(this),
            tokenAmount
        );
        require(success, "Transfer failed");

        _safeTransferETH(msg.sender, netEthOut);

        emit CurveSell(_token, msg.sender, tokenAmount, netEthOut);
    }

    /// @notice Permissionless graduation when curve threshold is met (Pump.fun / Four.meme style).
    function graduateToken(address _token) external nonReentrant whenNotPaused {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(!info.liquidityMigrated, "Already graduated");
        require(info.rReserveEth >= GRADUATION_ETH_THRESHOLD, "Curve not full");
        _graduate(_token, info);
    }

    /// @dev Graduate: settle endowment → vault, unlock trading, seed Uniswap V3 1% pool,
    ///      lock position NFT for ~10 years (fees: 40% vault / 30% protocol / 30% creator).
    /// @dev P0 security: never use a pre-existing pool; hard init; real price; mint mins.
    function _graduate(address _token, TokenInfo storage info) internal {
        if (info.liquidityMigrated) return;
        require(info.rReserveEth >= GRADUATION_ETH_THRESHOLD, "Curve not full");

        GrokFixLaunchToken token = GrokFixLaunchToken(_token);
        info.liquidityMigrated = true;
        token.enableTrading();

        uint256 factoryTokenBalance = token.balanceOf(address(this));
        uint256 endow = info.treasuryTokens;
        address vault = info.familyVault;
        if (endow > 0 && vault != address(0)) {
            require(factoryTokenBalance >= endow, "endowment inventory");
            bool sent = token.transfer(vault, endow);
            require(sent, "endowment transfer failed");
            factoryTokenBalance -= endow;
            // Soft: do not brick graduation if vault bookkeeping reverts
            try IFamilyVault(vault).receiveEndowment(endow) {
                emit EndowmentSettled(_token, vault, endow);
            } catch {
                pendingEndowment[_token] = endow;
                emit EndowmentPending(_token, vault, endow);
            }
        }

        require(factoryTokenBalance > 0, "no tokens for LP");
        uint256 ethForLP = info.rReserveEth;
        require(address(this).balance >= ethForLP, "insufficient eth for LP");
        info.rReserveEth = 0;
        sumRReserveEth -= ethForLP;

        // Wrap ETH → WETH for V3
        IWETH(WETH).deposit{value: ethForLP}();

        (address token0, address token1) = _token < WETH ? (_token, WETH) : (WETH, _token);
        uint256 amount0 = _token < WETH ? factoryTokenBalance : ethForLP;
        uint256 amount1 = _token < WETH ? ethForLP : factoryTokenBalance;

        // P0: refuse stranger pools (Four.meme-class attack + uninit DoS)
        address existing = IUniswapV3Factory(uniswapFactory).getPool(
            _token,
            WETH,
            POOL_FEE
        );
        require(existing == address(0), "pool exists: unsafe");

        address pool = IUniswapV3Factory(uniswapFactory).createPool(
            _token,
            WETH,
            POOL_FEE
        );
        // price = token1/token0 in raw units
        uint160 sqrtPriceX96 = _sqrtPriceX96(amount0, amount1);
        IUniswapV3PoolMinimal(pool).initialize(sqrtPriceX96); // hard require

        token.approve(positionManager, factoryTokenBalance);
        IWETH(WETH).approve(positionManager, ethForLP);

        uint256 amount0Min = amount0 -
            (amount0 * GRAD_MINT_SLIPPAGE_BPS) /
            BPS_DENOMINATOR;
        uint256 amount1Min = amount1 -
            (amount1 * GRAD_MINT_SLIPPAGE_BPS) /
            BPS_DENOMINATOR;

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
                amount0Min: amount0Min,
                amount1Min: amount1Min,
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

        info.dexPool = pool;
        info.positionTokenId = tokenId;
        info.lpUnlockTime = uint64(block.timestamp + 3650 days);

        // Leftovers (rounding) — sweepable via sweepStuck (do not brick graduation)
        uint256 leftoverTok = token.balanceOf(address(this));
        uint256 leftoverWeth = IWETH(WETH).balanceOf(address(this));
        if (leftoverTok > 0 || leftoverWeth > 0) {
            emit GraduationDust(_token, leftoverTok, leftoverWeth);
        }

        emit Graduated(_token, pool, ethForLP, factoryTokenBalance, uint256(liquidity));
        emit GraduatedV3(_token, pool, tokenId, info.lpUnlockTime, a0, a1);
    }

    /// @dev sqrtPriceX96 = sqrt(amount1/amount0) * 2^96 (Uniswap V3 convention).
    ///      amount0/amount1 already ordered as token0/token1.
    function _sqrtPriceX96(
        uint256 amount0,
        uint256 amount1
    ) internal pure returns (uint160) {
        require(amount0 > 0 && amount1 > 0, "bad amounts");
        // ratioX192 = amount1/amount0 * 2^192; sqrt → amount1/amount0 * 2^96
        uint256 ratioX192 = Math.mulDiv(amount1, uint256(1) << 192, amount0);
        uint256 sqrt_ = Math.sqrt(ratioX192);
        require(sqrt_ <= type(uint160).max, "price overflow");
        require(sqrt_ > 0, "price zero");
        return uint160(sqrt_);
    }

    function _safeTransferETH(address to, uint256 amount) internal {
        (bool ok, ) = to.call{value: amount}("");
        require(ok, "ETH transfer failed");
    }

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

    // LIQUIDITY_MIGRATION_FEE removed (was never charged in original; not reintroduced)

    function updateGraduationThreshold(uint256 value) external onlyOwner {
        GRADUATION_ETH_THRESHOLD = value;
    }

    /// @notice Platform owner claims accrued protocol share of fees.
    function claimFee(address to) external onlyOwner nonReentrant {
        require(to != address(0), "zero addr");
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
        sumCreatorFees -= amount;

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
        sumCreatorFees -= amount;
        _payoutCreatorToVaultOrAccrue(_token, vault, amount);
        if (creatorFees[_token] == 0) {
            // paid successfully (not re-accrued)
            emit ClaimedCreatorFee(_token, vault, amount);
        }
    }

    /// @notice Retry vault endowment bookkeeping after soft failure at graduation.
    function settleEndowment(address _token) external {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        uint256 amount = pendingEndowment[_token];
        require(amount > 0, "no pending");
        address vault = info.familyVault;
        require(vault != address(0), "no vault");
        IFamilyVault(vault).receiveEndowment(amount);
        pendingEndowment[_token] = 0;
        emit EndowmentSettled(_token, vault, amount);
    }

    /// @dev Locked native ETH that must not be swept.
    function _lockedEth() internal view returns (uint256) {
        return sumRReserveEth + totalFee + sumCreatorFees;
    }

    /// @notice Recover non-reserve assets only (owner / multisig).
    function sweepStuck(
        address token,
        address to,
        uint256 amount
    ) external onlyOwner nonReentrant {
        require(to != address(0), "zero addr");
        require(amount > 0, "zero amount");
        if (token == address(0)) {
            uint256 locked_ = _lockedEth();
            require(address(this).balance >= locked_ + amount, "touches reserves");
            _safeTransferETH(to, amount);
        } else {
            // Do not sweep active curve inventory for non-graduated families
            if (tokens[token].tokenAddress != address(0)) {
                require(tokens[token].liquidityMigrated, "active curve token");
            }
            require(IERC20(token).transfer(to, amount), "transfer failed");
        }
        emit StuckSwept(token, to, amount);
    }

    receive() external payable {
        // Donations become platform fees (not stuck, not curve reserve)
        totalFee += msg.value;
        emit NativeDonated(msg.sender, msg.value);
    }
}
