// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @dev ERC-6551 executable interface (IERC6551Executable).
///      Reference: https://eips.ethereum.org/EIPS/eip-6551
interface IERC6551Executable {
    function execute(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation
    ) external payable returns (bytes memory result);
}
