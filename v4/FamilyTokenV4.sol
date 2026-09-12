// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IFamilyTokenV4} from "./interfaces/IFamilyV4.sol";

/// @title FamilyTokenV4
/// @notice Fixed-supply ERC20 with immutable launch parameters, transfer lock
///         until launch, and an anti-snipe tax period controlled by the hook.
contract FamilyTokenV4 is IFamilyTokenV4, ERC20, ERC20Permit, Ownable {
    /// @notice Factory that deployed this token.
    address public immutable factory;

    /// @notice Stored launch parameters.
    LaunchParams public launchParamsData;

    /// @inheritdoc IFamilyTokenV4
    function launchParams() external view returns (LaunchParams memory) {
        return launchParamsData;
    }

    /// @inheritdoc IFamilyTokenV4
    LaunchMode public immutable launchMode;

    /// @inheritdoc IFamilyTokenV4
    bool public launched;

    /// @inheritdoc IFamilyTokenV4
    bool public taxPeriodActive;

    error OnlyLaunchHook();
    error OnlyFactory();
    error TransfersLocked();
    error NotLaunched();
    error ZeroAddress();

    event Launched();
    event TaxPeriodSet(bool active);

    modifier onlyLaunchHook() {
        if (msg.sender != launchParamsData.launchHook) revert OnlyLaunchHook();
        _;
    }

    modifier onlyFactory() {
        if (msg.sender != factory) revert OnlyFactory();
        _;
    }

    constructor(LaunchParams memory params, LaunchMode mode, address _factory)
        ERC20(params.name, params.symbol)
        ERC20Permit(params.name)
        Ownable(_factory)
    {
        if (_factory == address(0)) revert ZeroAddress();
        if (params.launchHook == address(0)) revert ZeroAddress();
        if (params.totalSupply == 0) revert TransfersLocked();

        factory = _factory;
        launchParamsData = params;
        launchMode = mode;

        _mint(_factory, params.totalSupply);
    }

    /// @notice Number of decimals configured at launch.
    function decimals() public view virtual override returns (uint8) {
        return launchParamsData.decimals;
    }

    /// @notice Mark the token as launched. Callable only by the launch hook.
    function markLaunched() external onlyLaunchHook {
        launched = true;
        emit Launched();
    }

    /// @notice Activate or deactivate the anti-snipe tax period. Callable only by the launch hook.
    function setTaxPeriod(bool active) external onlyLaunchHook {
        taxPeriodActive = active;
        emit TaxPeriodSet(active);
    }

    /// @notice Update the family vault address after vault creation. Only callable by the factory.
    function setFamilyVault(address _familyVault) external onlyFactory {
        if (_familyVault == address(0)) revert ZeroAddress();
        launchParamsData.familyVault = _familyVault;
    }

    /// @dev Lock transfers until launch, except for factory/hook/vault distribution flows.
    function _update(address from, address to, uint256 value) internal virtual override {
        if (!launched) {
            bool allowed = from == address(0)
                || from == factory
                || to == factory
                || from == launchParamsData.launchHook
                || to == launchParamsData.launchHook
                || to == launchParamsData.familyVault
                || from == address(this);
            if (!allowed) revert TransfersLocked();
        }
        super._update(from, to, value);
    }
}
