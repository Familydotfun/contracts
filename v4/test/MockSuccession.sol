// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IFamilySuccession} from "../interfaces/IFamilyV4.sol";

/// @notice Minimal succession module for V4 launchpad tests.
contract MockSuccession is IFamilySuccession {
    mapping(address => address) public heads;
    mapping(address => bool) public feesFrozen;

    event TokenLaunched(address indexed token, address indexed head);
    event HeadUpdated(address indexed token, address indexed newHead);

    function onTokenLaunched(address token, address head) external {
        heads[token] = head;
        emit TokenLaunched(token, head);
    }

    function updateHead(address token, address newHead) external {
        heads[token] = newHead;
        emit HeadUpdated(token, newHead);
    }

    function headOf(address token) external view returns (address) {
        return heads[token];
    }
}
