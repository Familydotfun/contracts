// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {FamilyVault} from "./FamilyVault.sol";

/**
 * @title FamilyVaultFactory
 * @notice Deploys FamilyVault instances for authorized launcher factories.
 * @dev Swap this module to change vault implementation without redeploying launchers.
 *      Vaults still bind `factory` to the launcher so only the launcher can settle endowment.
 *      Ownable2Step reduces accidental ownership transfer to a wrong address.
 */
contract FamilyVaultFactory is Ownable2Step {
    mapping(address => bool) public authorizedLaunchers;

    event LauncherAuthUpdated(address indexed launcher, bool allowed);
    event VaultCreated(
        address indexed vault,
        address indexed familyToken,
        address indexed founder,
        address launcher,
        address quoteToken
    );

    constructor() Ownable(msg.sender) {}

    function setLauncherAuth(address launcher, bool allowed) external onlyOwner {
        require(launcher != address(0), "zero launcher");
        authorizedLaunchers[launcher] = allowed;
        emit LauncherAuthUpdated(launcher, allowed);
    }

    /// @notice Deploy a vault for a newly launched family. Only authorized launchers.
    /// @param familyToken Token address just created by the launcher.
    /// @param founder Family founder.
    /// @param quoteToken USDC on Arc, address(0) for ETH vaults.
    function createVault(
        address familyToken,
        address founder,
        address quoteToken
    ) external returns (address vault) {
        require(authorizedLaunchers[msg.sender], "not launcher");
        require(familyToken != address(0), "token=0");
        require(founder != address(0), "founder=0");

        // Bind vault.factory to the launcher so endowment settle remains launcher-only.
        FamilyVault v = new FamilyVault(familyToken, founder, quoteToken, msg.sender);
        vault = address(v);
        emit VaultCreated(vault, familyToken, founder, msg.sender, quoteToken);
    }
}
