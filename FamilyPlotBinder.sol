// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {IFamilyPlot} from "./interfaces/IFamilyPlot.sol";

/// @title FamilyPlotBinder — on-chain binding of plot/territory NFTs to FamilyTokens.
/// @notice A family head buys a plot or merged territory NFT and binds it to their
///         family token here. Binding is required before the family emblem can be
///         displayed on the city map. Rebinding is allowed only after unbinding,
///         or via the authorized merger contract during merge/split.
/// @dev A family may bind multiple plots/territories. Total reward capacity is the sum
///      of all bound territories.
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

interface IFamilyPlotNFTMinimal {
    function capacityOf(uint256 tokenId) external view returns (uint256);
    function ownerOf(uint256 tokenId) external view returns (address);
}

interface IFamilyPlotRewards {
    function updateCapacity(address familyToken, uint256 newCapacity) external;
}

contract FamilyPlotBinder is IFamilyPlot, Ownable2Step {
    // ─── Errors ──────────────────────────────────────────────────────────────
    error NotPlotOwner();
    error NotFamilyHead();
    error AlreadyBound();
    error NotBound();
    error FamilyTokenMismatch();
    error PlotContractMismatch();
    error NotMerger();
    error ChildrenBoundToDifferentFamilies();

    // ─── State ────────────────────────────────────────────────────────────────
    /// @notice Plot NFT contract allowed to bind here.
    address public immutable plotNft;
    /// @notice FamilyLauncher used to resolve family vaults/heads.
    address public immutable familyLauncher;
    /// @notice Authorized merger contract that can rebind during merge/split.
    address public merger;
    /// @notice Reward contract that tracks capacity for fee sharing.
    address public rewards;

    /// @notice tokenId => bound family token + metadata.
    mapping(uint256 => BoundPlot) public bindings;
    /// @notice familyToken => all bound plot/territory tokenIds.
    mapping(address => uint256[]) public familyPlots;
    /// @notice familyToken => tokenId => 1-based index in familyPlots array (0 = not bound).
    mapping(address => mapping(uint256 => uint256)) private _familyPlotIndex;

    // ─── Constructor ──────────────────────────────────────────────────────────
    constructor(address _plotNft, address _familyLauncher, address initialOwner) Ownable(initialOwner) {
        require(_plotNft != address(0), "FamilyPlotBinder: plotNft=0");
        require(_familyLauncher != address(0), "FamilyPlotBinder: launcher=0");
        plotNft = _plotNft;
        familyLauncher = _familyLauncher;
    }

    // ─── Admin ────────────────────────────────────────────────────────────────
    function setMerger(address _merger) external onlyOwner {
        merger = _merger;
    }

    function setRewards(address _rewards) external onlyOwner {
        rewards = _rewards;
    }

    // ─── Binding ──────────────────────────────────────────────────────────────
    /// @notice Bind a plot NFT to a family token.
    /// @dev Only the current owner of the plot AND the current head of the family may bind.
    function bindPlot(uint256 tokenId, address familyToken) external {
        if (IERC721(plotNft).ownerOf(tokenId) != msg.sender) revert NotPlotOwner();
        if (bindings[tokenId].familyToken != address(0)) revert AlreadyBound();

        address head = _getHead(familyToken);
        if (head != msg.sender) revert NotFamilyHead();

        bindings[tokenId] = BoundPlot({
            familyToken: familyToken,
            boundAt: uint64(block.timestamp),
            boundBy: msg.sender
        });
        _addFamilyPlot(familyToken, tokenId);

        _syncCapacity(familyToken);

        emit PlotBound(tokenId, familyToken, msg.sender, uint64(block.timestamp));
    }

    /// @notice Unbind a plot from its family. Only the current family head may call.
    function unbindPlot(uint256 tokenId) external {
        BoundPlot memory binding = bindings[tokenId];
        if (binding.familyToken == address(0)) revert NotBound();

        address head = _getHead(binding.familyToken);
        if (head != msg.sender) revert NotFamilyHead();

        address familyToken = binding.familyToken;
        _removeFamilyPlot(familyToken, tokenId);
        delete bindings[tokenId];

        _syncCapacity(familyToken);

        emit PlotUnbound(tokenId, familyToken, msg.sender, uint64(block.timestamp));
    }

    /// @notice Read the family token bound to a territory, or zero if unbound.
    function familyOf(uint256 tokenId) external view returns (address) {
        return bindings[tokenId].familyToken;
    }

    /// @notice Read all territories bound to a family token.
    function plotsOfFamily(address familyToken) external view returns (uint256[] memory) {
        return familyPlots[familyToken];
    }

    /// @notice Backward-compatible view: return the first bound territory, or zero.
    function plotOfFamily(address familyToken) external view returns (uint256) {
        uint256[] storage plots = familyPlots[familyToken];
        return plots.length > 0 ? plots[0] : 0;
    }

    // ─── Merge / split rebinding ──────────────────────────────────────────────
    /// @notice Rebind child plots to a merged territory. Only the merger contract may call.
    ///         All children must be bound to the same family.
    function rebindToMerged(uint256[] calldata childTokenIds, uint256 mergedTokenId) external {
        if (msg.sender != merger) revert NotMerger();
        if (bindings[mergedTokenId].familyToken != address(0)) revert AlreadyBound();

        address familyToken;
        for (uint256 i = 0; i < childTokenIds.length; i++) {
            BoundPlot memory binding = bindings[childTokenIds[i]];
            if (binding.familyToken == address(0)) continue; // skip unbound children
            if (familyToken == address(0)) {
                familyToken = binding.familyToken;
            } else if (binding.familyToken != familyToken) {
                revert ChildrenBoundToDifferentFamilies();
            }
            _removeFamilyPlot(binding.familyToken, childTokenIds[i]);
            delete bindings[childTokenIds[i]];
        }

        if (familyToken == address(0)) return; // nothing to rebind

        bindings[mergedTokenId] = BoundPlot({
            familyToken: familyToken,
            boundAt: uint64(block.timestamp),
            boundBy: msg.sender
        });
        _addFamilyPlot(familyToken, mergedTokenId);

        _syncCapacity(familyToken);

        emit PlotBound(mergedTokenId, familyToken, msg.sender, uint64(block.timestamp));
    }

    /// @notice Rebind a merged territory to all of its child plots. Only the merger contract may call.
    function rebindToChildren(uint256 mergedTokenId, uint256[] calldata childTokenIds) external {
        if (msg.sender != merger) revert NotMerger();

        BoundPlot memory binding = bindings[mergedTokenId];
        if (binding.familyToken == address(0)) return; // merged was unbound, children stay unbound

        address familyToken = binding.familyToken;
        _removeFamilyPlot(familyToken, mergedTokenId);
        delete bindings[mergedTokenId];

        emit PlotUnbound(mergedTokenId, familyToken, msg.sender, uint64(block.timestamp));

        for (uint256 i = 0; i < childTokenIds.length; i++) {
            uint256 childTokenId = childTokenIds[i];
            bindings[childTokenId] = BoundPlot({
                familyToken: familyToken,
                boundAt: uint64(block.timestamp),
                boundBy: msg.sender
            });
            _addFamilyPlot(familyToken, childTokenId);
            emit PlotBound(childTokenId, familyToken, msg.sender, uint64(block.timestamp));
        }

        _syncCapacity(familyToken);
    }

    // ─── Helpers ──────────────────────────────────────────────────────────────
    function _addFamilyPlot(address familyToken, uint256 tokenId) internal {
        familyPlots[familyToken].push(tokenId);
        _familyPlotIndex[familyToken][tokenId] = familyPlots[familyToken].length;
    }

    function _removeFamilyPlot(address familyToken, uint256 tokenId) internal {
        uint256 index = _familyPlotIndex[familyToken][tokenId];
        require(index > 0, "FamilyPlotBinder: not in family");
        uint256[] storage plots = familyPlots[familyToken];
        uint256 lastTokenId = plots[plots.length - 1];
        plots[index - 1] = lastTokenId;
        _familyPlotIndex[familyToken][lastTokenId] = index;
        plots.pop();
        delete _familyPlotIndex[familyToken][tokenId];
    }

    function _syncCapacity(address familyToken) internal {
        if (rewards == address(0)) return;
        uint256 totalCapacity;
        uint256[] storage plots = familyPlots[familyToken];
        for (uint256 i = 0; i < plots.length; i++) {
            totalCapacity += IFamilyPlotNFTMinimal(plotNft).capacityOf(plots[i]);
        }
        IFamilyPlotRewards(rewards).updateCapacity(familyToken, totalCapacity);
    }

    function _getHead(address familyToken) internal view returns (address) {
        IFamilyLauncherMinimal.TokenInfo memory info = IFamilyLauncherMinimal(familyLauncher)
            .tokens(familyToken);
        require(info.familyVault != address(0), "FamilyPlotBinder: no vault");
        return IFamilyVaultMinimal(info.familyVault).head();
    }
}
