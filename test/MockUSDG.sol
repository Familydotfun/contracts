// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Testnet USDG stand-in. Permissionless mint for faucet/testing.
contract MockUSDG is ERC20 {
    constructor(address faucet, uint256 initialAmount) ERC20("Mock USDG", "USDG") {
        _mint(faucet, initialAmount);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
