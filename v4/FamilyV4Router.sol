// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IWETH9} from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {IFamilyV4Router} from "./interfaces/IFamilyV4.sol";

/// @title FamilyV4Router
/// @notice V4 swaps with bounded input and transaction-local native refunds.
contract FamilyV4Router is IFamilyV4Router, IUnlockCallback, Ownable, ReentrancyGuard {
    using CurrencyLibrary for Currency;
    using BalanceDeltaLibrary for BalanceDelta;
    using TransientStateLibrary for IPoolManager;
    using SafeERC20 for IERC20;

    address public immutable poolManager;
    address public immutable weth;

    error Expired();
    error Slippage();
    error OnlyPoolManager();
    error NativeNotSupported();
    error SwapFailed();
    error InputLimitRequired();
    error TooMuchInput();

    event Swap(address indexed caller, PoolKey key, int256 amount0, int256 amount1);

    struct SwapCallbackData {
        PoolKey key;
        SwapParams params;
        bytes hookData;
        address payer;
        address recipient;
        uint256 maxAmountIn;
        uint256 minAmountOut;
        bool nativeFunding;
    }

    constructor(address _poolManager, address _weth) Ownable(msg.sender) {
        if (_poolManager == address(0)) revert OnlyPoolManager();
        poolManager = _poolManager;
        weth = _weth;
    }

    /// @notice Exact-input entry point. Exact output requires swapWithLimit.
    function swap(PoolKey calldata key, SwapParams calldata params, bytes calldata hookData,
        uint256 minAmountOut, uint256 deadline)
        external payable override nonReentrant returns (BalanceDelta)
    {
        if (params.amountSpecified >= 0) revert InputLimitRequired();
        return _swap(key, params, hookData, minAmountOut, uint256(-params.amountSpecified), deadline);
    }

    /// @inheritdoc IFamilyV4Router
    function swapWithLimit(PoolKey calldata key, SwapParams calldata params, bytes calldata hookData,
        uint256 minAmountOut, uint256 maxAmountIn, uint256 deadline)
        external payable override nonReentrant returns (BalanceDelta)
    {
        return _swap(key, params, hookData, minAmountOut, maxAmountIn, deadline);
    }

    function _swap(PoolKey calldata key, SwapParams calldata params, bytes calldata hookData,
        uint256 minAmountOut, uint256 maxAmountIn, uint256 deadline)
        internal returns (BalanceDelta delta)
    {
        if (block.timestamp > deadline) revert Expired();
        Currency input = params.zeroForOne ? key.currency0 : key.currency1;
        bool nativeFunding = input.isAddressZero() || msg.value > 0;
        bool wrapped = msg.value > 0 && !input.isAddressZero();
        if (wrapped && Currency.unwrap(input) != weth) revert NativeNotSupported();
        if (nativeFunding && maxAmountIn > msg.value) maxAmountIn = msg.value;
        if (params.amountSpecified < 0 && uint256(-params.amountSpecified) > maxAmountIn) revert TooMuchInput();
        if (wrapped) IWETH9(weth).deposit{value: msg.value}();

        bytes memory result = IPoolManager(poolManager).unlock(abi.encode(SwapCallbackData({
            key: key, params: params, hookData: hookData,
            payer: nativeFunding ? address(this) : msg.sender, recipient: msg.sender,
            maxAmountIn: maxAmountIn, minAmountOut: minAmountOut, nativeFunding: nativeFunding
        })));
        delta = abi.decode(result, (BalanceDelta));
        int128 inputDelta = params.zeroForOne ? delta.amount0() : delta.amount1();
        uint256 spent = inputDelta < 0 ? uint256(-int256(inputDelta)) : 0;
        if (nativeFunding) {
            uint256 refund = msg.value - spent;
            if (refund > 0) {
                if (wrapped) IWETH9(weth).withdraw(refund);
                (bool ok,) = msg.sender.call{value: refund}("");
                if (!ok) revert SwapFailed();
            }
        }
        emit Swap(msg.sender, key, delta.amount0(), delta.amount1());
    }

    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != poolManager) revert OnlyPoolManager();
        SwapCallbackData memory s = abi.decode(data, (SwapCallbackData));
        Currency input = s.params.zeroForOne ? s.key.currency0 : s.key.currency1;
        Currency output = s.params.zeroForOne ? s.key.currency1 : s.key.currency0;
        IPoolManager manager = IPoolManager(poolManager);

        // Prefund input so the hook can route fees even in a newly seeded pool.
        if (s.params.amountSpecified < 0) {
            _settle(input, uint256(-s.params.amountSpecified), s.payer);
        }
        BalanceDelta delta = manager.swap(s.key, s.params, s.hookData);
        int128 rawIn = s.params.zeroForOne ? delta.amount0() : delta.amount1();
        int128 rawOut = s.params.zeroForOne ? delta.amount1() : delta.amount0();
        if (rawIn > 0 || rawOut < 0) revert SwapFailed();
        if (uint256(-int256(rawIn)) > s.maxAmountIn) revert TooMuchInput();
        uint256 requiredOut = s.minAmountOut;
        if (s.params.amountSpecified > 0 && uint256(s.params.amountSpecified) > requiredOut) {
            requiredOut = uint256(s.params.amountSpecified);
        }
        if (uint256(int256(rawOut)) < requiredOut) revert Slippage();

        // Close accumulated deltas, including unused input after a partial fill.
        int256 inputBalance = manager.currencyDelta(address(this), input);
        if (inputBalance < 0) _settle(input, uint256(-inputBalance), s.payer);
        else if (inputBalance > 0) {
            manager.take(input, s.nativeFunding ? address(this) : s.recipient, uint256(inputBalance));
        }
        int256 outputBalance = manager.currencyDelta(address(this), output);
        if (outputBalance < 0) revert SwapFailed();
        if (outputBalance > 0) {
            // Sell into WETH: unwrap to native ETH so traders receive ETH, not WETH.
            if (Currency.unwrap(output) == weth) {
                manager.take(output, address(this), uint256(outputBalance));
                IWETH9(weth).withdraw(uint256(outputBalance));
                (bool ok,) = s.recipient.call{value: uint256(outputBalance)}("");
                if (!ok) revert SwapFailed();
            } else {
                manager.take(output, s.recipient, uint256(outputBalance));
            }
        }
        return abi.encode(delta);
    }

    function _settle(Currency currency, uint256 amount, address payer) internal {
        if (amount == 0) return;
        IPoolManager manager = IPoolManager(poolManager);
        if (currency.isAddressZero()) {
            manager.settle{value: amount}();
        } else {
            IERC20 token = IERC20(Currency.unwrap(currency));
            manager.sync(currency);
            if (payer == address(this)) token.safeTransfer(poolManager, amount);
            else token.safeTransferFrom(payer, poolManager, amount);
            // Reject transfer-tax tokens rather than subsidizing unrelated balances.
            if (manager.settle() != amount) revert SwapFailed();
        }
    }

    receive() external payable {}
}
