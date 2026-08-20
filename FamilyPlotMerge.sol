// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC1155} from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {IFamilyPlot} from "./interfaces/IFamilyPlot.sol";

interface IFamilyPlotNFT is IFamilyPlot {
    function plots(uint256 tokenId) external view returns (Plot memory);
    function ownerOf(uint256 tokenId) external view returns (address);
    function burn(uint256 tokenId) external;
    function mintMerged(address to, MergedPlot calldata info) external returns (uint256);
    function mintSplitChildren(address to, Plot[] calldata children) external returns (uint256[] memory);
    function isMerged(uint256 tokenId) external view returns (bool);
    function mergedPlotOf(uint256 tokenId) external view returns (MergedPlot memory);
    function predictTba(uint256 tokenId) external view returns (address);
    function tbaOf(uint256 tokenId) external returns (address);
}

interface IFamilyPlotTBA {
    function execute(address to, uint256 value, bytes calldata data, uint8 operation)
        external
        payable
        returns (bytes memory result);
}

interface IFamilyPlotBinder {
    function rebindToMerged(uint256[] calldata childTokenIds, uint256 mergedTokenId) external;
    function rebindToChildren(uint256 mergedTokenId, uint256[] calldata childTokenIds) external;
}

/// @title FamilyPlotMerge — merge adjacent Family City plots into larger territories.
/// @notice Users can combine plots into one merged NFT following the strict 4× hierarchy:
///         Estate (2×2 = 4), Great House (4×4 = 16), District (8×8 = 64), etc.
///
///         Merge flow:
///         1. User calls initiateMerge(tokenIds, size).
///         2. Child NFTs are locked in this contract.
///         3. Merged NFT is minted immediately to the user.
///         4. 7-day grace period starts. During this window the user can:
///            - executeChildTBA() / executeMergedTBA() to move assets out of TBAs,
///            - cancelMerge() to undo and reclaim child plots.
///         5. After 7 days anyone (typically a keeper) calls finalizeMerge() with a
///            TokenCheck[] list to burn the child NFTs. finalizeMerge reverts if any
///            declared asset is still in a child TBA, preventing accidental lock.
///
///         Split flow:
///         1. Owner of a merged NFT calls split(parentTokenId, tokens) after sweeping
///            the merged TBA via executeMergedTBA().
///         2. The merged TBA must be empty for the supplied TokenCheck list.
///         3. The merged NFT is burned and the child plots are re-minted and rebound.
contract FamilyPlotMerge is IFamilyPlot, Ownable2Step {
    // ─── Errors ──────────────────────────────────────────────────────────────
    error InvalidMergeSize();
    error WrongPlotCount();
    error NotPlotOwner();
    error NotMergedOwner();
    error NotContiguous();
    error WaterPlot();
    error PlotAlreadyMerged();
    error ShapeMismatch();
    error MergeNotFound();
    error GracePeriodActive();
    error GracePeriodExpired();
    error InvalidChild();
    error NotMerged();
    error TbaNotEmpty();
    error TbaHoldsToken(address token);
    error TbaHoldsNft(address token, uint256 tokenId);

    /// @notice Token types used when checking that a TBA is empty before burn/split.
    enum TokenKind { ERC20, ERC721, ERC1155 }

    struct TokenCheck {
        address token;
        TokenKind kind;
        uint256 id; // tokenId for ERC721/ERC1155; ignored for ERC20
    }

    // ─── Constants ────────────────────────────────────────────────────────────
    uint256 public constant GRACE_PERIOD_SECONDS = 7 days;

    // ─── State ────────────────────────────────────────────────────────────────
    IFamilyPlotNFT public immutable plotNft;
    IFamilyPlotBinder public binder;

    struct PendingMerge {
        address owner;
        uint256 mergedTokenId;
        uint256[] childTokenIds;
        MergeSize size;
        uint64 initiatedAt;
        bool finalized;
    }

    /// @notice mergeId => pending merge details.
    mapping(uint256 => PendingMerge) public pendingMerges;
    /// @notice child plot tokenId => mergeId.
    mapping(uint256 => uint256) public childMerge;
    uint256 public mergeCount;

    // ─── Constructor ──────────────────────────────────────────────────────────
    constructor(address _plotNft, address initialOwner) Ownable(initialOwner) {
        require(_plotNft != address(0), "FamilyPlotMerge: plotNft=0");
        plotNft = IFamilyPlotNFT(_plotNft);
    }

    // ─── Admin ────────────────────────────────────────────────────────────────
    function setBinder(address _binder) external onlyOwner {
        require(_binder != address(0), "FamilyPlotMerge: binder=0");
        binder = IFamilyPlotBinder(_binder);
    }

    // ─── Merge lifecycle ──────────────────────────────────────────────────────
    /// @notice Initiate a merge. Child plots are locked, merged NFT is minted immediately.
    /// @param tokenIds The individual plot tokenIds to merge.
    /// @param size Expected merge size/category.
    /// @return mergeId The id of the pending merge.
    /// @return mergedTokenId The newly minted merged plot NFT.
    function initiateMerge(
        uint256[] calldata tokenIds,
        MergeSize size
    ) external returns (uint256 mergeId, uint256 mergedTokenId) {
        (uint8 width, uint8 height) = _dimensionsOf(size);
        if (width == 0) revert InvalidMergeSize();
        if (tokenIds.length != uint256(width) * uint256(height)) revert WrongPlotCount();

        // Collect plot coordinates and validate ownership.
        Plot[] memory childPlots = new Plot[](tokenIds.length);
        int32 originX;
        int32 originY;
        for (uint256 i = 0; i < tokenIds.length; i++) {
            uint256 tid = tokenIds[i];
            if (plotNft.ownerOf(tid) != msg.sender) revert NotPlotOwner();
            if (childMerge[tid] != 0) revert PlotAlreadyMerged();

            Plot memory p = plotNft.plots(tid);
            if (p.waterDistance == 0) revert WaterPlot();

            childPlots[i] = p;
        }

        // Validate the plots form a contiguous rectangle of the expected dimensions.
        (originX, originY) = _validateRectangle(childPlots, width, height);

        // Transfer child plots to this contract (lock them).
        for (uint256 i = 0; i < tokenIds.length; i++) {
            uint256 tid = tokenIds[i];
            IERC721(address(plotNft)).transferFrom(msg.sender, address(this), tid);
            childMerge[tid] = mergeCount + 1;
        }

        // Mint merged NFT to user immediately.
        MergedPlot memory info = MergedPlot({
            size: size,
            width: width,
            height: height,
            originX: originX,
            originY: originY,
            childTokenIds: tokenIds
        });
        mergedTokenId = plotNft.mintMerged(msg.sender, info);

        // Rebind family binding from children to the merged territory if applicable.
        if (address(binder) != address(0)) {
            binder.rebindToMerged(tokenIds, mergedTokenId);
        }

        // Record pending merge.
        mergeId = ++mergeCount;
        pendingMerges[mergeId] = PendingMerge({
            owner: msg.sender,
            mergedTokenId: mergedTokenId,
            childTokenIds: tokenIds,
            size: size,
            initiatedAt: uint64(block.timestamp),
            finalized: false
        });

        emit PlotsMerged(mergedTokenId, msg.sender, size, width, height, tokenIds);
    }

    /// @notice Execute a call from a child TBA during the grace period.
    ///         Only the merged NFT owner may call. Used to move assets out.
    function executeChildTBA(
        uint256 mergeId,
        uint256 childTokenId,
        address to,
        uint256 value,
        bytes calldata data
    ) external payable returns (bytes memory result) {
        PendingMerge storage merge = pendingMerges[mergeId];
        if (merge.owner == address(0)) revert MergeNotFound();
        if (merge.finalized) revert GracePeriodExpired();
        if (plotNft.ownerOf(merge.mergedTokenId) != msg.sender) revert NotMergedOwner();

        uint256 expectedMerge = childMerge[childTokenId];
        if (expectedMerge != mergeId) revert InvalidChild();

        // Deploy the child TBA if it does not exist yet.
        address tba = plotNft.tbaOf(childTokenId);
        return IFamilyPlotTBA(tba).execute{value: msg.value}(to, value, data, 0);
    }

    /// @notice Execute a call from the merged TBA during the grace period.
    ///         Only the merged NFT owner may call. Used to sweep assets before
    ///         cancelMerge() or split().
    function executeMergedTBA(
        uint256 mergeId,
        address to,
        uint256 value,
        bytes calldata data
    ) external payable returns (bytes memory result) {
        PendingMerge storage merge = pendingMerges[mergeId];
        if (merge.owner == address(0)) revert MergeNotFound();
        if (merge.finalized) revert GracePeriodExpired();
        if (plotNft.ownerOf(merge.mergedTokenId) != msg.sender) revert NotMergedOwner();

        address tba = _tbaOf(merge.mergedTokenId);
        return IFamilyPlotTBA(tba).execute{value: msg.value}(to, value, data, 0);
    }

    /// @notice Cancel a pending merge during the grace period.
    ///         Burns the merged NFT and returns the child plots to the original owner.
    /// @param tokens Token contracts/ids to verify are absent from the merged TBA.
    function cancelMerge(uint256 mergeId, TokenCheck[] calldata tokens) external {
        PendingMerge storage merge = pendingMerges[mergeId];
        if (merge.owner == address(0)) revert MergeNotFound();
        if (merge.finalized) revert GracePeriodExpired();
        if (block.timestamp > merge.initiatedAt + GRACE_PERIOD_SECONDS) revert GracePeriodExpired();
        if (plotNft.ownerOf(merge.mergedTokenId) != msg.sender) revert NotMergedOwner();

        // Require the merged TBA to be empty before burning the merged NFT.
        _requireTbaEmpty(_tbaOf(merge.mergedTokenId), tokens);

        // Burn the merged NFT.
        plotNft.burn(merge.mergedTokenId);

        // Return child plots to owner.
        for (uint256 i = 0; i < merge.childTokenIds.length; i++) {
            uint256 tid = merge.childTokenIds[i];
            childMerge[tid] = 0;
            IERC721(address(plotNft)).transferFrom(address(this), merge.owner, tid);
        }

        delete pendingMerges[mergeId];
    }

    /// @notice Finalize a merge after the 7-day grace period.
    ///         Burns child NFTs permanently. Callable by anyone (keeper).
    /// @param tokens Token contracts/ids to verify are absent from every child TBA.
    function finalizeMerge(uint256 mergeId, TokenCheck[] calldata tokens) external {
        PendingMerge storage merge = pendingMerges[mergeId];
        if (merge.owner == address(0)) revert MergeNotFound();
        if (merge.finalized) revert GracePeriodExpired();
        if (block.timestamp < merge.initiatedAt + GRACE_PERIOD_SECONDS) revert GracePeriodActive();

        // Verify every child TBA is empty for the supplied asset list before burning.
        for (uint256 i = 0; i < merge.childTokenIds.length; i++) {
            _requireTbaEmpty(_tbaOf(merge.childTokenIds[i]), tokens);
        }

        merge.finalized = true;

        // Burn child NFTs.
        for (uint256 i = 0; i < merge.childTokenIds.length; i++) {
            uint256 tid = merge.childTokenIds[i];
            childMerge[tid] = 0;
            plotNft.burn(tid);
        }
    }

    /// @notice Split a merged territory back into individual plots.
    ///         The merged TBA must be empty. Burns the merged NFT and re-mints children.
    /// @param tokens Token contracts/ids to verify are absent from the merged TBA.
    function split(uint256 parentTokenId, TokenCheck[] calldata tokens) external returns (uint256[] memory newTokenIds) {
        if (plotNft.ownerOf(parentTokenId) != msg.sender) revert NotPlotOwner();

        MergedPlot memory parent = plotNft.mergedPlotOf(parentTokenId);
        if (parent.size == MergeSize.None) revert NotMerged();

        // Require the merged TBA to be empty so assets are not stranded.
        _requireTbaEmpty(_tbaOf(parentTokenId), tokens);

        // Reconstruct child plot data from the original (burned) token records.
        Plot[] memory children = new Plot[](parent.childTokenIds.length);
        for (uint256 i = 0; i < parent.childTokenIds.length; i++) {
            children[i] = plotNft.plots(parent.childTokenIds[i]);
        }

        // Burn merged NFT and re-mint children with new tokenIds.
        plotNft.burn(parentTokenId);
        newTokenIds = plotNft.mintSplitChildren(msg.sender, children);

        // Rebind family binding from merged territory to the first child plot.
        if (address(binder) != address(0)) {
            binder.rebindToChildren(parentTokenId, newTokenIds);
        }

        emit PlotsSplit(parentTokenId, msg.sender, parent.size, newTokenIds);
    }

    // ─── Views ────────────────────────────────────────────────────────────────
    function canFinalize(uint256 mergeId) external view returns (bool) {
        PendingMerge storage merge = pendingMerges[mergeId];
        if (merge.owner == address(0) || merge.finalized) return false;
        return block.timestamp >= merge.initiatedAt + GRACE_PERIOD_SECONDS;
    }

    function _tbaOf(uint256 tokenId) internal view returns (address) {
        return plotNft.predictTba(tokenId);
    }

    /// @notice Verify a TBA holds no ETH, ERC-20, ERC-721 or ERC-1155 assets.
    /// @dev The caller supplies the token list because a contract cannot enumerate
    ///      unknown tokens held by an address.
    function _requireTbaEmpty(address tba, TokenCheck[] calldata tokens) internal view {
        if (tba.balance > 0) revert TbaNotEmpty();

        for (uint256 i = 0; i < tokens.length; i++) {
            TokenCheck memory check = tokens[i];
            if (check.kind == TokenKind.ERC20) {
                if (IERC20(check.token).balanceOf(tba) > 0) revert TbaHoldsToken(check.token);
            } else if (check.kind == TokenKind.ERC721) {
                try IERC721(check.token).ownerOf(check.id) returns (address owner) {
                    if (owner == tba) revert TbaHoldsNft(check.token, check.id);
                } catch {}
            } else if (check.kind == TokenKind.ERC1155) {
                if (IERC1155(check.token).balanceOf(tba, check.id) > 0) revert TbaHoldsToken(check.token);
            }
        }
    }

    // ─── Helpers ──────────────────────────────────────────────────────────────
    function _dimensionsOf(MergeSize size) internal pure returns (uint8 width, uint8 height) {
        if (size == MergeSize.Estate) return (2, 2); // 4
        if (size == MergeSize.GreatHouse) return (4, 4); // 16
        if (size == MergeSize.District) return (8, 8); // 64
        if (size == MergeSize.Province) return (16, 16); // 256
        if (size == MergeSize.Domain) return (32, 32); // 1,024
        if (size == MergeSize.Realm) return (64, 64); // 4,096
        return (0, 0);
    }

    function _validateRectangle(
        Plot[] memory childPlots,
        uint8 width,
        uint8 height
    ) internal pure returns (int32 originX, int32 originY) {
        // Find min x and y to use as origin.
        originX = childPlots[0].x;
        originY = childPlots[0].y;
        for (uint256 i = 1; i < childPlots.length; i++) {
            if (childPlots[i].x < originX) originX = childPlots[i].x;
            if (childPlots[i].y < originY) originY = childPlots[i].y;
        }

        // Build a bitmap of occupied coordinates.
        bool[][] memory occupied = new bool[][](height);
        for (uint8 y = 0; y < height; y++) {
            occupied[y] = new bool[](width);
        }

        for (uint256 i = 0; i < childPlots.length; i++) {
            int32 dx = childPlots[i].x - originX;
            int32 dy = childPlots[i].y - originY;
            if (dx < 0 || dx >= int32(uint32(width))) revert NotContiguous();
            if (dy < 0 || dy >= int32(uint32(height))) revert NotContiguous();
            uint256 ux = uint256(int256(dx));
            uint256 uy = uint256(int256(dy));
            if (occupied[uy][ux]) revert NotContiguous();
            occupied[uy][ux] = true;
        }

        // Ensure every slot in the rectangle is filled.
        for (uint8 y = 0; y < height; y++) {
            for (uint8 x = 0; x < width; x++) {
                if (!occupied[y][x]) revert ShapeMismatch();
            }
        }
    }
}
