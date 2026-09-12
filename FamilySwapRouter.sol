// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IWETH is IERC20 {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

interface IV2Router {
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);

    function swapExactETHForTokens(
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external payable returns (uint256[] memory amounts);

    function swapExactTokensForETH(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
}

interface IFeeSplitter {
    function depositFees(
        address feeToken,
        address familyToken,
        uint256 headAmount,
        uint256 vaultAmount,
        uint256 platformAmount
    ) external;
}

/// @title FamilySwapRouter
/// @notice Chain-agnostic swap wrapper that takes a configurable Family fee from
///         the input and routes the remainder through Uniswap V2/V3 (or any
///         compatible fork such as PancakeSwap). Supports native ETH/WETH wrapping.
/// @dev Fee splits follow the ExternalTokenSwapRouter semantics:
///      COMMUNITY: 40% head / 30% vault / 30% platform
///      PLATFORM:  0% head  / 30% vault / 70% platform
contract FamilySwapRouter is Ownable, ReentrancyGuard {
    uint256 public feeBps;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    /// @notice Hard cap on the owner-settable fee (5%).
    uint256 public constant MAX_FEE_BPS = 500;

    /// @notice Uniswap V3 / SwapRouter02 compatible router.
    ISwapRouter02 public immutable swapRouter02;
    /// @notice Uniswap V2 compatible router (PancakeSwap, Sushi, etc.).
    IV2Router public immutable v2Router;
    /// @notice Family fee splitter that records head/vault/platform shares.
    IFeeSplitter public immutable feeSplitter;
    /// @notice Wrapped native token for this chain.
    IWETH public immutable weth;

    enum Origin {
        COMMUNITY, // external community token: 40/30/30
        PLATFORM // platform-curated token: 0/30/70
    }

    enum DexKind {
        V2,
        V3
    }

    event FeeBpsUpdated(uint256 oldFeeBps, uint256 newFeeBps);
    event Swap(
        address indexed tokenIn,
        address indexed tokenOut,
        address indexed familyToken,
        uint256 amountIn,
        uint256 amountOut,
        uint256 feeAmount,
        Origin origin,
        DexKind dexKind
    );

    error ZeroAddress();
    error ZeroAmount();
    error ZeroFee();
    error FeeTooHigh();
    error ExcessiveFee();
    error FeeTransferFailed();
    error ApprovalFailed();
    error SwapFailed();
    error InvalidPath();
    error NativeNotSupported();
    error DeadlineExpired();

    constructor(
        address _swapRouter02,
        address _v2Router,
        address _feeSplitter,
        address _weth,
        uint256 _feeBps
    ) Ownable(msg.sender) {
        if (
            _swapRouter02 == address(0) ||
            _feeSplitter == address(0) ||
            _weth == address(0)
        ) revert ZeroAddress();
        if (_feeBps > MAX_FEE_BPS) revert FeeTooHigh();

        swapRouter02 = ISwapRouter02(_swapRouter02);
        // V2 router is optional (chains without a V2 fork can use V3 only).
        v2Router = IV2Router(_v2Router);
        feeSplitter = IFeeSplitter(_feeSplitter);
        weth = IWETH(_weth);
        feeBps = _feeBps;
    }

    /// @notice Owner can update the Family fee. Capped at MAX_FEE_BPS; must be
    ///         non-zero or every swap reverts in _splitFee.
    function setFeeBps(uint256 _feeBps) external onlyOwner {
        if (_feeBps == 0) revert ZeroFee();
        if (_feeBps > MAX_FEE_BPS) revert FeeTooHigh();
        uint256 old = feeBps;
        feeBps = _feeBps;
        emit FeeBpsUpdated(old, _feeBps);
    }

    // ============================================================
    // V3 single-hop
    // ============================================================

    /// @notice Swap an exact amount of ERC-20 tokenIn for as much tokenOut as
    ///         possible through a V3 pool, taking the Family fee first.
    function exactInputSingleWithFee(
        address tokenIn,
        address tokenOut,
        address familyToken,
        uint24 fee,
        uint256 amountIn,
        uint256 amountOutMinimum,
        uint160 sqrtPriceLimitX96,
        Origin origin
    ) external nonReentrant returns (uint256 amountOut) {
        if (tokenIn == address(0) || tokenOut == address(0) || familyToken == address(0)) revert ZeroAddress();
        if (amountIn == 0) revert ZeroAmount();

        uint256 netIn = _pullAndSplitFee(tokenIn, familyToken, amountIn, origin);
        _approve(tokenIn, address(swapRouter02), netIn);

        amountOut = swapRouter02.exactInputSingle{value: 0}(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: fee,
                recipient: msg.sender,
                amountIn: netIn,
                amountOutMinimum: amountOutMinimum,
                sqrtPriceLimitX96: sqrtPriceLimitX96
            })
        );

        _approve(tokenIn, address(swapRouter02), 0);
        emit Swap(tokenIn, tokenOut, familyToken, amountIn, amountOut, amountIn - netIn, origin, DexKind.V3);
    }

    /// @notice V3 single-hop variant where the input is native ETH.
    function exactInputSingleWithFeeETH(
        address tokenOut,
        address familyToken,
        uint24 fee,
        uint256 amountOutMinimum,
        uint160 sqrtPriceLimitX96,
        Origin origin
    ) external payable nonReentrant returns (uint256 amountOut) {
        if (tokenOut == address(0) || familyToken == address(0)) revert ZeroAddress();
        if (msg.value == 0) revert ZeroAmount();

        weth.deposit{value: msg.value}();
        uint256 netIn = _splitFee(address(weth), familyToken, msg.value, origin);
        _approve(address(weth), address(swapRouter02), netIn);

        amountOut = swapRouter02.exactInputSingle{value: 0}(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: address(weth),
                tokenOut: tokenOut,
                fee: fee,
                recipient: msg.sender,
                amountIn: netIn,
                amountOutMinimum: amountOutMinimum,
                sqrtPriceLimitX96: sqrtPriceLimitX96
            })
        );

        _approve(address(weth), address(swapRouter02), 0);
        emit Swap(address(weth), tokenOut, familyToken, msg.value, amountOut, msg.value - netIn, origin, DexKind.V3);
    }

    // ============================================================
    // V3 multi-hop
    // ============================================================

    /// @notice Multi-hop V3 swap with fee. The first token in `path` is tokenIn.
    function exactInputWithFee(
        bytes calldata path,
        address familyToken,
        uint256 amountIn,
        uint256 amountOutMinimum,
        Origin origin
    ) external nonReentrant returns (uint256 amountOut) {
        if (path.length < 43) revert InvalidPath();
        if (familyToken == address(0)) revert ZeroAddress();
        if (amountIn == 0) revert ZeroAmount();

        address tokenIn = address(bytes20(path[:20]));
        address tokenOut = _lastTokenInPath(path);

        uint256 netIn = _pullAndSplitFee(tokenIn, familyToken, amountIn, origin);
        _approve(tokenIn, address(swapRouter02), netIn);

        amountOut = swapRouter02.exactInput{value: 0}(
            ISwapRouter02.ExactInputParams({
                path: path,
                recipient: msg.sender,
                amountIn: netIn,
                amountOutMinimum: amountOutMinimum
            })
        );

        _approve(tokenIn, address(swapRouter02), 0);
        emit Swap(tokenIn, tokenOut, familyToken, amountIn, amountOut, amountIn - netIn, origin, DexKind.V3);
    }

    /// @notice Multi-hop V3 swap with native ETH input.
    function exactInputWithFeeETH(
        bytes calldata path,
        address familyToken,
        uint256 amountOutMinimum,
        Origin origin
    ) external payable nonReentrant returns (uint256 amountOut) {
        if (path.length < 43) revert InvalidPath();
        if (familyToken == address(0)) revert ZeroAddress();
        if (msg.value == 0) revert ZeroAmount();

        address tokenOut = _lastTokenInPath(path);
        weth.deposit{value: msg.value}();
        uint256 netIn = _splitFee(address(weth), familyToken, msg.value, origin);
        _approve(address(weth), address(swapRouter02), netIn);

        amountOut = swapRouter02.exactInput{value: 0}(
            ISwapRouter02.ExactInputParams({
                path: path,
                recipient: msg.sender,
                amountIn: netIn,
                amountOutMinimum: amountOutMinimum
            })
        );

        _approve(address(weth), address(swapRouter02), 0);
        emit Swap(address(weth), tokenOut, familyToken, msg.value, amountOut, msg.value - netIn, origin, DexKind.V3);
    }

    // ============================================================
    // V2
    // ============================================================

    /// @notice V2 exact input (ERC-20 -> ERC-20) with Family fee.
    function swapExactTokensForTokensWithFee(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address familyToken,
        uint256 deadline,
        Origin origin
    ) external nonReentrant returns (uint256[] memory amounts) {
        if (address(v2Router) == address(0)) revert ZeroAddress();
        if (path.length < 2) revert InvalidPath();
        if (familyToken == address(0)) revert ZeroAddress();
        if (amountIn == 0) revert ZeroAmount();
        if (block.timestamp > deadline) revert DeadlineExpired();

        address tokenIn = path[0];
        address tokenOut = path[path.length - 1];

        uint256 netIn = _pullAndSplitFee(tokenIn, familyToken, amountIn, origin);
        _approve(tokenIn, address(v2Router), netIn);

        amounts = v2Router.swapExactTokensForTokens(
            netIn,
            amountOutMin,
            path,
            msg.sender,
            deadline
        );

        _approve(tokenIn, address(v2Router), 0);
        emit Swap(tokenIn, tokenOut, familyToken, amountIn, amounts[amounts.length - 1], amountIn - netIn, origin, DexKind.V2);
    }

    /// @notice V2 exact native input (ETH -> ERC-20) with Family fee.
    function swapExactETHForTokensWithFee(
        uint256 amountOutMin,
        address[] calldata path,
        address familyToken,
        uint256 deadline,
        Origin origin
    ) external payable nonReentrant returns (uint256[] memory amounts) {
        if (address(v2Router) == address(0)) revert ZeroAddress();
        if (path.length < 2) revert InvalidPath();
        if (path[0] != address(weth)) revert NativeNotSupported();
        if (familyToken == address(0)) revert ZeroAddress();
        if (msg.value == 0) revert ZeroAmount();
        if (block.timestamp > deadline) revert DeadlineExpired();

        address tokenOut = path[path.length - 1];
        weth.deposit{value: msg.value}();
        uint256 netIn = _splitFee(address(weth), familyToken, msg.value, origin);
        _approve(address(weth), address(v2Router), netIn);

        amounts = v2Router.swapExactTokensForTokens(
            netIn,
            amountOutMin,
            path,
            msg.sender,
            deadline
        );

        _approve(address(weth), address(v2Router), 0);
        emit Swap(address(weth), tokenOut, familyToken, msg.value, amounts[amounts.length - 1], msg.value - netIn, origin, DexKind.V2);
    }

    /// @notice V2 exact input with native output (ERC-20 -> ETH) with Family fee.
    function swapExactTokensForETHWithFee(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address familyToken,
        uint256 deadline,
        Origin origin
    ) external nonReentrant returns (uint256[] memory amounts) {
        if (address(v2Router) == address(0)) revert ZeroAddress();
        if (path.length < 2) revert InvalidPath();
        if (path[path.length - 1] != address(weth)) revert NativeNotSupported();
        if (familyToken == address(0)) revert ZeroAddress();
        if (amountIn == 0) revert ZeroAmount();
        if (block.timestamp > deadline) revert DeadlineExpired();

        address tokenIn = path[0];

        uint256 netIn = _pullAndSplitFee(tokenIn, familyToken, amountIn, origin);
        _approve(tokenIn, address(v2Router), netIn);

        amounts = v2Router.swapExactTokensForTokens(
            netIn,
            amountOutMin,
            path,
            msg.sender,
            deadline
        );

        _approve(tokenIn, address(v2Router), 0);
        emit Swap(tokenIn, address(weth), familyToken, amountIn, amounts[amounts.length - 1], amountIn - netIn, origin, DexKind.V2);
    }

    // ============================================================
    // Internal helpers
    // ============================================================

    /// @dev Pull ERC-20 input from caller, take the Family fee, split it, and
    ///      return the net amount available for the underlying swap.
    function _pullAndSplitFee(
        address tokenIn,
        address familyToken,
        uint256 amountIn,
        Origin origin
    ) internal returns (uint256 netIn) {
        _transferFrom(tokenIn, msg.sender, address(this), amountIn);
        netIn = _splitFee(tokenIn, familyToken, amountIn, origin);
    }

    /// @dev Take the fee from tokens already held by this contract, send it to
    ///      the splitter, and credit shares. Returns netIn.
    function _splitFee(
        address tokenIn,
        address familyToken,
        uint256 amountIn,
        Origin origin
    ) internal returns (uint256 netIn) {
        uint256 feeAmount = (amountIn * feeBps) / BPS_DENOMINATOR;
        if (feeAmount == 0 || feeAmount >= amountIn) revert ExcessiveFee();
        netIn = amountIn - feeAmount;

        uint256 headAmount;
        uint256 vaultAmount;
        uint256 platformAmount;

        if (origin == Origin.COMMUNITY) {
            headAmount = (feeAmount * 4000) / BPS_DENOMINATOR;
            vaultAmount = (feeAmount * 3000) / BPS_DENOMINATOR;
            platformAmount = feeAmount - headAmount - vaultAmount;
        } else {
            headAmount = 0;
            vaultAmount = (feeAmount * 3000) / BPS_DENOMINATOR;
            platformAmount = feeAmount - vaultAmount;
        }

        _transfer(tokenIn, address(feeSplitter), feeAmount);
        feeSplitter.depositFees(tokenIn, familyToken, headAmount, vaultAmount, platformAmount);
    }

    function _lastTokenInPath(bytes calldata path) internal pure returns (address) {
        return address(bytes20(path[path.length - 20:]));
    }

    function _transferFrom(address token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory data) = token.call(
            abi.encodeWithSignature("transferFrom(address,address,uint256)", from, to, amount)
        );
        if (!ok || (data.length > 0 && !abi.decode(data, (bool)))) revert FeeTransferFailed();
    }

    function _transfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory data) = token.call(
            abi.encodeWithSignature("transfer(address,uint256)", to, amount)
        );
        if (!ok || (data.length > 0 && !abi.decode(data, (bool)))) revert FeeTransferFailed();
    }

    function _approve(address token, address spender, uint256 amount) internal {
        (bool ok, bytes memory data) = token.call(
            abi.encodeWithSignature("approve(address,uint256)", spender, amount)
        );
        if (!ok || (data.length > 0 && !abi.decode(data, (bool)))) revert ApprovalFailed();
    }

    /// @notice Rescue tokens or ETH accidentally sent to the router. Owner only.
    function rescue(address token, address to, uint256 amount) external onlyOwner {
        if (token == address(0)) {
            (bool ok, ) = to.call{value: amount}("");
            if (!ok) revert SwapFailed();
        } else {
            _transfer(token, to, amount);
        }
    }

    receive() external payable {
        // Accept ETH refunds from V2/V3 routers.
    }
}
