// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";

/// @notice Minimal ERC-721 for vault NFT tests (receiver check enforced on safeTransferFrom).
contract MockNFT {
    string public name = "Mock NFT";
    string public symbol = "MNFT";
    uint256 public nextId = 1;
    mapping(uint256 => address) public ownerOf;

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);

    function mint(address to) external returns (uint256 id) {
        id = nextId++;
        ownerOf[id] = to;
        emit Transfer(address(0), to, id);
    }

    function safeTransferFrom(address from, address to, uint256 tokenId) external {
        require(ownerOf[tokenId] == from, "owner");
        require(msg.sender == from, "auth");
        ownerOf[tokenId] = to;
        if (to.code.length > 0) {
            require(
                IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, "") ==
                    IERC721Receiver.onERC721Received.selector,
                "receiver rejected"
            );
        }
        emit Transfer(from, to, tokenId);
    }
}
