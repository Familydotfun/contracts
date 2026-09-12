// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title FamilyTokenVesting
/// @notice Cliff + linear vesting for a fixed token allocation, created at launch.
///         Fully immutable: no owner, no revocability, no beneficiary retargeting.
///         Tokens must be transferred to this contract after deployment.
contract FamilyTokenVesting {
    /// @notice Token being vested.
    IERC20 public immutable token;

    /// @notice Address that receives vested tokens. Immutable.
    address public immutable beneficiary;

    /// @notice Vesting start (launch timestamp). Cliff counts from here.
    uint256 public immutable start;

    /// @notice Lockup in seconds. Nothing vests before start + cliff.
    uint64 public immutable cliff;

    /// @notice Linear release period in seconds, after the cliff.
    uint64 public immutable duration;

    /// @notice Total amount released so far.
    uint256 public released;

    error ZeroAddress();
    error ZeroDuration();
    error NothingToRelease();
    error TransferFailed();

    event Released(address indexed beneficiary, uint256 amount);

    constructor(address _token, address _beneficiary, uint256 _start, uint64 _cliff, uint64 _duration) {
        if (_token == address(0)) revert ZeroAddress();
        if (_beneficiary == address(0)) revert ZeroAddress();
        if (_duration == 0) revert ZeroDuration();
        token = IERC20(_token);
        beneficiary = _beneficiary;
        start = _start;
        cliff = _cliff;
        duration = _duration;
    }

    /// @notice Total amount vested at the given timestamp.
    function vestedAmount(uint256 timestamp) public view returns (uint256) {
        uint256 total = token.balanceOf(address(this)) + released;
        if (timestamp < start + cliff) return 0;
        uint256 elapsed = timestamp - start - cliff;
        if (elapsed >= duration) return total;
        return (total * elapsed) / duration;
    }

    /// @notice Amount currently claimable by the beneficiary.
    function releasable() public view returns (uint256) {
        return vestedAmount(block.timestamp) - released;
    }

    /// @notice Release all vested tokens to the beneficiary. Callable by anyone.
    function release() external {
        uint256 amount = releasable();
        if (amount == 0) revert NothingToRelease();
        released += amount;
        bool ok = token.transfer(beneficiary, amount);
        if (!ok) revert TransferFailed();
        emit Released(beneficiary, amount);
    }
}
