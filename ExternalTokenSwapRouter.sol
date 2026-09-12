// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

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

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut);

    function exactInput(ExactInputParams calldata params)
        external
        payable
        returns (uint256 amountOut);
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

/// @title ExternalTokenSwapRouter
/// @notice Wraps Uniswap V3 SwapRouter02 with a 0.8% vswap fee that is split
///         between head, family vault, and platform treasury.
/// @dev Input/output are ERC-20 (WETH/quote tokens). Native ETH is not
///      directly supported as input, but the contract can receive ETH refunds.
contract ExternalTokenSwapRouter is Ownable, ReentrancyGuard {
    uint256 public constant FEE_BPS = 80; // 0.8%
    uint256 public constant BPS_DENOMINATOR = 10_000;

    /// @notice Uniswap V3 SwapRouter02 reference.
    ISwapRouter02 public immutable swapRouter02;

    /// @notice Family external-token fee splitter.
    IFeeSplitter public immutable feeSplitter;

    /// @notice Wrapped native token for this chain.
    IWETH public immutable weth;

    enum Origin {
        COMMUNITY, // external community token: 40/30/30
        PLATFORM // platform-curated token: 0/30/70
    }

    event ExternalSwap(
        address indexed tokenIn,
        address indexed tokenOut,
        address indexed familyToken,
        uint256 amountIn,
        uint256 amountOut,
        uint256 feeAmount,
        Origin origin
    );

    error ZeroAddress();
    error ZeroAmount();
    error FeeTransferFailed();
    error ApprovalFailed();
    error SwapFailed();
    error ExcessiveFee();

    constructor(address _swapRouter02, address _feeSplitter, address _weth) Ownable(msg.sender) {
        if (_swapRouter02 == address(0) || _feeSplitter == address(0) || _weth == address(0)) {
            revert ZeroAddress();
        }
        swapRouter02 = ISwapRouter02(_swapRouter02);
        feeSplitter = IFeeSplitter(_feeSplitter);
        weth = IWETH(_weth);
    }

    /// @notice Swap an exact amount of `tokenIn` for as much `tokenOut` as
    ///         possible, taking a 0.8% platform fee from the input.
    function exactInputSingleWithFee(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        address recipient,
        uint256 amountIn,
        uint256 amountOutMinimum,
        uint160 sqrtPriceLimitX96,
        Origin origin
    ) external nonReentrant returns (uint256 amountOut) {
        if (tokenIn == address(0) || tokenOut == address(0)) revert ZeroAddress();
        if (amountIn == 0) revert ZeroAmount();

        // Pull the full input from the trader.
        _transferFrom(tokenIn, msg.sender, address(this), amountIn);

        // Compute and separate platform fee.
        uint256 feeAmount = (amountIn * FEE_BPS) / BPS_DENOMINATOR;
        if (feeAmount == 0 || feeAmount >= amountIn) revert ExcessiveFee();
        uint256 netIn = amountIn - feeAmount;

        // Identify which side is the family token for fee attribution.
        address familyToken = _familyToken(tokenIn, tokenOut);

        // Send fee tokens to splitter and record shares.
        _splitFee(tokenIn, familyToken, feeAmount, origin);

        // Approve the remaining input to Uniswap.
        _approve(tokenIn, address(swapRouter02), netIn);

        // Execute the swap; output goes directly to the recipient.
        amountOut = swapRouter02.exactInputSingle{value: 0}(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: fee,
                recipient: recipient,
                amountIn: netIn,
                amountOutMinimum: amountOutMinimum,
                sqrtPriceLimitX96: sqrtPriceLimitX96
            })
        );

        // Refund any unused approval to avoid lingering allowances.
        _approve(tokenIn, address(swapRouter02), 0);

        emit ExternalSwap(tokenIn, tokenOut, familyToken, amountIn, amountOut, feeAmount, origin);
    }

    /// @notice Multi-hop variant: exact input along an encoded V3 path.
    function exactInputWithFee(
        bytes calldata path,
        address recipient,
        uint256 amountIn,
        uint256 amountOutMinimum,
        Origin origin
    ) external nonReentrant returns (uint256 amountOut) {
        if (path.length < 43) revert ZeroAddress(); // at least 20 + 3 + 20 bytes
        if (amountIn == 0) revert ZeroAmount();

        address tokenIn = address(bytes20(path[:20]));

        _transferFrom(tokenIn, msg.sender, address(this), amountIn);

        uint256 feeAmount = (amountIn * FEE_BPS) / BPS_DENOMINATOR;
        if (feeAmount == 0 || feeAmount >= amountIn) revert ExcessiveFee();
        uint256 netIn = amountIn - feeAmount;

        // First token in the path is treated as the family token for attribution.
        address familyToken = tokenIn;

        _splitFee(tokenIn, familyToken, feeAmount, origin);

        _approve(tokenIn, address(swapRouter02), netIn);

        amountOut = swapRouter02.exactInput{value: 0}(
            ISwapRouter02.ExactInputParams({
                path: path,
                recipient: recipient,
                amountIn: netIn,
                amountOutMinimum: amountOutMinimum
            })
        );

        _approve(tokenIn, address(swapRouter02), 0);

        emit ExternalSwap(tokenIn, _lastTokenInPath(path), familyToken, amountIn, amountOut, feeAmount, origin);
    }

    /// @notice Unwrap any WETH held by this contract into ETH (e.g. for rescue).
    function unwrapWETH(uint256 amount) external onlyOwner {
        weth.withdraw(amount);
        (bool ok, ) = msg.sender.call{value: amount}("");
        require(ok, "ETH transfer failed");
    }

    receive() external payable {
        // Accept ETH refunds from SwapRouter02.
    }

    function _splitFee(address tokenIn, address familyToken, uint256 feeAmount, Origin origin) internal {
        uint256 headAmount;
        uint256 vaultAmount;
        uint256 platformAmount;

        if (origin == Origin.COMMUNITY) {
            headAmount = (feeAmount * 4000) / BPS_DENOMINATOR; // 40%
            vaultAmount = (feeAmount * 3000) / BPS_DENOMINATOR; // 30%
            platformAmount = feeAmount - headAmount - vaultAmount; // remainder
        } else {
            // PLATFORM
            headAmount = 0;
            vaultAmount = (feeAmount * 3000) / BPS_DENOMINATOR; // 30%
            platformAmount = feeAmount - vaultAmount; // 70%
        }

        _transfer(tokenIn, address(feeSplitter), feeAmount);
        feeSplitter.depositFees(tokenIn, familyToken, headAmount, vaultAmount, platformAmount);
    }

    /// @dev Assume the non-WETH token in the pair is the family token.
    function _familyToken(address tokenA, address tokenB) internal view returns (address) {
        return tokenA == address(weth) ? tokenB : tokenA;
    }

    function _lastTokenInPath(bytes calldata path) internal pure returns (address) {
        // Path = token(20) + fee(3) + token(20) + ... ; last 20 bytes are the final token.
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
}
