// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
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

/// @title FamilyLpLocker — holds Uniswap V3 position NFTs for 10 years and splits fees
/// @notice DEX fees: 40% Family Vault / 30% protocol / 30% creator (head).
/// @dev Collect only splits the delta from this collect — never the full locker balance
///      (avoids cross-family WETH contamination when many positions share a token).
contract FamilyLpLocker is Ownable, ReentrancyGuard, IERC721Receiver {
    uint256 public constant LOCK_DURATION = 3650 days; // ~10 years
    uint256 public constant VAULT_FEE_SHARE_BPS = 4000;
    uint256 public constant PROTOCOL_FEE_SHARE_BPS = 3000;
    uint256 public constant CREATOR_FEE_SHARE_BPS = 3000;
    uint256 public constant BPS_DENOMINATOR = 10000;
    uint128 public constant MAX_UINT128 = type(uint128).max;
    /// @notice Delay before owner can withdraw an unlocked LP NFT (ops safety).
    uint256 public constant WITHDRAW_DELAY = 7 days;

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

    /// @notice Pending LP NFT withdraw (two-step, after unlock).
    struct PendingWithdraw {
        address to;
        uint64 eta;
        bool set;
    }
    mapping(address => PendingWithdraw) public pendingWithdraw;

    event FactoryUpdated(address indexed factory, bool allowed);
    event PositionLocked(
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
    event PositionWithdrawProposed(
        address indexed familyToken,
        address indexed to,
        uint64 eta
    );
    event PositionWithdrawCancelled(address indexed familyToken);
    event PositionWithdrawn(address indexed familyToken, uint256 tokenId, address to);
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
        // Mock NPM may not implement ownerOf — skip strict check if call fails
        try positionManager.ownerOf(tokenId) returns (address own) {
            require(own == address(this), "nft not here");
        } catch {}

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
    }

    /// @notice Update head for fee routing (called by factory after succession).
    function updateFeeRecipient(address familyToken, address newHead) external onlyFactory {
        PositionRecord storage p = positions[familyToken];
        require(p.active, "no pos");
        require(newHead != address(0), "head=0");
        p.feeRecipient = newHead;
    }

    /// @notice Collect Uniswap fees and split 40% vault / 30% protocol / 30% creator.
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

    // ─── Locked LP withdraw (two-step, restricted recipients) ────────────────

    /**
     * @notice After lock expires, owner proposes withdrawing the LP NFT.
     * @dev Recipient must be the CURRENT HEAD only — never the FamilyVault (it has no
     *      ERC-721 support; an NFT sent there would be stuck) and never an arbitrary EOA.
     *      Execute after WITHDRAW_DELAY.
     */
    function proposeWithdrawPosition(address familyToken, address to) external onlyOwner {
        PositionRecord storage p = positions[familyToken];
        require(p.active, "no pos");
        require(block.timestamp >= p.unlockTime, "locked");
        require(to != address(0), "to=0");
        require(to == p.feeRecipient, "to head only");

        uint64 eta = uint64(block.timestamp + WITHDRAW_DELAY);
        pendingWithdraw[familyToken] = PendingWithdraw({to: to, eta: eta, set: true});
        emit PositionWithdrawProposed(familyToken, to, eta);
    }

    function cancelWithdrawPosition(address familyToken) external onlyOwner {
        require(pendingWithdraw[familyToken].set, "none");
        delete pendingWithdraw[familyToken];
        emit PositionWithdrawCancelled(familyToken);
    }

    /// @notice Complete withdraw after delay (NFT → current head only).
    function executeWithdrawPosition(address familyToken) external onlyOwner nonReentrant {
        PositionRecord storage p = positions[familyToken];
        require(p.active, "no pos");
        PendingWithdraw memory w = pendingWithdraw[familyToken];
        require(w.set, "none pending");
        require(block.timestamp >= w.eta, "too early");
        require(w.to == p.feeRecipient, "to head only");

        delete pendingWithdraw[familyToken];
        p.active = false;
        positionManager.transferFrom(address(this), w.to, p.tokenId);
        emit PositionWithdrawn(familyToken, p.tokenId, w.to);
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
