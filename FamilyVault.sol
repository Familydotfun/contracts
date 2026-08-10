// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";

/// @title FamilyVault — Family treasury: a pure asset container.
/// @notice Holds ETH, ERC-20s and ERC-721s (endowment, fee share, community purchases).
///         Holds assets ONLY — all governance lives in a separate FamilyGovernance
///         contract, which is the sole authorized `controller`. Assets move only when
///         the controller calls sendETH / sendToken / sendNFT.
/// @dev Head is succession/UI only. Until a controller is attached (setController),
///      the vault is frozen (receive-only). The controller can be rotated by the
///      current controller itself (governance upgrades without moving assets).

interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface IERC721Minimal {
    function safeTransferFrom(address from, address to, uint256 tokenId) external;
    function ownerOf(uint256 tokenId) external view returns (address);
}

contract FamilyVault is ReentrancyGuard, IERC721Receiver {
    address public immutable familyToken;
    address public immutable factory;
    address public immutable founder;
    address public immutable quoteToken;

    bool public endowmentReceived;
    uint256 public endowmentTokens;

    /// @notice Succession head (display / product). Cannot move funds.
    address public head;

    /// @notice Governance contract authorized to move assets. Set by founder/head via
    ///         two-step acceptance; rotatable by the current controller (governance migration).
    address public controller;
    /// @notice Controller nominee awaiting acceptance. Founder/head can cancel/replace.
    address public pendingController;

    // ─── Events ──────────────────────────────────────────────────────────────
    event EndowmentReceived(uint256 amount);
    event QuoteReceived(address indexed from, uint256 amount);
    event NativeReceived(address indexed from, uint256 amount);
    event HeadUpdated(address indexed oldHead, address indexed newHead);
    event ControllerNominated(address indexed nominee);
    event ControllerNominationCancelled(address indexed nominee);
    event ControllerSet(address indexed controller);
    event ControllerRotated(address indexed oldController, address indexed newController);
    event AssetSent(address indexed token, address indexed to, uint256 amount);
    event NftSent(address indexed nft, address indexed to, uint256 tokenId);

    modifier onlyFactory() {
        require(msg.sender == factory, "only factory");
        _;
    }

    modifier onlyController() {
        require(msg.sender == controller, "only controller");
        _;
    }

    constructor(
        address _familyToken,
        address _founder,
        address _quoteToken,
        address _factory
    ) {
        require(_familyToken != address(0), "token=0");
        require(_founder != address(0), "founder=0");
        require(_factory != address(0), "factory=0");
        familyToken = _familyToken;
        founder = _founder;
        quoteToken = _quoteToken;
        factory = _factory;
        head = _founder;
    }

    // ─── Factory hooks ───────────────────────────────────────────────────────

    function receiveEndowment(uint256 amount) external onlyFactory {
        require(!endowmentReceived, "already received");
        require(amount > 0, "amount=0");
        require(IERC20Minimal(familyToken).balanceOf(address(this)) >= amount, "balance low");
        endowmentReceived = true;
        endowmentTokens = amount;
        emit EndowmentReceived(amount);
    }

    function setHead(address newHead) external onlyFactory {
        require(newHead != address(0), "head=0");
        address old = head;
        head = newHead;
        emit HeadUpdated(old, newHead);
    }

    // ─── Controller wiring ───────────────────────────────────────────────────

    /// @notice Step 1: nominate a governance contract. Until accepted the vault is frozen.
    ///         Founder or head may replace/cancel the nomination while pending.
    function setController(address governance) external {
        require(msg.sender == founder || msg.sender == head, "only founder/head");
        require(controller == address(0), "controller set");
        require(governance != address(0), "gov=0");
        require(governance.code.length > 0, "not contract");
        pendingController = governance;
        emit ControllerNominated(governance);
    }

    /// @notice Step 2: the nominated governance contract accepts control.
    function acceptController() external {
        require(msg.sender == pendingController, "not nominee");
        require(controller == address(0), "controller set");
        controller = pendingController;
        pendingController = address(0);
        emit ControllerSet(controller);
    }

    /// @notice Founder/head can cancel a pending nomination (wrong address, etc.).
    function cancelPendingController() external {
        require(msg.sender == founder || msg.sender == head, "only founder/head");
        require(pendingController != address(0), "no nominee");
        address nominee = pendingController;
        pendingController = address(0);
        emit ControllerNominationCancelled(nominee);
    }

    /// @notice Migrate to a new governance contract. Only the current controller —
    ///         i.e. the council itself approves its own succession via proposal.
    function rotateController(address newGovernance) external onlyController {
        require(newGovernance != address(0), "gov=0");
        require(newGovernance.code.length > 0, "not contract");
        emit ControllerRotated(controller, newGovernance);
        controller = newGovernance;
    }

    // ─── Views ───────────────────────────────────────────────────────────────

    function familyTokenBalance() external view returns (uint256) {
        return IERC20Minimal(familyToken).balanceOf(address(this));
    }

    function quoteBalance() public view returns (uint256) {
        if (quoteToken == address(0)) return address(this).balance;
        return IERC20Minimal(quoteToken).balanceOf(address(this));
    }

    function nativeBalance() external view returns (uint256) {
        return address(this).balance;
    }

    function liquidTreasury() external view returns (uint256) {
        return quoteBalance();
    }

    // ─── Receive ─────────────────────────────────────────────────────────────

    function depositQuote(uint256 amount) external nonReentrant {
        require(quoteToken != address(0), "native vault");
        require(amount > 0, "amount=0");
        require(
            IERC20Minimal(quoteToken).transferFrom(msg.sender, address(this), amount),
            "transferFrom failed"
        );
        emit QuoteReceived(msg.sender, amount);
    }

    receive() external payable {
        require(msg.value > 0, "no value");
        emit NativeReceived(msg.sender, msg.value);
    }

    /// @dev Accept ERC-721 safe transfers (LP NFTs, .fam names, community purchases).
    function onERC721Received(address, address, uint256, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        return IERC721Receiver.onERC721Received.selector;
    }

    // ─── Asset movement (controller only) ────────────────────────────────────

    /// @notice Send native ETH. Only the governance contract, after a passed
    ///         community vote + multisig threshold there.
    function sendETH(address to, uint256 amount) external onlyController nonReentrant {
        require(to != address(0), "to=0");
        require(amount > 0, "amount=0");
        require(amount <= address(this).balance, "insufficient eth");
        (bool ok, ) = to.call{value: amount}("");
        require(ok, "eth send failed");
        emit AssetSent(address(0), to, amount);
    }

    /// @notice Send any ERC-20 (family endowment, quote, or assets bought later).
    function sendToken(address token, address to, uint256 amount)
        external
        onlyController
        nonReentrant
    {
        require(to != address(0), "to=0");
        require(amount > 0, "amount=0");
        require(IERC20Minimal(token).transfer(to, amount), "erc20 send");
        emit AssetSent(token, to, amount);
    }

    /// @notice Send an ERC-721 (e.g. the .fam name NFT, or NFTs bought by the family).
    /// @dev Uses safeTransferFrom — recipient must be able to handle ERC-721.
    function sendNFT(address nft, address to, uint256 tokenId)
        external
        onlyController
        nonReentrant
    {
        require(to != address(0), "to=0");
        IERC721Minimal(nft).safeTransferFrom(address(this), to, tokenId);
        emit NftSent(nft, to, tokenId);
    }
}
