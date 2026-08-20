// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ERC721Enumerable} from "@openzeppelin/contracts/token/ERC721/extensions/ERC721Enumerable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";

import {IFamilyPlot} from "./interfaces/IFamilyPlot.sol";
import {IERC6551Registry} from "./erc6551/ERC6551Registry.sol";

/// @title FamilyPlotNFT — ERC-721 land plots for Family City.
/// @notice Families buy a plot NFT, then bind it on-chain to their family token.
///         Each plot has an ERC-6551 TBA that can hold RWAs and receive fees.
contract FamilyPlotNFT is
    IFamilyPlot,
    ERC721,
    ERC721Enumerable,
    Ownable2Step,
    Pausable,
    ReentrancyGuard
{
    // ─── Errors ──────────────────────────────────────────────────────────────
    error InvalidPhase();
    error PhaseNotActive();
    error PhaseNotStarted();
    error PhaseEnded();
    error PhaseSoldOut();
    error InvalidPlot();
    error PlotAlreadyMinted();
    error InsufficientPayment(uint256 required, uint256 sent);
    error NothingToWithdraw();
    error BinderNotSet();

    // ─── Constants ────────────────────────────────────────────────────────────
    uint256 public constant BPS_DENOMINATOR = 10_000;
    bytes32 public constant TBA_SALT = bytes32(0);

    // ─── State ────────────────────────────────────────────────────────────────
    /// @notice ERC-6551 registry used to compute/create TBAs.
    address public immutable tbaRegistry;
    /// @notice ERC-6551 account implementation deployed for each plot.
    address public immutable tbaImplementation;
    /// @notice Optional platform fee recipient. If zero, proceeds go only to owner.
    address public immutable platformFeeRecipient;

    /// @notice Merkle root of the allowlisted plot list.
    ///         Each leaf is keccak256(abi.encode(x, y, district, waterDistance)).
    ///         waterDistance == 0 means water itself and is not mintable.
    bytes32 public merkleRoot;

    /// @notice Sequential phase id counter.
    uint16 public phaseCount;
    /// @notice phaseId => Phase config.
    mapping(uint16 => Phase) public phases;
    /// @notice tokenId => Plot attributes.
    mapping(uint256 => Plot) public plots;
    /// @notice (x,y) => true if a plot at these coordinates has been minted.
    mapping(int32 => mapping(int32 => bool)) public plotMinted;
    /// @notice Total plots minted across all phases.
    uint256 public totalMinted;

    /// @notice Authorized merge contract. Zero = no merger set.
    address public merger;

    /// @notice tokenId => merged plot info (only for merged NFTs).
    mapping(uint256 => MergedPlot) public mergedPlots;

    /// @notice Tracks accumulated proceeds available for withdrawal.
    uint256 public proceeds;

    // ─── Constructor ──────────────────────────────────────────────────────────
    constructor(
        string memory name,
        string memory symbol,
        address _tbaRegistry,
        address _tbaImplementation,
        address _platformFeeRecipient,
        address initialOwner
    ) ERC721(name, symbol) Ownable(initialOwner) {
        require(_tbaRegistry != address(0), "FamilyPlotNFT: registry=0");
        require(_tbaImplementation != address(0), "FamilyPlotNFT: impl=0");
        tbaRegistry = _tbaRegistry;
        tbaImplementation = _tbaImplementation;
        platformFeeRecipient = _platformFeeRecipient;
    }

    // ─── Admin ────────────────────────────────────────────────────────────────
    /// @notice Set the Merkle root for valid plot coordinates.
    function setMerkleRoot(bytes32 root) external onlyOwner {
        merkleRoot = root;
    }

    /// @notice Add a new sales phase.
    function addPhase(
        uint256 basePrice,
        uint256 waterPremiumBps,
        uint8 waterPremiumRadius,
        uint256 maxSupply,
        uint64 startTime,
        uint64 endTime
    ) external onlyOwner returns (uint16 phaseId) {
        require(basePrice > 0, "FamilyPlotNFT: basePrice=0");
        require(waterPremiumBps <= BPS_DENOMINATOR * 5, "FamilyPlotNFT: premium too high"); // max 5x
        require(maxSupply > 0, "FamilyPlotNFT: maxSupply=0");

        phaseId = ++phaseCount;
        phases[phaseId] = Phase({
            basePrice: basePrice,
            waterPremiumBps: waterPremiumBps,
            waterPremiumRadius: waterPremiumRadius,
            maxSupply: maxSupply,
            minted: 0,
            active: false,
            startTime: startTime,
            endTime: endTime
        });

        emit PhaseAdded(phaseId, basePrice, waterPremiumBps, waterPremiumRadius, maxSupply, startTime, endTime);
    }

    /// @notice Activate or deactivate a phase.
    function setPhaseActive(uint16 phaseId, bool active) external onlyOwner {
        Phase storage phase = phases[phaseId];
        require(phase.basePrice > 0, "FamilyPlotNFT: invalid phase");
        phase.active = active;
        emit PhaseUpdated(phaseId, active);
    }

    /// @notice Pause/unpause minting and transfers.
    function setPaused(bool paused) external onlyOwner {
        paused ? _pause() : _unpause();
    }

    /// @notice Set the authorized merge contract.
    function setMerger(address _merger) external onlyOwner {
        merger = _merger;
    }

    // ─── Minting ──────────────────────────────────────────────────────────────
    struct PlotParams {
        int32 x;
        int32 y;
        District district;
        /// @notice 0 = water (not mintable), 1+ = land distance from nearest water.
        uint8 waterDistance;
        uint16 phaseId;
    }

    /// @notice Mint a plot NFT during an active phase.
    /// @param plot Plot coordinates/attributes, verified against the Merkle root.
    /// @param proof Merkle proof that this plot is in the allowlisted city grid.
    function mint(
        PlotParams calldata plot,
        bytes32[] calldata proof
    ) external payable whenNotPaused nonReentrant returns (uint256 tokenId) {
        Phase storage phase = phases[plot.phaseId];
        if (phase.basePrice == 0) revert InvalidPhase();
        if (!phase.active) revert PhaseNotActive();
        if (phase.startTime > 0 && block.timestamp < phase.startTime) revert PhaseNotStarted();
        if (phase.endTime > 0 && block.timestamp > phase.endTime) revert PhaseEnded();
        if (phase.minted >= phase.maxSupply) revert PhaseSoldOut();

        // Water tiles are not mintable.
        if (plot.waterDistance == 0) revert InvalidPlot();

        // Verify plot is in the allowlist.
        bytes32 leaf = keccak256(
            abi.encodePacked(plot.x, plot.y, uint8(plot.district), plot.waterDistance)
        );
        require(MerkleProof.verify(proof, merkleRoot, leaf), "FamilyPlotNFT: invalid proof");

        // Verify uniqueness.
        if (plotMinted[plot.x][plot.y]) revert PlotAlreadyMinted();

        // Verify payment.
        uint256 price = _priceOf(phase, plot.waterDistance);
        if (msg.value < price) revert InsufficientPayment(price, msg.value);

        // Mint.
        tokenId = ++totalMinted;
        plotMinted[plot.x][plot.y] = true;
        plots[tokenId] = Plot({
            x: plot.x,
            y: plot.y,
            district: plot.district,
            waterDistance: plot.waterDistance,
            phaseId: plot.phaseId
        });
        phase.minted++;
        proceeds += price;

        _safeMint(msg.sender, tokenId);

        // Refund overpayment.
        if (msg.value > price) {
            (bool ok, ) = payable(msg.sender).call{value: msg.value - price}("");
            require(ok, "FamilyPlotNFT: refund failed");
        }

        emit PlotMinted(
            tokenId,
            msg.sender,
            plot.x,
            plot.y,
            plot.district,
            plot.waterDistance,
            plot.phaseId,
            price
        );
    }

    /// @notice Compute the mint price for a plot in a given phase.
    function priceOf(PlotParams calldata plot) external view returns (uint256) {
        Phase storage phase = phases[plot.phaseId];
        require(phase.basePrice > 0, "FamilyPlotNFT: invalid phase");
        return _priceOf(phase, plot.waterDistance);
    }

    function _priceOf(Phase storage phase, uint8 waterDistance) internal view returns (uint256) {
        uint256 price = phase.basePrice;
        // Land within waterPremiumRadius tiles of water pays the premium.
        if (waterDistance > 0 && waterDistance <= phase.waterPremiumRadius) {
            price += (price * phase.waterPremiumBps) / BPS_DENOMINATOR;
        }
        return price;
    }

    // ─── Merged plot minting ──────────────────────────────────────────────────
    error OnlyMerger();
    error AlreadyMerged();

    /// @notice Mint a merged plot NFT. Callable only by the authorized merger contract.
    function mintMerged(address to, MergedPlot calldata info) external returns (uint256 tokenId) {
        if (msg.sender != merger) revert OnlyMerger();
        if (info.size == MergeSize.None) revert InvalidPlot();

        tokenId = ++totalMinted;
        mergedPlots[tokenId] = info;
        _safeMint(to, tokenId);

        emit PlotsMerged(tokenId, to, info.size, info.width, info.height, info.childTokenIds);
    }

    /// @notice Re-mint child plots during a split. Callable only by the merger contract.
    function mintSplitChildren(
        address to,
        Plot[] calldata children
    ) external returns (uint256[] memory tokenIds) {
        if (msg.sender != merger) revert OnlyMerger();
        uint256 n = children.length;
        tokenIds = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            Plot memory p = children[i];
            if (plotMinted[p.x][p.y]) revert PlotAlreadyMinted();
            uint256 tokenId = ++totalMinted;
            plotMinted[p.x][p.y] = true;
            plots[tokenId] = p;
            _safeMint(to, tokenId);
            tokenIds[i] = tokenId;
        }
    }

    /// @notice Check whether a token is a merged plot.
    function isMerged(uint256 tokenId) external view returns (bool) {
        return mergedPlots[tokenId].size != MergeSize.None;
    }

    /// @notice Return the merged info for a token.
    function mergedPlotOf(uint256 tokenId) external view returns (MergedPlot memory) {
        return mergedPlots[tokenId];
    }

    /// @notice Burn a plot. Only the merger contract may call this (for merges/splits).
    function burn(uint256 tokenId) external {
        if (msg.sender != merger) revert OnlyMerger();
        // For individual plots, free the coordinate so it can be re-minted on split.
        if (mergedPlots[tokenId].size == MergeSize.None) {
            Plot storage p = plots[tokenId];
            delete plotMinted[p.x][p.y];
        }
        _burn(tokenId);
    }

    // ─── ERC-6551 TBA ─────────────────────────────────────────────────────────
    /// @notice Create (if needed) and return the TBA address for a plot.
    function tbaOf(uint256 tokenId) external returns (address) {
        require(_ownerOf(tokenId) != address(0), "FamilyPlotNFT: token not minted");
        return
            IERC6551Registry(tbaRegistry).createAccount(
                tbaImplementation,
                TBA_SALT,
                block.chainid,
                address(this),
                tokenId
            );
    }

    /// @notice Predict the TBA address for a plot without deploying it.
    function predictTba(uint256 tokenId) external view returns (address) {
        return
            IERC6551Registry(tbaRegistry).account(
                tbaImplementation,
                TBA_SALT,
                block.chainid,
                address(this),
                tokenId
            );
    }

    // ─── Proceeds ─────────────────────────────────────────────────────────────
    /// @notice Withdraw accumulated mint proceeds.
    function withdrawProceeds(address to) external onlyOwner nonReentrant {
        uint256 amount = proceeds;
        if (amount == 0) revert NothingToWithdraw();
        proceeds = 0;

        (bool ok, ) = payable(to).call{value: amount}("");
        require(ok, "FamilyPlotNFT: withdraw failed");
        emit ProceedsWithdrawn(to, amount);
    }

    // ─── URI ──────────────────────────────────────────────────────────────────
    /// @notice Return on-chain metadata for a plot.
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);

        // Merged plot metadata.
        MergedPlot storage merged = mergedPlots[tokenId];
        if (merged.size != MergeSize.None) {
            return _mergedTokenURI(tokenId, merged);
        }

        Plot storage plot = plots[tokenId];

        // Minimal on-chain JSON; frontend can enrich with family emblem if bound.
        return
            string(
                abi.encodePacked(
                    "data:application/json;base64,",
                    Base64.encode(
                        bytes(
                            abi.encodePacked(
                                '{"name":"Family Plot #',
                                _uintToString(tokenId),
                                '","description":"Family City land plot.",',
                                '"attributes":[',
                                '{"trait_type":"X","value":',
                                _intToString(plot.x),
                                '},',
                                '{"trait_type":"Y","value":',
                                _intToString(plot.y),
                                '},',
                                '{"trait_type":"District","value":"',
                                _districtName(plot.district),
                                '"},',
                                '{"trait_type":"Water Distance","display_type":"number","value":',
                                _uintToString(plot.waterDistance),
                                '},',
                                '{"trait_type":"Phase","display_type":"number","value":',
                                _uintToString(plot.phaseId),
                                '}],',
                                '"image":""}'
                            )
                        )
                    )
                )
            );
    }

    function _mergedTokenURI(uint256 tokenId, MergedPlot storage merged) internal view returns (string memory) {
        return
            string(
                abi.encodePacked(
                    "data:application/json;base64,",
                    Base64.encode(
                        bytes(
                            abi.encodePacked(
                                '{"name":"Family ',
                                _mergeSizeName(merged.size),
                                ' #',
                                _uintToString(tokenId),
                                '","description":"Merged Family City land.",',
                                '"attributes":[',
                                '{"trait_type":"Type","value":"',
                                _mergeSizeName(merged.size),
                                '"},',
                                '{"trait_type":"Width","value":',
                                _uintToString(merged.width),
                                '},',
                                '{"trait_type":"Height","value":',
                                _uintToString(merged.height),
                                '},',
                                '{"trait_type":"Origin X","value":',
                                _intToString(merged.originX),
                                '},',
                                '{"trait_type":"Origin Y","value":',
                                _intToString(merged.originY),
                                '},',
                                '{"trait_type":"Plots","display_type":"number","value":',
                                _uintToString(merged.childTokenIds.length),
                                '}],',
                                '"image":""}'
                            )
                        )
                    )
                )
            );
    }

    function _mergeSizeName(MergeSize size) internal pure returns (string memory) {
        if (size == MergeSize.Estate) return "Estate";
        if (size == MergeSize.GreatHouse) return "Great House";
        if (size == MergeSize.District) return "District";
        if (size == MergeSize.Province) return "Province";
        if (size == MergeSize.Domain) return "Domain";
        if (size == MergeSize.Realm) return "Realm";
        return "";
    }

    /// @notice Return the economic capacity of a token. Plot=1, Estate=4, GreatHouse=16, District=64, Province=256, Domain=1,024, Realm=4,096.
    function capacityOf(uint256 tokenId) external view returns (uint256) {
        MergedPlot storage merged = mergedPlots[tokenId];
        if (merged.size != MergeSize.None) {
            return uint256(merged.width) * uint256(merged.height);
        }
        if (_ownerOf(tokenId) != address(0)) return 1;
        return 0;
    }

    // ─── Overrides ────────────────────────────────────────────────────────────
    function _update(
        address to,
        uint256 tokenId,
        address auth
    ) internal override(ERC721, ERC721Enumerable) returns (address) {
        return super._update(to, tokenId, auth);
    }

    function _increaseBalance(
        address account,
        uint128 value
    ) internal override(ERC721, ERC721Enumerable) {
        super._increaseBalance(account, value);
    }

    function supportsInterface(
        bytes4 interfaceId
    ) public view override(ERC721, ERC721Enumerable) returns (bool) {
        return super.supportsInterface(interfaceId);
    }

    // ─── Helpers ──────────────────────────────────────────────────────────────
    function _uintToString(uint256 value) internal pure returns (string memory) {
        if (value == 0) return "0";
        uint256 temp = value;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(digits);
        while (value != 0) {
            digits--;
            buffer[digits] = bytes1(uint8(48 + (value % 10)));
            value /= 10;
        }
        return string(buffer);
    }

    function _intToString(int32 value) internal pure returns (string memory) {
        if (value == 0) return "0";
        bool negative = value < 0;
        // Use int256 to avoid overflow on type(int32).min.
        uint256 abs = negative ? uint256(-int256(value)) : uint256(int256(value));
        uint256 temp = abs;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(negative ? digits + 1 : digits);
        if (negative) buffer[0] = "-";
        while (abs != 0) {
            digits--;
            buffer[negative ? digits + 1 : digits] = bytes1(uint8(48 + (abs % 10)));
            abs /= 10;
        }
        return string(buffer);
    }

    function _districtName(District district) internal pure returns (string memory) {
        if (district == District.North) return "North";
        if (district == District.East) return "East";
        if (district == District.Central) return "Central";
        if (district == District.West) return "West";
        return "South";
    }
}
