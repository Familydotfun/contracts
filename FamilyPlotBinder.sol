// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {IFamilyPlot} from "./interfaces/IFamilyPlot.sol";

/// @title FamilyPlotBinder — on-chain binding of plot NFTs to FamilyTokens.
/// @notice A family head buys a plot NFT and binds it to their family token here.
///         Binding is required before the family emblem can be displayed on the
///         city map. Rebinding is allowed only after unbinding.
interface IFamilyLauncherMinimal {
    function tokens(address token) external view returns (TokenInfo memory);

    struct TokenInfo {
        address creator;
        address feeRecipient;
        address tokenAddress;
        bool liquidityMigrated;
        uint16 treasuryBps;
        bool feesToVault;
        address familyVault;
        uint256 treasuryTokens;
        address quoteToken;
        address dexPool;
        uint256 positionTokenId;
        uint64 lpUnlockTime;
    }
}

interface IFamilyVaultMinimal {
    function head() external view returns (address);
    function familyToken() external view returns (address);
}

contract FamilyPlotBinder is IFamilyPlot, Ownable2Step {
    // ─── Errors ──────────────────────────────────────────────────────────────
    error NotPlotOwner();
    error NotFamilyHead();
    error AlreadyBound();
    error NotBound();
    error FamilyTokenMismatch();
    error PlotContractMismatch();

    // ─── State ────────────────────────────────────────────────────────────────
    /// @notice Plot NFT contract allowed to bind here.
    address public immutable plotNft;
    /// @notice FamilyLauncher used to resolve family vaults/heads.
    address public immutable familyLauncher;

    /// @notice tokenId => bound family token + metadata.
    mapping(uint256 => BoundPlot) public bindings;
    /// @notice familyToken => tokenId (one active plot per family).
    mapping(address => uint256) public familyPlot;

    // ─── Constructor ──────────────────────────────────────────────────────────
    constructor(address _plotNft, address _familyLauncher, address initialOwner) Ownable(initialOwner) {
        require(_plotNft != address(0), "FamilyPlotBinder: plotNft=0");
        require(_familyLauncher != address(0), "FamilyPlotBinder: launcher=0");
        plotNft = _plotNft;
        familyLauncher = _familyLauncher;
    }

    // ─── Binding ──────────────────────────────────────────────────────────────
    /// @notice Bind a plot NFT to a family token.
    /// @dev Only the current owner of the plot AND the current head of the family
    ///      may bind. One plot per family at a time.
    function bindPlot(uint256 tokenId, address familyToken) external {
        if (IERC721(plotNft).ownerOf(tokenId) != msg.sender) revert NotPlotOwner();
        if (familyPlot[familyToken] != 0) revert AlreadyBound();
        if (bindings[tokenId].familyToken != address(0)) revert AlreadyBound();

        address head = _getHead(familyToken);
        if (head != msg.sender) revert NotFamilyHead();

        bindings[tokenId] = BoundPlot({
            familyToken: familyToken,
            boundAt: uint64(block.timestamp),
            boundBy: msg.sender
        });
        familyPlot[familyToken] = tokenId;

        emit PlotBound(tokenId, familyToken, msg.sender, uint64(block.timestamp));
    }

    /// @notice Unbind a plot from its family. Only the current family head may call.
    function unbindPlot(uint256 tokenId) external {
        BoundPlot memory binding = bindings[tokenId];
        if (binding.familyToken == address(0)) revert NotBound();

        address head = _getHead(binding.familyToken);
        if (head != msg.sender) revert NotFamilyHead();

        delete familyPlot[binding.familyToken];
        delete bindings[tokenId];

        emit PlotUnbound(tokenId, binding.familyToken, msg.sender, uint64(block.timestamp));
    }

    /// @notice Read the family token bound to a plot, or zero if unbound.
    function familyOf(uint256 tokenId) external view returns (address) {
        return bindings[tokenId].familyToken;
    }

    /// @notice Read the plot bound to a family token, or zero if none.
    function plotOfFamily(address familyToken) external view returns (uint256) {
        return familyPlot[familyToken];
    }

    // ─── Helpers ──────────────────────────────────────────────────────────────
    function _getHead(address familyToken) internal view returns (address) {
        IFamilyLauncherMinimal.TokenInfo memory info = IFamilyLauncherMinimal(familyLauncher)
            .tokens(familyToken);
        require(info.familyVault != address(0), "FamilyPlotBinder: no vault");
        return IFamilyVaultMinimal(info.familyVault).head();
    }
}
