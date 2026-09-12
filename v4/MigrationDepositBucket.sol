// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title MigrationDepositBucket
/// @notice Per-holder CREATE2 deposit address for FamilyTokenMigrator.
///         Holders send old tokens here from any wallet; the migrator later
///         pulls them during completeSend. ERC20 balances survive CREATE2
///         deploy onto this address, so the bucket need not exist before the send.
contract MigrationDepositBucket {
    address public immutable migrator;

    error NotMigrator();
    error TransferFailed();

    constructor(address _migrator) {
        migrator = _migrator;
    }

    /// @notice Pull tokens out — only the parent migrator may call.
    function pull(address token, address to, uint256 amount) external {
        if (msg.sender != migrator) revert NotMigrator();
        bool ok = IERC20(token).transfer(to, amount);
        if (!ok) revert TransferFailed();
    }
}
