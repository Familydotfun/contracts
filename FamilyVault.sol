// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title FamilyVault — permanent endowment + liquid Family treasury
/// @notice Endowment familycoins are non-extractable (Family property).
///         Liquid quote (native ETH or ERC20) is a real treasury: head proposes
///         spends, executes after a timelock; guardian can cancel.
/// @dev Deployed by FamilyVaultFactory. Only the bound launcher may settle
///      endowment and reassign the head (succession).

interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

contract FamilyVault is ReentrancyGuard {
    // ─── Immutable binding ───────────────────────────────────────────────────
    address public immutable familyToken;
    /// @notice Launcher factory authorized to settle endowment / set head.
    address public immutable factory;
    address public immutable founder;
    /// @notice Quote asset (USDC on Arc, address(0) for native ETH vaults).
    address public immutable quoteToken;

    // ─── Endowment (locked Family property) ──────────────────────────────────
    bool public endowmentReceived;
    /// @notice Locked familycoin amount — balance must never fall below this.
    uint256 public endowmentTokens;

    // ─── Roles ───────────────────────────────────────────────────────────────
    /// @notice Fee/succession head — proposes and executes treasury spends.
    address public head;
    /// @notice Can cancel pending spends (defaults to founder).
    address public guardian;

    // ─── Timelock treasury ───────────────────────────────────────────────────
    uint256 public constant MIN_DELAY = 1 days;
    uint256 public constant MAX_DELAY = 30 days;
    /// @notice Delay between propose and execute (default 2 days).
    uint256 public delay;

    struct SpendProposal {
        address to;
        /// @notice address(0) = native ETH; otherwise ERC20 (never familyToken endowment).
        address token;
        uint256 amount;
        uint64 eta;
        bool executed;
        bool cancelled;
    }

    uint256 public nextProposalId;
    mapping(uint256 => SpendProposal) public proposals;

    // ─── Events ──────────────────────────────────────────────────────────────
    event EndowmentReceived(uint256 amount);
    event QuoteReceived(address indexed from, uint256 amount);
    event NativeReceived(address indexed from, uint256 amount);
    event HeadUpdated(address indexed oldHead, address indexed newHead);
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);
    event DelayUpdated(uint256 oldDelay, uint256 newDelay);
    event SpendProposed(
        uint256 indexed id,
        address indexed proposer,
        address to,
        address token,
        uint256 amount,
        uint64 eta
    );
    event SpendCancelled(uint256 indexed id, address indexed canceller);
    event SpendExecuted(
        uint256 indexed id,
        address indexed executor,
        address to,
        address token,
        uint256 amount
    );
    event SurplusFamilyTokensRescued(address indexed to, uint256 amount);

    // ─── Modifiers ───────────────────────────────────────────────────────────
    modifier onlyFactory() {
        require(msg.sender == factory, "only factory");
        _;
    }

    modifier onlyHead() {
        require(msg.sender == head, "only head");
        _;
    }

    modifier onlyGuardian() {
        require(msg.sender == guardian, "only guardian");
        _;
    }

    /// @param _familyToken Familycoin address.
    /// @param _founder Founder wallet (initial head + guardian).
    /// @param _quoteToken Quote token (0 for native ETH).
    /// @param _factory Launcher that may call receiveEndowment / setHead.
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
        guardian = _founder;
        delay = 2 days;
    }

    // ─── Endowment settle (launcher only, once) ──────────────────────────────

    /// @notice Factory deposits endowment familycoins at graduation (once).
    function receiveEndowment(uint256 amount) external onlyFactory {
        require(!endowmentReceived, "already received");
        require(amount > 0, "amount=0");
        uint256 bal = IERC20Minimal(familyToken).balanceOf(address(this));
        require(bal >= amount, "balance low");
        endowmentReceived = true;
        endowmentTokens = amount;
        emit EndowmentReceived(amount);
    }

    /// @notice Succession / launcher reassigns treasury head.
    function setHead(address newHead) external onlyFactory {
        require(newHead != address(0), "head=0");
        address old = head;
        head = newHead;
        emit HeadUpdated(old, newHead);
    }

    // ─── Role admin ──────────────────────────────────────────────────────────

    /// @notice Head sets a guardian who can cancel pending spends.
    function setGuardian(address newGuardian) external onlyHead {
        require(newGuardian != address(0), "guardian=0");
        address old = guardian;
        guardian = newGuardian;
        emit GuardianUpdated(old, newGuardian);
    }

    /// @notice Head updates spend delay within [MIN_DELAY, MAX_DELAY].
    function setDelay(uint256 newDelay) external onlyHead {
        require(newDelay >= MIN_DELAY && newDelay <= MAX_DELAY, "delay bounds");
        uint256 old = delay;
        delay = newDelay;
        emit DelayUpdated(old, newDelay);
    }

    // ─── Liquid treasury views ───────────────────────────────────────────────

    function familyTokenBalance() external view returns (uint256) {
        return IERC20Minimal(familyToken).balanceOf(address(this));
    }

    /// @notice Familycoins above the locked endowment (mistaken sends, gifts).
    function surplusFamilyTokens() public view returns (uint256) {
        uint256 bal = IERC20Minimal(familyToken).balanceOf(address(this));
        if (bal <= endowmentTokens) return 0;
        return bal - endowmentTokens;
    }

    function quoteBalance() public view returns (uint256) {
        if (quoteToken == address(0)) return address(this).balance;
        return IERC20Minimal(quoteToken).balanceOf(address(this));
    }

    function nativeBalance() external view returns (uint256) {
        return address(this).balance;
    }

    /// @notice Liquid treasury available to spend (quote asset).
    function liquidTreasury() external view returns (uint256) {
        return quoteBalance();
    }

    // ─── Receive quote / native ──────────────────────────────────────────────

    /**
     * @notice Deposit ERC20 quote into the liquid treasury (pull pattern).
     * @dev Emits `QuoteReceived` only after a successful transferFrom — cannot spoof.
     *      Direct ERC20 `transfer` into the vault still credits balanceOf (no fake event).
     *      Native ETH vaults use `receive()` instead.
     */
    function depositQuote(uint256 amount) external nonReentrant {
        require(quoteToken != address(0), "native vault");
        require(amount > 0, "amount=0");
        require(
            IERC20Minimal(quoteToken).transferFrom(msg.sender, address(this), amount),
            "transferFrom failed"
        );
        emit QuoteReceived(msg.sender, amount);
    }

    /// @notice Native ETH in — event only fires with real msg.value (cannot spoof).
    receive() external payable {
        require(msg.value > 0, "no value");
        emit NativeReceived(msg.sender, msg.value);
    }

    // ─── Treasury spend (timelocked) ─────────────────────────────────────────

    /**
     * @notice Head proposes a liquid treasury spend (native ETH or quote ERC20).
     * @dev Cannot spend `familyToken` here — endowment is permanent Family property.
     *      Use `rescueSurplusFamilyTokens` only for excess above endowment.
     * @param token address(0) for native ETH; must be quoteToken for ERC20 vaults.
     */
    function proposeSpend(address to, address token, uint256 amount)
        external
        onlyHead
        returns (uint256 id)
    {
        require(to != address(0), "to=0");
        require(amount > 0, "amount=0");
        require(token != familyToken, "use surplus rescue");
        if (quoteToken == address(0)) {
            require(token == address(0), "native vault");
            require(amount <= address(this).balance, "insufficient eth");
        } else {
            require(token == quoteToken, "only quote token");
            require(
                amount <= IERC20Minimal(quoteToken).balanceOf(address(this)),
                "insufficient quote"
            );
        }

        id = nextProposalId++;
        uint64 eta = uint64(block.timestamp + delay);
        proposals[id] = SpendProposal({
            to: to,
            token: token,
            amount: amount,
            eta: eta,
            executed: false,
            cancelled: false
        });
        emit SpendProposed(id, msg.sender, to, token, amount, eta);
    }

    /// @notice Head or guardian cancels a pending proposal.
    function cancelSpend(uint256 id) external {
        require(msg.sender == head || msg.sender == guardian, "not authorized");
        SpendProposal storage p = proposals[id];
        require(p.to != address(0) || p.amount > 0, "unknown");
        require(!p.executed, "executed");
        require(!p.cancelled, "cancelled");
        p.cancelled = true;
        emit SpendCancelled(id, msg.sender);
    }

    /// @notice Head executes a proposal after the timelock.
    function executeSpend(uint256 id) external onlyHead nonReentrant {
        SpendProposal storage p = proposals[id];
        require(p.to != address(0) || p.amount > 0, "unknown");
        require(!p.executed, "executed");
        require(!p.cancelled, "cancelled");
        require(block.timestamp >= p.eta, "too early");

        p.executed = true;

        if (p.token == address(0)) {
            require(address(this).balance >= p.amount, "insufficient eth");
            (bool ok, ) = p.to.call{value: p.amount}("");
            require(ok, "eth send failed");
        } else {
            require(p.token == quoteToken, "bad token");
            require(
                IERC20Minimal(p.token).balanceOf(address(this)) >= p.amount,
                "insufficient quote"
            );
            require(IERC20Minimal(p.token).transfer(p.to, p.amount), "erc20 send");
        }

        emit SpendExecuted(id, msg.sender, p.to, p.token, p.amount);
    }

    /**
     * @notice Rescue familycoins above the locked endowment (mistaken transfers).
     * @dev Never reduces balance below `endowmentTokens`. Timelocked like other spends.
     */
    function proposeSurplusRescue(address to, uint256 amount)
        external
        onlyHead
        returns (uint256 id)
    {
        require(to != address(0), "to=0");
        require(amount > 0, "amount=0");
        require(amount <= surplusFamilyTokens(), "exceeds surplus");

        id = nextProposalId++;
        uint64 eta = uint64(block.timestamp + delay);
        // Encode surplus rescue as token = familyToken
        proposals[id] = SpendProposal({
            to: to,
            token: familyToken,
            amount: amount,
            eta: eta,
            executed: false,
            cancelled: false
        });
        emit SpendProposed(id, msg.sender, to, familyToken, amount, eta);
    }

    /// @notice Execute surplus family-token rescue after delay (never touches endowment).
    function executeSurplusRescue(uint256 id) external onlyHead nonReentrant {
        SpendProposal storage p = proposals[id];
        require(p.token == familyToken, "not surplus");
        require(p.to != address(0), "unknown");
        require(!p.executed, "executed");
        require(!p.cancelled, "cancelled");
        require(block.timestamp >= p.eta, "too early");
        require(p.amount <= surplusFamilyTokens(), "exceeds surplus");

        p.executed = true;
        require(IERC20Minimal(familyToken).transfer(p.to, p.amount), "transfer failed");
        // Invariant: remaining balance still covers endowment
        require(
            IERC20Minimal(familyToken).balanceOf(address(this)) >= endowmentTokens,
            "endowment breach"
        );
        emit SurplusFamilyTokensRescued(p.to, p.amount);
        emit SpendExecuted(id, msg.sender, p.to, familyToken, p.amount);
    }
}
