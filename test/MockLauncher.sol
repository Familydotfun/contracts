// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Minimal launcher stand-in for FamilySuccession tests.
///         Implements headOf/applySuccessionHead and can notify the succession
///         module of launches (msg.sender == this contract, like the real launcher).
contract MockLauncher {
    mapping(address => address) public heads;

    function setHead(address token, address head) external {
        heads[token] = head;
    }

    function headOf(address token) external view returns (address) {
        return heads[token];
    }

    function applySuccessionHead(address token, address newHead) external {
        heads[token] = newHead;
    }

    /// @dev Calls FamilySuccession.onTokenLaunched as this contract (the "launcher").
    function notifyLaunch(address succession, address token, address head) external {
        (bool ok, ) = succession.call(
            abi.encodeWithSignature("onTokenLaunched(address,address)", token, head)
        );
        require(ok, "notify failed");
    }
}
