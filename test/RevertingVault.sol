// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Test-only FamilyVault stand-in with switchable failure modes.
/// @dev Used by the FamilyLauncher graduation tests (T4 soft payout, T5 soft endowment,
///      T6 head-sync soft-fail). Flags are permissionless — test helper only,
///      never deployed to production.
contract RevertingVault {
    bool public failReceive;
    bool public failEndowment;
    bool public failSetHead;

    address public head;
    uint256 public endowmentAmount;
    uint256 public endowmentCalls;

    function setFailReceive(bool v) external {
        failReceive = v;
    }

    function setFailEndowment(bool v) external {
        failEndowment = v;
    }

    function setFailSetHead(bool v) external {
        failSetHead = v;
    }

    function receiveEndowment(uint256 amount) external {
        require(!failEndowment, "endowment refused");
        endowmentAmount = amount;
        endowmentCalls += 1;
    }

    function setHead(address newHead) external {
        require(!failSetHead, "setHead refused");
        require(newHead != address(0), "head=0");
        head = newHead;
    }

    receive() external payable {
        require(!failReceive, "vault refuses ETH");
    }
}

/// @notice FamilyVaultFactory-compatible factory returning RevertingVaults.
/// @dev Matches IFamilyVaultFactoryFix.createVault(token, founder, quoteToken).
contract RevertingVaultFactory {
    address public lastVault;

    function createVault(address, address, address) external returns (address vault) {
        vault = address(new RevertingVault());
        lastVault = vault;
    }
}
