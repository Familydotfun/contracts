// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {IFamilyPlot} from "./interfaces/IFamilyPlot.sol";

interface IFamilyPlotNFT is IFamilyPlot {
    function plots(uint256 tokenId) external view returns (Plot memory);
    function ownerOf(uint256 tokenId) external view returns (address);
    function burn(uint256 tokenId) external;
    function mintMerged(address to, MergedPlot calldata info) external returns (uint256);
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

/// @title FamilyPlotMerge — merge adjacent Family City plots into larger estates.
/// @notice Users can combine 4, 8, 16, 32, or 64 land plots into one merged NFT:
///         Block (2×2), Strip (2×4), Estate (4×4), Compound (4×8), District (8×8).
///
///         Merge flow:
///         1. User calls initiateMerge(tokenIds, size).
///         2. Child NFTs are locked in this contract.
///         3. Merged NFT is minted immediately to the user.
///         4. 7-day grace period starts. During this window the user can:
///            - executeChildTBA() to move assets out of child TBAs,
///            - cancelMerge() to undo and reclaim child plots.
///         5. After 7 days anyone (typically a keeper) calls finalizeMerge() to
///            burn the child NFTs and make the merge permanent.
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
    error MergedTbaNotEmpty();

    // ─── Constants ────────────────────────────────────────────────────────────
    uint256 public constant GRACE_PERIOD_SECONDS = 7 days;

    // ─── State ────────────────────────────────────────────────────────────────
    IFamilyPlotNFT public immutable plotNft;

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

    /// @notice Cancel a pending merge during the grace period.
    ///         Burns the merged NFT and returns the child plots to the original owner.
    function cancelMerge(uint256 mergeId) external {
        PendingMerge storage merge = pendingMerges[mergeId];
        if (merge.owner == address(0)) revert MergeNotFound();
        if (merge.finalized) revert GracePeriodExpired();
        if (block.timestamp > merge.initiatedAt + GRACE_PERIOD_SECONDS) revert GracePeriodExpired();
        if (plotNft.ownerOf(merge.mergedTokenId) != msg.sender) revert NotMergedOwner();

        // Optional safety: require the merged TBA to hold no ETH before cancellation.
        address mergedTba = _tbaOf(merge.mergedTokenId);
        if (mergedTba.balance > 0) revert MergedTbaNotEmpty();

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
    function finalizeMerge(uint256 mergeId) external {
        PendingMerge storage merge = pendingMerges[mergeId];
        if (merge.owner == address(0)) revert MergeNotFound();
        if (merge.finalized) revert GracePeriodExpired();
        if (block.timestamp < merge.initiatedAt + GRACE_PERIOD_SECONDS) revert GracePeriodActive();

        merge.finalized = true;

        // Burn child NFTs.
        for (uint256 i = 0; i < merge.childTokenIds.length; i++) {
            uint256 tid = merge.childTokenIds[i];
            childMerge[tid] = 0;
            plotNft.burn(tid);
        }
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

    // ─── Helpers ──────────────────────────────────────────────────────────────
    function _dimensionsOf(MergeSize size) internal pure returns (uint8 width, uint8 height) {
        if (size == MergeSize.Block) return (2, 2); // 4
        if (size == MergeSize.Strip) return (2, 4); // 8
        if (size == MergeSize.Estate) return (4, 4); // 16
        if (size == MergeSize.Compound) return (4, 8); // 32
        if (size == MergeSize.District) return (8, 8); // 64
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
