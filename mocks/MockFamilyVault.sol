// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title MockFamilyVault — minimal vault for plot binder tests.
contract MockFamilyVault {
    address public familyToken;
    address public head;

    constructor(address _familyToken, address _head) {
        familyToken = _familyToken;
        head = _head;
    }

    function setHead(address _head) external {
        head = _head;
    }

    receive() external payable {}
}
