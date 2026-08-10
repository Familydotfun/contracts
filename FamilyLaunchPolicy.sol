// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/**
 * @title FamilyLaunchPolicy
 * @notice Swappable launch economics: flat launch fee + endowment (treasury) bounds.
 * @dev Owner can retune without redeploying factories. Launcher reads via interface.
 */
contract FamilyLaunchPolicy is Ownable2Step {
    /// @notice Flat fee charged on every launch (wei ETH or quote units on Arc).
    uint256 public launchFee;
    /// @notice Min endowment of total supply in bps (500 = 5%).
    uint16 public minTreasuryBps;
    /// @notice Max endowment of total supply in bps (1000 = 10%).
    uint16 public maxTreasuryBps;

    uint256 public constant BPS_DENOMINATOR = 10_000;

    event LaunchFeeUpdated(uint256 fee);
    event TreasuryBoundsUpdated(uint16 minBps, uint16 maxBps);

    /// @param _launchFee Initial fee (e.g. 0.0005 ether or 1_250_000 USDC-6).
    /// @param _minTreasuryBps e.g. 500 (5%).
    /// @param _maxTreasuryBps e.g. 1000 (10%).
    constructor(
        uint256 _launchFee,
        uint16 _minTreasuryBps,
        uint16 _maxTreasuryBps
    ) Ownable(msg.sender) {
        _setBounds(_minTreasuryBps, _maxTreasuryBps);
        launchFee = _launchFee;
        emit LaunchFeeUpdated(_launchFee);
    }

    function setLaunchFee(uint256 fee) external onlyOwner {
        launchFee = fee;
        emit LaunchFeeUpdated(fee);
    }

    function setTreasuryBounds(uint16 minBps, uint16 maxBps) external onlyOwner {
        _setBounds(minBps, maxBps);
    }

    function _setBounds(uint16 minBps, uint16 maxBps) internal {
        require(minBps > 0, "min=0");
        require(maxBps >= minBps, "max < min");
        require(maxBps <= BPS_DENOMINATOR, "max > 100%");
        minTreasuryBps = minBps;
        maxTreasuryBps = maxBps;
        emit TreasuryBoundsUpdated(minBps, maxBps);
    }

    /// @notice Revert if `treasuryBps` is outside policy.
    function requireValidTreasuryBps(uint16 treasuryBps) external view {
        require(
            treasuryBps >= minTreasuryBps && treasuryBps <= maxTreasuryBps,
            "treasury out of bounds"
        );
    }
}
