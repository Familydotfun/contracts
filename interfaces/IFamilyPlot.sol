// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IFamilyPlot — shared types & events for Family City plots.
/// @notice Plots are ERC-721 NFTs that a family head must buy and bind to a
///         family token before the family emblem can be displayed. Each plot
///         has an ERC-6551 token-bound account (TBA) that can hold RWAs and
///         receive fees.

interface IFamilyPlot {
    enum District {
        North,
        East,
        Central,
        West,
        South
    }

    struct Phase {
        uint256 basePrice;
        uint256 waterPremiumBps;
        uint8 waterPremiumRadius;
        uint256 maxSupply;
        uint256 minted;
        bool active;
        uint64 startTime;
        uint64 endTime;
    }

    struct Plot {
        int32 x;
        int32 y;
        District district;
        /// @notice Distance in tiles from the nearest water. 0 = water itself (not mintable).
        uint8 waterDistance;
        uint16 phaseId;
    }

    struct BoundPlot {
        address familyToken;
        uint64 boundAt;
        address boundBy;
    }

    enum MergeSize {
        None,
        Estate, // 4 plots (2x2)
        GreatHouse, // 16 plots (4x4)
        District, // 64 plots (8x8)
        Province, // 256 plots (16x16)
        Domain, // 1,024 plots (32x32)
        Realm // 4,096 plots (64x64)
    }

    struct MergedPlot {
        MergeSize size;
        uint8 width;
        uint8 height;
        int32 originX;
        int32 originY;
        uint256[] childTokenIds;
    }

    event PhaseAdded(
        uint16 indexed phaseId,
        uint256 basePrice,
        uint256 waterPremiumBps,
        uint8 waterPremiumRadius,
        uint256 maxSupply,
        uint64 startTime,
        uint64 endTime
    );
    event PhaseUpdated(uint16 indexed phaseId, bool active);
    event PlotMinted(
        uint256 indexed tokenId,
        address indexed buyer,
        int32 x,
        int32 y,
        District district,
        uint8 waterDistance,
        uint16 phaseId,
        uint256 price
    );
    event PlotBound(
        uint256 indexed tokenId,
        address indexed familyToken,
        address indexed boundBy,
        uint64 boundAt
    );
    event PlotUnbound(
        uint256 indexed tokenId,
        address indexed familyToken,
        address indexed unboundBy,
        uint64 unboundAt
    );
    event PlotsMerged(
        uint256 indexed mergedTokenId,
        address indexed owner,
        MergeSize size,
        uint8 width,
        uint8 height,
        uint256[] childTokenIds
    );
    event PlotsSplit(
        uint256 indexed parentTokenId,
        address indexed owner,
        MergeSize size,
        uint256[] childTokenIds
    );
    event ProceedsWithdrawn(address indexed to, uint256 amount);
}
