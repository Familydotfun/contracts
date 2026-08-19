// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

import {IERC6551Account} from "./erc6551/IERC6551Account.sol";
import {IERC6551Executable} from "./erc6551/IERC6551Executable.sol";

/// @title FamilyPlotTBA — minimal ERC-6551 token-bound account for a Family plot.
/// @notice The plot NFT owner controls this account. It can receive ETH, ERC-20s,
///         ERC-721s, and ERC-1155s, and execute arbitrary calls. Used to hold
///         RWAs and receive fees allocated to a plot.
/// @dev Based on the ERC-6551 reference account implementation.
contract FamilyPlotTBA is IERC165, IERC1271, IERC6551Account, IERC6551Executable {
    uint256 private immutable _deploymentChainId = block.chainid;
    uint256 public state;

    receive() external payable {}

    /// @notice Execute a call from this TBA. Only the current plot NFT owner may call.
    function execute(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation
    ) external payable virtual returns (bytes memory result) {
        require(_isValidSigner(msg.sender), "FamilyPlotTBA: invalid signer");
        require(operation == 0, "FamilyPlotTBA: only call operations supported");

        ++state;

        bool success;
        (success, result) = to.call{value: value}(data);
        if (!success) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
    }

    /// @notice ERC-6551 signer validation.
    function isValidSigner(address signer, bytes calldata) external view virtual returns (bytes4) {
        if (_isValidSigner(signer)) {
            return IERC6551Account.isValidSigner.selector;
        }
        return bytes4(0);
    }

    /// @notice ERC-1271 signature validation (owner of the bound NFT signs).
    function isValidSignature(bytes32 hash, bytes memory signature)
        external
        view
        virtual
        returns (bytes4 magicValue)
    {
        if (SignatureChecker.isValidSignatureNow(owner(), hash, signature)) {
            return IERC1271.isValidSignature.selector;
        }
        return bytes4(0);
    }

    /// @notice ERC-165 interface detection.
    function supportsInterface(bytes4 interfaceId) external pure virtual returns (bool) {
        return
            interfaceId == type(IERC165).interfaceId ||
            interfaceId == type(IERC6551Account).interfaceId ||
            interfaceId == type(IERC6551Executable).interfaceId;
    }

    /// @notice Returns the token this account is bound to (read from deployed bytecode context).
    function token() public view virtual returns (uint256, address, uint256) {
        bytes memory footer = new bytes(0x60);
        assembly {
            extcodecopy(address(), add(footer, 0x20), 0x4d, 0x60)
        }
        return abi.decode(footer, (uint256, address, uint256));
    }

    /// @notice Returns the owner of the bound NFT (the plot owner).
    function owner() public view virtual returns (address) {
        (uint256 chainId, address tokenContract, uint256 tokenId) = token();
        if (chainId != _deploymentChainId) return address(0);
        return IERC721(tokenContract).ownerOf(tokenId);
    }

    function _isValidSigner(address signer) internal view virtual returns (bool) {
        return signer == owner();
    }
}
