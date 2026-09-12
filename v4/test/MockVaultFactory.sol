// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IFamilyVaultFactory} from "../interfaces/IFamilyV4.sol";

/// @notice Minimal vault factory for V4 launchpad tests.
contract MockVaultFactory is IFamilyVaultFactory {
    mapping(address => address) public vaultOf;

    event VaultCreated(address indexed token, address indexed founder, address vault);

    function createVault(address familyToken, address founder, address) external returns (address vault) {
        vault = address(new MockVault(familyToken, founder));
        vaultOf[familyToken] = vault;
        emit VaultCreated(familyToken, founder, vault);
    }
}

/// @notice Minimal vault that simply holds tokens and ETH.
contract MockVault {
    address public familyToken;
    address public founder;
    address public head;
    uint256 public endowmentTokens;

    constructor(address _familyToken, address _founder) {
        familyToken = _familyToken;
        founder = _founder;
        head = _founder;
    }

    function receiveEndowment(uint256 amount) external { endowmentTokens = amount; }
    function setHead(address newHead) external { head = newHead; }

    receive() external payable {}
}
