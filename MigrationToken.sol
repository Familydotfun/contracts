// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title Migration (MGRT)
/// @notice Fixed-supply ERC20 for Family testnet migration. Entire supply
///         is minted to the deployer at construction; no further minting.
contract MigrationToken is ERC20 {
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 ether;

    constructor() ERC20("migration", "MGRT") {
        _mint(msg.sender, TOTAL_SUPPLY);
    }
}
