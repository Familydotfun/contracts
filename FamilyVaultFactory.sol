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
    /// @notice Addresses allowed to deploy vaults for externally-imported tokens.
    mapping(address => bool) public externalActivators;

    event LauncherAuthUpdated(address indexed launcher, bool allowed);
    event ExternalActivatorUpdated(address indexed activator, bool allowed);
    event VaultCreated(
        address indexed vault,
        address indexed familyToken,
        address indexed founder,
        address launcher,
        address quoteToken
    );
    event ExternalVaultCreated(
        address indexed vault,
        address indexed familyToken,
        address indexed founder,
        address activator,
        address quoteToken
    );

    constructor() Ownable(msg.sender) {}

    function setLauncherAuth(address launcher, bool allowed) external onlyOwner {
        require(launcher != address(0), "zero launcher");
        authorizedLaunchers[launcher] = allowed;
        emit LauncherAuthUpdated(launcher, allowed);
    }

    function setExternalActivator(address activator, bool allowed) external onlyOwner {
        require(activator != address(0), "zero activator");
        externalActivators[activator] = allowed;
        emit ExternalActivatorUpdated(activator, allowed);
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

    /// @notice Deploy a vault for an externally-imported token. Only external activators.
    /// @param familyToken Imported token address.
    /// @param founder Claimed head wallet for the external family.
    /// @param quoteToken WETH address for the vault's quote token.
    function createVaultForExternalToken(
        address familyToken,
        address founder,
        address quoteToken
    ) external returns (address vault) {
        require(externalActivators[msg.sender], "not external activator");
        require(familyToken != address(0), "token=0");
        require(founder != address(0), "founder=0");

        // The factory itself is the vault's factory so activator rotation is owner-controlled.
        FamilyVault v = new FamilyVault(familyToken, founder, quoteToken, address(this));
        vault = address(v);
        emit ExternalVaultCreated(vault, familyToken, founder, msg.sender, quoteToken);
    }

    /// @notice Wire a governance contract as the controller of an external vault.
    ///         Only callable by external activators; the vault must have been
    ///         created by this factory. Nominates the controller; the vault enforces
    ///         its nomination delay before `acceptExternalVaultController` succeeds.
    function setExternalVaultController(address vault, address governance) external {
        require(externalActivators[msg.sender], "not external activator");
        require(vault != address(0), "vault=0");
        require(governance != address(0), "governance=0");
        require(governance.code.length > 0, "not contract");
        FamilyVault(payable(vault)).setController(governance);
    }

    /// @notice Accept the nominated controller on behalf of the external vault,
    ///         once the vault's nomination delay (NOMINATION_DELAY) has passed.
    function acceptExternalVaultController(address vault) external {
        require(externalActivators[msg.sender], "not external activator");
        require(vault != address(0), "vault=0");
        FamilyVault(payable(vault)).acceptController();
    }
}
