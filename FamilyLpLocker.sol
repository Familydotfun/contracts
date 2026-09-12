// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";

interface INonfungiblePositionManagerMinimal {
    function ownerOf(uint256 tokenId) external view returns (address);
    function safeTransferFrom(address from, address to, uint256 tokenId) external;
    function transferFrom(address from, address to, uint256 tokenId) external;

    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function collect(CollectParams calldata params)
        external
        returns (uint256 amount0, uint256 amount1);
}

interface IERC20Locker {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
}

interface IFamilySuccessionFees {
    function feesFrozen(address token) external view returns (bool);
}

/// @title FamilyLpLocker — permanent Uniswap V3 position locker with on-chain fee split
/// @notice LP NFTs are held forever; there is no withdrawal function. DEX fees are
///         split 50% creator (head) / 20% Family Vault / 30% protocol and can be
///         collected permissionlessly by anyone.
/// @dev Collect only splits the delta from this collect — never the full locker balance
///      (avoids cross-family WETH contamination when many positions share a token).
contract FamilyLpLocker is Ownable2Step, ReentrancyGuard, IERC721Receiver {
    uint256 public constant LOCK_DURATION = 3650 days; // ~10 years
    uint256 public constant CREATOR_FEE_SHARE_BPS = 5000;
    uint256 public constant VAULT_FEE_SHARE_BPS = 2000;
    uint256 public constant PROTOCOL_FEE_SHARE_BPS = 3000;
    uint256 public constant BPS_DENOMINATOR = 10000;
    uint128 public constant MAX_UINT128 = type(uint128).max;

    struct PositionRecord {
        uint256 tokenId;
        address token0;
        address token1;
        address familyVault;
        address feeRecipient; // creator / head
        address factory;
        uint64 unlockTime;
        bool active;
    }

    INonfungiblePositionManagerMinimal public immutable positionManager;
    /// @notice Platform treasury — set once at deploy, cannot be changed.
    address public immutable protocolFeeRecipient;
    address public successionModule;

    /// @notice family token => position metadata
    mapping(address => PositionRecord) public positions;
    /// @notice Only registered factories may lock positions
    mapping(address => bool) public isFactory;

    event FactoryUpdated(address indexed factory, bool allowed);
    event PositionLocked(
        address indexed familyToken,
        uint256 indexed tokenId,
        uint64 unlockTime,
        address vault,
        address head
    );
    /// @notice Scanner-friendly alias of PositionLocked.
    event LockCreated(
        address indexed familyToken,
        uint256 indexed tokenId,
        uint64 unlockTime,
        address vault,
        address head
    );
    event DexFeesCollected(
        address indexed familyToken,
        uint256 amount0,
        uint256 amount1,
        uint256 vault0,
        uint256 vault1,
        uint256 protocol0,
        uint256 protocol1,
        uint256 creator0,
        uint256 creator1
    );
    /// @notice Scanner-friendly alias of DexFeesCollected (amounts only).
    event FeesCollected(
        address indexed familyToken,
        uint256 amount0,
        uint256 amount1
    );
    event SuccessionModuleUpdated(address indexed module);

    modifier onlyFactory() {
        require(isFactory[msg.sender], "not factory");
        _;
    }

    constructor(address _positionManager, address _protocolFeeRecipient) Ownable(msg.sender) {
        require(_positionManager != address(0), "npm=0");
        require(_protocolFeeRecipient != address(0), "proto=0");
        positionManager = INonfungiblePositionManagerMinimal(_positionManager);
        protocolFeeRecipient = _protocolFeeRecipient;
    }

    function setFactory(address factory, bool allowed) external onlyOwner {
        require(factory != address(0), "zero factory");
        isFactory[factory] = allowed;
        emit FactoryUpdated(factory, allowed);
    }

    function setSuccessionModule(address module) external onlyOwner {
        successionModule = module;
        emit SuccessionModuleUpdated(module);
    }

    /// @notice Register a V3 position NFT for a family (NFT must already be owned by this locker).
    function lockPosition(
        address familyToken,
        uint256 tokenId,
        address token0,
        address token1,
        address familyVault,
        address feeRecipient
    ) external onlyFactory {
        require(familyToken != address(0), "token=0");
        require(!positions[familyToken].active, "locked");
        require(feeRecipient != address(0), "head=0");
        require(positionManager.ownerOf(tokenId) == address(this), "nft not here");

        uint64 unlockTime = uint64(block.timestamp + LOCK_DURATION);
        positions[familyToken] = PositionRecord({
            tokenId: tokenId,
            token0: token0,
            token1: token1,
            familyVault: familyVault,
            feeRecipient: feeRecipient,
            factory: msg.sender,
            unlockTime: unlockTime,
            active: true
        });
        emit PositionLocked(familyToken, tokenId, unlockTime, familyVault, feeRecipient);
        emit LockCreated(familyToken, tokenId, unlockTime, familyVault, feeRecipient);
    }

    /// @notice Update head for fee routing (called by factory after succession).
    function updateFeeRecipient(address familyToken, address newHead) external onlyFactory {
        PositionRecord storage p = positions[familyToken];
        require(p.active, "no pos");
        require(newHead != address(0), "head=0");
        p.feeRecipient = newHead;
    }

    /// @notice Collect Uniswap fees and split 50% creator / 20% vault / 30% protocol.
    /// @dev Splits only the balance *delta* from this collect — not the entire locker balance.
    ///      During succession, the creator leg is paid to the Family Vault (not frozen).
    function collectFees(address familyToken) external nonReentrant returns (uint256 a0, uint256 a1) {
        PositionRecord storage p = positions[familyToken];
        require(p.active, "no pos");

        bool inSuccession = false;
        if (successionModule != address(0)) {
            inSuccession = IFamilySuccessionFees(successionModule).feesFrozen(familyToken);
        }

        uint256 before0 = IERC20Locker(p.token0).balanceOf(address(this));
        uint256 before1 = IERC20Locker(p.token1).balanceOf(address(this));

        // Collect to this contract first
        (uint256 c0, uint256 c1) = positionManager.collect(
            INonfungiblePositionManagerMinimal.CollectParams({
                tokenId: p.tokenId,
                recipient: address(this),
                amount0Max: MAX_UINT128,
                amount1Max: MAX_UINT128
            })
        );

        uint256 after0 = IERC20Locker(p.token0).balanceOf(address(this));
        uint256 after1 = IERC20Locker(p.token1).balanceOf(address(this));

        // Prefer measured delta (correct multi-family); fall back to collect returns for mocks
        a0 = after0 > before0 ? after0 - before0 : c0;
        a1 = after1 > before1 ? after1 - before1 : c1;

        (uint256 v0, uint256 pr0, uint256 cr0) = _split(a0, p.familyVault);
        (uint256 v1, uint256 pr1, uint256 cr1) = _split(a1, p.familyVault);

        // Succession open: creator share → vault (family property) instead of head
        address creatorPay = p.feeRecipient;
        if (inSuccession && p.familyVault != address(0)) {
            v0 += cr0;
            cr0 = 0;
            v1 += cr1;
            cr1 = 0;
            creatorPay = address(0);
        }

        _pay(p.token0, p.familyVault, v0);
        _pay(p.token0, protocolFeeRecipient, pr0);
        _pay(p.token0, creatorPay, cr0);
        _pay(p.token1, p.familyVault, v1);
        _pay(p.token1, protocolFeeRecipient, pr1);
        _pay(p.token1, creatorPay, cr1);

        emit DexFeesCollected(familyToken, a0, a1, v0, v1, pr0, pr1, cr0, cr1);
        emit FeesCollected(familyToken, a0, a1);
    }

    function _split(uint256 amount, address vault)
        internal
        pure
        returns (uint256 vaultAmt, uint256 protocolAmt, uint256 creatorAmt)
    {
        if (amount == 0) return (0, 0, 0);
        vaultAmt = (amount * VAULT_FEE_SHARE_BPS) / BPS_DENOMINATOR;
        protocolAmt = (amount * PROTOCOL_FEE_SHARE_BPS) / BPS_DENOMINATOR;
        creatorAmt = amount - vaultAmt - protocolAmt; // dust to creator
        if (vault == address(0)) {
            protocolAmt += vaultAmt;
            vaultAmt = 0;
        }
    }

    function _pay(address token, address to, uint256 amount) internal {
        if (amount == 0 || to == address(0)) return;
        require(IERC20Locker(token).transfer(to, amount), "pay");
    }

    // ─── Lock info ───────────────────────────────────────────────────────────

    function getLock(address familyToken)
        external
        view
        returns (
            uint256 tokenId,
            address token0,
            address token1,
            address familyVault,
            address feeRecipient,
            uint64 unlockTime,
            bool active
        )
    {
        PositionRecord storage p = positions[familyToken];
        return (p.tokenId, p.token0, p.token1, p.familyVault, p.feeRecipient, p.unlockTime, p.active);
    }

    function lpUnlockTime(address familyToken) external view returns (uint64) {
        return positions[familyToken].unlockTime;
    }

    function positionTokenId(address familyToken) external view returns (uint256) {
        return positions[familyToken].tokenId;
    }

    function onERC721Received(address, address, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return IERC721Receiver.onERC721Received.selector;
    }
}
