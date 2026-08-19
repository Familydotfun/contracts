// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @dev ERC-6551 account interface (IERC6551Account).
///      Reference: https://eips.ethereum.org/EIPS/eip-6551
interface IERC6551Account {
    receive() external payable;

    function token()
        external
        view
        returns (uint256 chainId, address tokenContract, uint256 tokenId);

    function state() external view returns (uint256);

    function isValidSigner(address signer, bytes calldata context)
        external
        view
        returns (bytes4 magicValue);
}
