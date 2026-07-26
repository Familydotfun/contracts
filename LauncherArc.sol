// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title LauncherArc — USDC-native bonding-curve launch factory for Arc Network
/// @notice Deploys lightweight ERC20-like tokens and manages a constant-product style
///         curve in USDC (6 decimals). Tokens are non-transferable until the curve
///         graduates to a DEX (Uniswap V2 style). LP tokens are burned on graduation.
/// @dev Optimized for Circle Arc L1 where USDC is the native gas and primary reserve asset.

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IFamilyVault {
    function receiveEndowment(uint256 amount) external;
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

interface IUniswapV2Router02 {
    function addLiquidity(
        address tokenA,
        address tokenB,
        uint amountADesired,
        uint amountBDesired,
        uint amountAMin,
        uint amountBMin,
        address to,
        uint deadline
    ) external returns (uint amountA, uint amountB, uint liquidity);
    function factory() external pure returns (address);
}

interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address pair);
    function createPair(address tokenA, address tokenB) external returns (address pair);
}

interface IUniswapV2Pair {
    function transfer(address to, uint256 value) external returns (bool);
    function balanceOf(address owner) external view returns (uint256);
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

/// @notice Fixed-supply ERC20-like token. Entire supply minted once at construction to the factory.
///         No further minting. Transfers locked until factory enableTrading() at graduation.
contract LaunchToken {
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

    /// @param _totalSupply Fixed supply (18 decimals). Minted entirely to factory — never increases.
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

/// @notice Creates tokens and manages the USDC-native bonding curve until DEX migration.
/// @dev Trading fee is 1% of volume. Of that fee: 70% to creator, 30% to platform.
contract LauncherArcFactory is Ownable, ReentrancyGuard {
    struct TokenInfo {
        address creator;
        address feeRecipient;
        address tokenAddress;
        uint256 vReserveUsdc;
        uint256 vReserveToken;
        uint256 rReserveUsdc;
        int256 rReserveToken;
        bool liquidityMigrated;
        /// @notice Family endowment in basis points of total supply (100–500 = 1–5%).
        uint16 treasuryBps;
        /// @notice If true, creator fee share is sent to familyVault (not claimable by head).
        bool feesToVault;
        /// @notice Per-family vault (endowment + optional fees).
        address familyVault;
        /// @notice Absolute endowment token amount (immutable after launch).
        uint256 treasuryTokens;
    }

    mapping(address => TokenInfo) public tokens;
    /// @notice Accrued creator fee (USDC raw) per token — claimable by feeRecipient.
    mapping(address => uint256) public creatorFees;

    address public uniswapRouter;
    address public uniswapFactory;
    address public USDC;

    uint256 public V_USDC_RESERVE;
    uint256 public V_TOKEN_RESERVE;
    uint256 public R_TOKEN_RESERVE;
    uint256 public TRADE_FEE_BPS;
    /// @notice Share of the trading fee that goes to the creator (7000 = 70%).
    uint256 public CREATOR_FEE_SHARE_BPS;
    uint256 public BPS_DENOMINATOR;
    uint256 public LIQUIDITY_MIGRATION_FEE;
    uint256 public GRADUATION_USDC_THRESHOLD;
    /// @notice Accrued platform fee (USDC raw) — claimable by owner.
    uint256 public totalFee;

    /// @notice Fixed total supply (Pump.fun / Four.meme style): always 1B, 18 decimals.
    uint256 public constant DEFAULT_TOTAL_SUPPLY = 1_000_000_000 ether;
    /// @notice Tokens sold on the bonding curve (~79.31% — Pump.fun-compatible).
    uint256 public constant CURVE_SUPPLY = 793_100_000 ether;
    /// @notice Tokens reserved for DEX LP at graduation (~20.69%).
    uint256 public constant LP_RESERVE_SUPPLY = 206_900_000 ether;
    /// @notice Hard cap on trade fee (500 = 5%) — prevents owner fee-rug.
    uint256 public constant MAX_TRADE_FEE_BPS = 500;

    /// @notice External succession module (policy + inactive period live there).
    address public successionModule;
    /// @notice Launch fee + treasury bounds (swappable).
    address public launchPolicy;
    /// @notice Deploys FamilyVault per family (swappable implementation).
    address public vaultFactory;

    address public constant BURN_ADDRESS = 0x000000000000000000000000000000000000dEaD;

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
    event CurveBuy(address indexed token, address indexed buyer, uint256 amount, uint256 cost);
    event CurveSell(address indexed token, address indexed seller, uint256 amount, uint256 refund);
    event Graduated(address indexed token, address indexed pair, uint256 usdcAmount, uint256 tokenAmount, uint256 liquidity);
    event ClaimedFee(uint256 amount);
    event ClaimedCreatorFee(address indexed token, address indexed recipient, uint256 amount);
    event FeeSplit(address indexed token, uint256 platformShare, uint256 creatorShare);
    event SuccessionModuleUpdated(address indexed module);
    event LaunchPolicyUpdated(address indexed policy);
    event VaultFactoryUpdated(address indexed vaultFactory);

    /// @param _router Uniswap V2–compatible router on Arc.
    /// @param _usdc   USDC contract address on Arc (embedded at base layer).
    constructor(address _router, address _usdc) Ownable(msg.sender) {
        uniswapRouter = _router;
        USDC = _usdc;
        uniswapFactory = IUniswapV2Router02(_router).factory();

        // Virtual reserves calibrated so selling full CURVE_SUPPLY (793.1M of 1.073B virtual)
        // raises ~$25k:  remaining virtual tokens = 279.9M → raise ≈ vUsdc * (1073/279.9 - 1).
        // Old $15 virtual made any nontrivial initial buy request > inventory ("curve inventory").
        V_USDC_RESERVE = 8_822_300_000; // ~$8,822.30 USDC (6 decimals)
        V_TOKEN_RESERVE = 1_073_000_000 ether;
        R_TOKEN_RESERVE = 793_100_000 ether;
        TRADE_FEE_BPS = 100; // 1% fee in basis points
        CREATOR_FEE_SHARE_BPS = 7000; // 70% of fee → creator, 30% → platform
        BPS_DENOMINATOR = 10000;
        LIQUIDITY_MIGRATION_FEE = 18_000_000; // $18 in USDC (6 decimals)
        GRADUATION_USDC_THRESHOLD = 25_000_000_000; // $25,000 in USDC (6 decimals)
    }

    /// @dev Split fee: creator share → vault (if feesToVault) or accrues for head claim; rest → platform.
    function _distributeFee(address token, uint256 fee) internal {
        if (fee == 0) return;
        uint256 creatorShare = (fee * CREATOR_FEE_SHARE_BPS) / BPS_DENOMINATOR;
        uint256 platformShare = fee - creatorShare;
        TokenInfo storage info = tokens[token];
        if (creatorShare > 0) {
            if (info.feesToVault && info.familyVault != address(0)) {
                bool sent = IERC20(USDC).transfer(info.familyVault, creatorShare);
                require(sent, "vault fee transfer failed");
            } else {
                creatorFees[token] += creatorShare;
            }
        }
        if (platformShare > 0) {
            totalFee += platformShare;
        }
        emit FeeSplit(token, platformShare, creatorShare);
    }

    /// @dev Launch with fixed 1B supply (Pump.fun-style). No mint after creation.
    ///      ~793.1M sellable on curve; ~206.9M for LP + Family endowment (1–5%).
    /// @param usdcAmount Optional initial buy (does not include launchFee from policy).
    /// @param feeRecipient Head / succession recipient (0 = msg.sender). Used for claims when fees not to vault.
    /// @param totalSupply_ Pass 0 for 1B.
    /// @param treasuryBps Family endowment of total supply (bounds from launchPolicy).
    /// @param feesToVault If true, creator fee share is paid to FamilyVault automatically.
    /// @param salt CREATE2 salt — token address must start with 0xbaba (Family brand id).
    function launchToken(
        uint256 usdcAmount,
        string memory _name,
        string memory _symbol,
        address feeRecipient,
        uint256 totalSupply_,
        uint16 treasuryBps,
        bool feesToVault,
        bytes32 salt
    ) external nonReentrant {
        require(launchPolicy != address(0), "no launch policy");
        require(vaultFactory != address(0), "no vault factory");
        require(
            totalSupply_ == 0 || totalSupply_ == DEFAULT_TOTAL_SUPPLY,
            "supply fixed 1B"
        );
        IFamilyLaunchPolicy(launchPolicy).requireValidTreasuryBps(treasuryBps);
        uint256 fee = IFamilyLaunchPolicy(launchPolicy).launchFee();
        uint256 supply = DEFAULT_TOTAL_SUPPLY;
        uint256 treasuryTokens = (supply * uint256(treasuryBps)) / BPS_DENOMINATOR;
        require(treasuryTokens <= LP_RESERVE_SUPPLY, "treasury > LP reserve");

        uint256 totalPull = fee + usdcAmount;
        require(
            IERC20(USDC).transferFrom(msg.sender, address(this), totalPull),
            "USDC transfer failed"
        );
        totalFee += fee;

        LaunchToken token = new LaunchToken{salt: salt}(_name, _symbol, supply);
        address tokenAddr = address(token);
        require(_isBabaAddress(tokenAddr), "token must be 0xbaba");

        address vault = IFamilyVaultFactory(vaultFactory).createVault(
            tokenAddr,
            msg.sender,
            USDC
        );

        TokenInfo storage info = tokens[tokenAddr];
        info.creator = msg.sender;
        info.feeRecipient = feeRecipient == address(0) ? msg.sender : feeRecipient;
        info.tokenAddress = tokenAddr;
        info.rReserveUsdc = 0;
        info.rReserveToken = int256(CURVE_SUPPLY);
        info.vReserveUsdc = V_USDC_RESERVE;
        info.vReserveToken = V_TOKEN_RESERVE;
        info.treasuryBps = treasuryBps;
        info.feesToVault = feesToVault;
        info.familyVault = vault;
        info.treasuryTokens = treasuryTokens;

        if (usdcAmount > 0) {
            _initialBuyUsdcPulled(token, info, usdcAmount);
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

    /// @notice True if address starts with 0xbaba (Familycoin brand id).
    function _isBabaAddress(address a) internal pure returns (bool) {
        return (uint160(a) >> 144) == 0xbaba;
    }

    /// @notice Predict CREATE2 LaunchToken address for a salt + constructor args.
    /// @dev Off-chain miners use this (or the same formula) so launchToken reverts less.
    function predictTokenAddress(
        bytes32 salt,
        string memory _name,
        string memory _symbol,
        uint256 totalSupply_
    ) external view returns (address predicted) {
        uint256 supply = totalSupply_ == 0 ? DEFAULT_TOTAL_SUPPLY : totalSupply_;
        bytes memory initCode = abi.encodePacked(
            type(LaunchToken).creationCode,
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

    function headOf(address token) external view returns (address) {
        return tokens[token].feeRecipient;
    }

    function applySuccessionHead(address token, address newHead) external {
        require(msg.sender == successionModule, "only succession");
        require(tokens[token].tokenAddress != address(0), "Invalid token");
        require(newHead != address(0), "zero addr");
        tokens[token].feeRecipient = newHead;
    }

    function feesFrozen(address token) public view returns (bool) {
        if (successionModule == address(0)) return false;
        return IFamilySuccession(successionModule).feesFrozen(token);
    }

    /// @dev Initial buy when USDC is already held by the factory (launch fee path).
    function _initialBuyUsdcPulled(
        LaunchToken token,
        TokenInfo storage info,
        uint256 usdcAmount
    ) internal {
        uint256 fee = (usdcAmount * TRADE_FEE_BPS) / BPS_DENOMINATOR;
        uint256 netUsdcIn = usdcAmount - fee;

        (uint256 newUsdc, uint256 newTok) = _calculateReserveAfterBuy(
            info.vReserveUsdc,
            info.vReserveToken,
            netUsdcIn
        );
        uint256 tokensOut = info.vReserveToken - newTok;
        require(tokensOut > 0, "bad initial buy");
        require(
            info.rReserveToken >= int256(tokensOut),
            "initial buy too large"
        );
        info.vReserveUsdc = newUsdc;
        info.vReserveToken = newTok;
        info.rReserveUsdc = netUsdcIn;
        info.rReserveToken -= int256(tokensOut);
        require(token.transfer(msg.sender, tokensOut), "token transfer failed");
        _distributeFee(address(token), fee);
        emit CurveBuy(address(token), msg.sender, tokensOut, usdcAmount);
    }

    function _initialBuyUsdc(
        LaunchToken token,
        TokenInfo storage info,
        uint256 usdcAmount
    ) internal {
        uint256 fee = (usdcAmount * TRADE_FEE_BPS) / BPS_DENOMINATOR;
        uint256 netUsdcIn = usdcAmount - fee;
        require(IERC20(USDC).transferFrom(msg.sender, address(this), usdcAmount), "USDC transfer failed");

        (uint256 newUsdc, uint256 newTok) = _calculateReserveAfterBuy(
            info.vReserveUsdc,
            info.vReserveToken,
            netUsdcIn
        );
        uint256 tokensOut = info.vReserveToken - newTok;
        require(tokensOut > 0, "bad initial buy");
        require(
            info.rReserveToken >= int256(tokensOut),
            "initial buy too large"
        );
        info.vReserveUsdc = newUsdc;
        info.vReserveToken = newTok;
        info.rReserveUsdc = netUsdcIn;
        info.rReserveToken -= int256(tokensOut);
        require(token.transfer(msg.sender, tokensOut), "token transfer failed");
        _distributeFee(address(token), fee);
        emit CurveBuy(address(token), msg.sender, tokensOut, usdcAmount);
    }

    /// @dev Buy from curve — transfers fixed-supply inventory from factory (no mint).
    /// @param minTokensOut Minimum tokens expected (slippage / sandwich protection). Pass 0 to skip.
    function buyToken(address _token, uint256 usdcAmount, uint256 minTokensOut) external nonReentrant {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(usdcAmount > 0, "Must send USDC");
        require(!info.liquidityMigrated, "Trading moved to DEX");

        uint256 fee = (usdcAmount * TRADE_FEE_BPS) / BPS_DENOMINATOR;
        uint256 netUsdcIn = usdcAmount - fee;

        bool pulled = IERC20(USDC).transferFrom(msg.sender, address(this), usdcAmount);
        require(pulled, "USDC transfer failed");

        (uint256 newReserveUsdc, uint256 newReserveToken) = _calculateReserveAfterBuy(
            info.vReserveUsdc,
            info.vReserveToken,
            netUsdcIn
        );

        uint256 tokensOut = info.vReserveToken - newReserveToken;
        require(tokensOut > 0, "Slippage: zero tokens out");
        require(tokensOut >= minTokensOut, "slippage: minTokensOut");
        require(info.rReserveToken >= int256(tokensOut), "not enough on curve");

        // Effects before token out
        info.vReserveUsdc = newReserveUsdc;
        info.vReserveToken = newReserveToken;
        info.rReserveUsdc += netUsdcIn;
        info.rReserveToken -= int256(tokensOut);
        _distributeFee(_token, fee);

        LaunchToken token = LaunchToken(_token);
        require(token.balanceOf(address(this)) >= tokensOut, "insufficient inventory");
        require(token.transfer(msg.sender, tokensOut), "token transfer failed");

        emit CurveBuy(_token, msg.sender, tokensOut, usdcAmount);

        // Auto-graduate when threshold met (permissionless; matches Pump.fun / Four.meme)
        if (info.rReserveUsdc >= GRADUATION_USDC_THRESHOLD) {
            _graduate(_token, info);
        }
    }

    function _calculateReserveAfterBuy(
        uint256 reserveUsdc,
        uint256 reserveToken,
        uint256 usdcIn
    ) internal pure returns (uint256, uint256) {
        uint256 newReserveUsdc = usdcIn + reserveUsdc;
        uint256 newReserveToken = (reserveUsdc * reserveToken) / newReserveUsdc;
        return (newReserveUsdc, newReserveToken);
    }

    /// @param minUsdcOut Minimum USDC expected after fee (slippage protection). Pass 0 to skip.
    function sellToken(address _token, uint256 tokenAmount, uint256 minUsdcOut) external nonReentrant {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(tokenAmount > 0, "Amount must be greater than 0");
        require(!info.liquidityMigrated, "Trading moved to DEX");

        uint256 newReserveToken = info.vReserveToken + tokenAmount;
        uint256 newReserveUsdc = (info.vReserveUsdc * info.vReserveToken) / newReserveToken;

        uint256 grossUsdcOut = info.vReserveUsdc - newReserveUsdc;
        uint256 fee = (grossUsdcOut * TRADE_FEE_BPS) / BPS_DENOMINATOR;
        uint256 netUsdcOut = grossUsdcOut - fee;

        require(grossUsdcOut > 0 && grossUsdcOut <= info.rReserveUsdc, "Insufficient USDC in contract");
        require(netUsdcOut >= minUsdcOut, "slippage: minUsdcOut");

        bool success = IERC20(_token).transferFrom(msg.sender, address(this), tokenAmount);
        require(success, "Transfer failed");

        info.vReserveUsdc = newReserveUsdc;
        info.vReserveToken = newReserveToken;
        info.rReserveUsdc -= grossUsdcOut;
        info.rReserveToken += int256(tokenAmount);
        _distributeFee(_token, fee);

        bool refunded = IERC20(USDC).transfer(msg.sender, netUsdcOut);
        require(refunded, "USDC refund failed");

        emit CurveSell(_token, msg.sender, tokenAmount, netUsdcOut);
    }

    /// @notice Permissionless graduation when curve threshold is met (Pump.fun / Four.meme style).
    function graduateToken(address _token) external nonReentrant {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(!info.liquidityMigrated, "Already graduated");
        require(info.rReserveUsdc >= GRADUATION_USDC_THRESHOLD, "Curve not full");
        _graduate(_token, info);
    }

    /// @dev Internal graduate: settle Family endowment → vault, unlock trading, seed DEX LP, burn LP.
    function _graduate(address _token, TokenInfo storage info) internal {
        if (info.liquidityMigrated) return;
        require(info.rReserveUsdc >= GRADUATION_USDC_THRESHOLD, "Curve not full");

        LaunchToken token = LaunchToken(_token);

        // Mark first so nested paths cannot re-graduate
        info.liquidityMigrated = true;

        // 1. Unlock transfers
        token.enableTrading();

        // 2. Settle Family endowment into vault (carved from factory inventory; non-sellable)
        uint256 factoryTokenBalance = token.balanceOf(address(this));
        uint256 endow = info.treasuryTokens;
        if (endow > 0 && info.familyVault != address(0)) {
            require(factoryTokenBalance >= endow, "endowment inventory");
            bool sent = token.transfer(info.familyVault, endow);
            require(sent, "endowment transfer failed");
            IFamilyVault(info.familyVault).receiveEndowment(endow);
            factoryTokenBalance -= endow;
            emit EndowmentSettled(_token, info.familyVault, endow);
        }

        // 3. Remaining inventory + raised USDC → DEX
        require(factoryTokenBalance > 0, "no tokens for LP");
        uint256 usdcForLP = info.rReserveUsdc;
        require(IERC20(USDC).balanceOf(address(this)) >= usdcForLP, "insufficient USDC for LP");
        info.rReserveUsdc = 0;

        // 4. Approve router
        token.approve(uniswapRouter, factoryTokenBalance);
        IERC20(USDC).approve(uniswapRouter, usdcForLP);

        // 5. Add liquidity (USDC / Token)
        (uint amountToken, uint amountUsdc, uint liquidity) = IUniswapV2Router02(uniswapRouter).addLiquidity(
            _token,
            USDC,
            factoryTokenBalance,
            usdcForLP,
            0,
            0,
            address(this),
            block.timestamp + 300
        );

        // 6. Burn LP (permanent lock — no LP rug)
        address pair = IUniswapV2Factory(uniswapFactory).getPair(_token, USDC);
        require(pair != address(0), "pair missing");
        IUniswapV2Pair(pair).transfer(BURN_ADDRESS, liquidity);

        emit Graduated(_token, pair, amountUsdc, amountToken, liquidity);
    }

    function updateReserves(
        uint256 _vUsdcReserve,
        uint256 _vTokenReserve,
        uint256 _rTokenReserve
    ) external onlyOwner {
        V_USDC_RESERVE = _vUsdcReserve;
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

    function updateLiquidityMigrationFee(uint256 value) external onlyOwner {
        LIQUIDITY_MIGRATION_FEE = value;
    }

    function updateGraduationThreshold(uint256 value) external onlyOwner {
        GRADUATION_USDC_THRESHOLD = value;
    }

    /// @notice Platform owner claims accrued protocol share of fees.
    function claimFee(address to) external onlyOwner nonReentrant {
        require(to != address(0), "zero addr");
        uint256 feeAmount = totalFee;
        require(feeAmount > 0, "no fees");
        totalFee = 0;
        bool sent = IERC20(USDC).transfer(to, feeAmount);
        require(sent, "USDC fee transfer failed");
        emit ClaimedFee(feeAmount);
    }

    /// @notice Current head claims accrued creator share. Frozen during succession.
    function claimCreatorFees(address _token) external nonReentrant {
        TokenInfo storage info = tokens[_token];
        require(info.tokenAddress != address(0), "Invalid token");
        require(!feesFrozen(_token), "fees frozen");
        address recipient = info.feeRecipient;
        require(msg.sender == recipient, "not head");

        uint256 amount = creatorFees[_token];
        require(amount > 0, "no fees");
        creatorFees[_token] = 0;

        if (successionModule != address(0)) {
            IFamilySuccession(successionModule).noteHeadAction(_token);
        }

        bool sent = IERC20(USDC).transfer(recipient, amount);
        require(sent, "USDC transfer failed");
        emit ClaimedCreatorFee(_token, recipient, amount);
    }
}
