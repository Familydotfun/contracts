// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title MockFamilyLauncher — minimal launcher for plot binder tests.
contract MockFamilyLauncher {
    struct TokenInfo {
        address creator;
        address feeRecipient;
        address tokenAddress;
        bool liquidityMigrated;
        uint16 treasuryBps;
        bool feesToVault;
        address familyVault;
        uint256 treasuryTokens;
        address quoteToken;
        address dexPool;
        uint256 positionTokenId;
        uint64 lpUnlockTime;
    }

    mapping(address => TokenInfo) public tokens;

    function setVault(address familyToken, address familyVault) external {
        tokens[familyToken].familyVault = familyVault;
        tokens[familyToken].tokenAddress = familyToken;
    }
}
