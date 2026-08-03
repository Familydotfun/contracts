// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title FamilyVault — Family treasury: holder vote ≠ spend
/// @notice Two separate layers:
///         1) **Authorization vote** (holders) — approve intent to move assets
///         2) **Multisig transfer** (signers only) — after a vote passes, signers
///            propose the transfer and co-sign; then execute.
/// @dev Head is succession/UI only. No solo head spend. Endowment may move only
///      via this full path (vote → multisig propose → confirm → execute).

interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

contract FamilyVault is ReentrancyGuard {
    address public immutable familyToken;
    address public immutable factory;
    address public immutable founder;
    address public immutable quoteToken;

    bool public endowmentReceived;
    uint256 public endowmentTokens;

    /// @notice Succession head (display / product). Cannot move funds alone.
    address public head;

    /// @notice One-time post-launch setup of real multisig (e.g. 2-of-3) before any governance.
    bool public multisigBootstrapped;

    // ─── Voting (authorization only — never moves funds) ───────────────────
    uint256 public constant MIN_VOTING_PERIOD = 1 days;
    uint256 public constant MAX_VOTING_PERIOD = 30 days;
    uint256 public constant BPS = 10_000;

    uint256 public votingPeriod;
    uint256 public quorumBps;
    uint256 public passBps;

    // ─── Multisig (only path that can move funds after a passed vote) ───────
    address[] private _signers;
    mapping(address => bool) public isSigner;
    uint256 public multisigThreshold;

    // ─── Authorization votes (holders) ───────────────────────────────────────
    enum AuthKind {
        Transfer, // authorize send of assets
        UpdateMultisig,
        UpdateVotingParams
    }

    struct AuthProposal {
        AuthKind kind;
        address proposer;
        address to;
        address token; // address(0) = native ETH for Transfer
        uint256 amount;
        uint64 voteStart;
        uint64 voteEnd;
        uint256 yesVotes;
        uint256 noVotes;
        uint256 supplySnapshot;
        bool cancelled;
        /// @notice True once a multisig transfer proposal has been created from this auth.
        bool spent;
    }

    uint256 public nextAuthId;
    mapping(uint256 => AuthProposal) public authorizations;
    mapping(uint256 => mapping(address => bool)) public hasVoted;

    struct MultisigUpdate {
        address[] signers;
        uint256 threshold;
    }
    mapping(uint256 => MultisigUpdate) private _authMultisig;

    struct VotingParamsUpdate {
        uint256 votingPeriod;
        uint256 quorumBps;
        uint256 passBps;
    }
    mapping(uint256 => VotingParamsUpdate) private _authVoting;

    // ─── Multisig execution proposals (signers only; funds move here) ───────
    struct ExecProposal {
        uint256 authId;
        address proposer; // signer who created it
        address to;
        address token;
        uint256 amount;
        AuthKind kind;
        uint256 confirmCount;
        bool executed;
        bool cancelled;
    }

    uint256 public nextExecId;
    mapping(uint256 => ExecProposal) public executions;
    mapping(uint256 => mapping(address => bool)) public hasConfirmed;

    // ─── Events ──────────────────────────────────────────────────────────────
    event EndowmentReceived(uint256 amount);
    event QuoteReceived(address indexed from, uint256 amount);
    event NativeReceived(address indexed from, uint256 amount);
    event HeadUpdated(address indexed oldHead, address indexed newHead);

    event AuthorizationCreated(
        uint256 indexed authId,
        AuthKind kind,
        address indexed proposer,
        address to,
        address token,
        uint256 amount,
        uint64 voteEnd
    );
    event VoteCast(uint256 indexed authId, address indexed voter, bool support, uint256 weight);
    event AuthorizationCancelled(uint256 indexed authId, address indexed canceller);

    event TransferProposed(
        uint256 indexed execId,
        uint256 indexed authId,
        address indexed proposer,
        address to,
        address token,
        uint256 amount
    );
    event ExecutionConfirmed(uint256 indexed execId, address indexed signer, uint256 confirmCount);
    event ExecutionCancelled(uint256 indexed execId, address indexed canceller);
    event Executed(uint256 indexed execId, uint256 indexed authId, address indexed executor);
    event MultisigUpdated(address[] signers, uint256 threshold);
    event MultisigBootstrapped(address[] signers, uint256 threshold);
    event VotingParamsUpdated(uint256 votingPeriod, uint256 quorumBps, uint256 passBps);

    modifier onlyFactory() {
        require(msg.sender == factory, "only factory");
        _;
    }

    modifier onlySigner() {
        require(isSigner[msg.sender], "only signer");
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

        votingPeriod = 3 days;
        quorumBps = 1000;
        passBps = 5000;

        _signers.push(_founder);
        isSigner[_founder] = true;
        multisigThreshold = 1;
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

    /**
     * @notice One-time: replace default founder 1-of-1 with a real multisig (e.g. 2-of-3).
     * @dev Only founder/head, only before any authorization or execution proposals,
     *      and only while still on bootstrap 1-of-1 founder setup.
     *      Used by launch UI right after vault deploy without redeploying the launcher.
     */
    function bootstrapMultisig(address[] calldata newSigners, uint256 newThreshold)
        external
    {
        require(msg.sender == founder || msg.sender == head, "only founder/head");
        require(!multisigBootstrapped, "already bootstrapped");
        require(nextAuthId == 0 && nextExecId == 0, "gov already started");
        require(
            _signers.length == 1 && _signers[0] == founder && multisigThreshold == 1,
            "not bootstrap state"
        );
        _validateMultisig(newSigners, newThreshold);

        for (uint256 i = 0; i < _signers.length; i++) {
            isSigner[_signers[i]] = false;
        }
        delete _signers;

        for (uint256 i = 0; i < newSigners.length; i++) {
            address s = newSigners[i];
            require(!isSigner[s], "dup");
            isSigner[s] = true;
            _signers.push(s);
        }
        multisigThreshold = newThreshold;
        multisigBootstrapped = true;
        emit MultisigBootstrapped(_signers, newThreshold);
        emit MultisigUpdated(_signers, newThreshold);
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

    function getSigners() external view returns (address[] memory) {
        return _signers;
    }

    function getAuthorization(uint256 authId)
        external
        view
        returns (
            AuthKind kind,
            address proposer,
            address to,
            address token,
            uint256 amount,
            uint64 voteStart,
            uint64 voteEnd,
            uint256 yesVotes,
            uint256 noVotes,
            uint256 supplySnapshot,
            bool cancelled,
            bool spent,
            bool votePassed,
            bool votingOpen
        )
    {
        AuthProposal storage a = authorizations[authId];
        kind = a.kind;
        proposer = a.proposer;
        to = a.to;
        token = a.token;
        amount = a.amount;
        voteStart = a.voteStart;
        voteEnd = a.voteEnd;
        yesVotes = a.yesVotes;
        noVotes = a.noVotes;
        supplySnapshot = a.supplySnapshot;
        cancelled = a.cancelled;
        spent = a.spent;
        votePassed = _authPassed(a);
        votingOpen = !a.cancelled && block.timestamp <= a.voteEnd && a.voteEnd != 0;
    }

    function getExecution(uint256 execId)
        external
        view
        returns (
            uint256 authId,
            address proposer,
            address to,
            address token,
            uint256 amount,
            AuthKind kind,
            uint256 confirmCount,
            bool executed,
            bool cancelled,
            bool readyToExecute
        )
    {
        ExecProposal storage e = executions[execId];
        authId = e.authId;
        proposer = e.proposer;
        to = e.to;
        token = e.token;
        amount = e.amount;
        kind = e.kind;
        confirmCount = e.confirmCount;
        executed = e.executed;
        cancelled = e.cancelled;
        readyToExecute = !e.executed && !e.cancelled && e.confirmCount >= multisigThreshold
            && e.proposer != address(0);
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

    // ═════════════════════════════════════════════════════════════════════════
    // LAYER 1 — Holder authorization vote (never moves funds)
    // ═════════════════════════════════════════════════════════════════════════

    /// @notice Any holder proposes an authorization to move funds (vote only).
    function proposeAuthorization(address to, address token, uint256 amount)
        external
        returns (uint256 authId)
    {
        require(_isHolder(msg.sender), "holders only");
        require(to != address(0), "to=0");
        require(amount > 0, "amount=0");
        _validateTransferAsset(token, amount);

        authId = _newAuth(AuthKind.Transfer, to, token, amount);
        emit AuthorizationCreated(
            authId, AuthKind.Transfer, msg.sender, to, token, amount, authorizations[authId].voteEnd
        );
    }

    /// @notice Holder vote to authorize a new multisig set.
    function proposeMultisigAuthorization(address[] calldata newSigners, uint256 newThreshold)
        external
        returns (uint256 authId)
    {
        require(_isHolder(msg.sender), "holders only");
        _validateMultisig(newSigners, newThreshold);

        authId = _newAuth(AuthKind.UpdateMultisig, address(0), address(0), 0);
        MultisigUpdate storage u = _authMultisig[authId];
        for (uint256 i = 0; i < newSigners.length; i++) {
            u.signers.push(newSigners[i]);
        }
        u.threshold = newThreshold;

        emit AuthorizationCreated(
            authId,
            AuthKind.UpdateMultisig,
            msg.sender,
            address(0),
            address(0),
            0,
            authorizations[authId].voteEnd
        );
    }

    function proposeVotingParamsAuthorization(
        uint256 newVotingPeriod,
        uint256 newQuorumBps,
        uint256 newPassBps
    ) external returns (uint256 authId) {
        require(_isHolder(msg.sender), "holders only");
        _validateVotingParams(newVotingPeriod, newQuorumBps, newPassBps);

        authId = _newAuth(AuthKind.UpdateVotingParams, address(0), address(0), 0);
        _authVoting[authId] = VotingParamsUpdate({
            votingPeriod: newVotingPeriod,
            quorumBps: newQuorumBps,
            passBps: newPassBps
        });

        emit AuthorizationCreated(
            authId,
            AuthKind.UpdateVotingParams,
            msg.sender,
            address(0),
            address(0),
            0,
            authorizations[authId].voteEnd
        );
    }

    function _newAuth(AuthKind kind, address to, address token, uint256 amount)
        internal
        returns (uint256 authId)
    {
        uint256 supply = IERC20Minimal(familyToken).totalSupply();
        require(supply > 0, "no supply");
        authId = nextAuthId++;
        uint64 start = uint64(block.timestamp);
        authorizations[authId] = AuthProposal({
            kind: kind,
            proposer: msg.sender,
            to: to,
            token: token,
            amount: amount,
            voteStart: start,
            voteEnd: uint64(block.timestamp + votingPeriod),
            yesVotes: 0,
            noVotes: 0,
            supplySnapshot: supply,
            cancelled: false,
            spent: false
        });
    }

    function vote(uint256 authId, bool support) external {
        AuthProposal storage a = authorizations[authId];
        require(a.voteEnd != 0, "unknown");
        require(!a.cancelled && !a.spent, "closed");
        require(block.timestamp <= a.voteEnd, "voting ended");
        require(!hasVoted[authId][msg.sender], "already voted");

        uint256 weight = IERC20Minimal(familyToken).balanceOf(msg.sender);
        require(weight > 0, "no balance");

        hasVoted[authId][msg.sender] = true;
        if (support) a.yesVotes += weight;
        else a.noVotes += weight;
        emit VoteCast(authId, msg.sender, support, weight);
    }

    function cancelAuthorization(uint256 authId) external {
        AuthProposal storage a = authorizations[authId];
        require(msg.sender == a.proposer, "not proposer");
        require(!a.spent && !a.cancelled, "closed");
        require(a.yesVotes == 0 && a.noVotes == 0, "votes cast");
        a.cancelled = true;
        emit AuthorizationCancelled(authId, msg.sender);
    }

    // ═════════════════════════════════════════════════════════════════════════
    // LAYER 2 — Multisig transfer (only after vote passes; only signers)
    // ═════════════════════════════════════════════════════════════════════════

    /**
     * @notice Multisig signer creates a transfer proposal from a **passed** authorization.
     * @dev Holders cannot call this. Does not move funds until confirm threshold + execute.
     */
    function proposeTransfer(uint256 authId) external onlySigner returns (uint256 execId) {
        AuthProposal storage a = authorizations[authId];
        require(a.voteEnd != 0, "unknown auth");
        require(!a.cancelled && !a.spent, "auth closed");
        require(block.timestamp > a.voteEnd, "voting open");
        require(_authPassed(a), "vote not passed");
        require(a.kind == AuthKind.Transfer, "not transfer auth");

        // Re-check balances still available
        _validateTransferAsset(a.token, a.amount);

        a.spent = true;
        execId = nextExecId++;
        executions[execId] = ExecProposal({
            authId: authId,
            proposer: msg.sender,
            to: a.to,
            token: a.token,
            amount: a.amount,
            kind: AuthKind.Transfer,
            confirmCount: 0,
            executed: false,
            cancelled: false
        });

        // Proposer auto-confirms
        hasConfirmed[execId][msg.sender] = true;
        executions[execId].confirmCount = 1;

        emit TransferProposed(execId, authId, msg.sender, a.to, a.token, a.amount);
        emit ExecutionConfirmed(execId, msg.sender, 1);
    }

    /// @notice Multisig path for updating signers after a passed multisig auth vote.
    function proposeMultisigExecution(uint256 authId)
        external
        onlySigner
        returns (uint256 execId)
    {
        AuthProposal storage a = authorizations[authId];
        require(a.voteEnd != 0, "unknown auth");
        require(!a.cancelled && !a.spent, "auth closed");
        require(block.timestamp > a.voteEnd, "voting open");
        require(_authPassed(a), "vote not passed");
        require(a.kind == AuthKind.UpdateMultisig, "not multisig auth");

        a.spent = true;
        execId = nextExecId++;
        executions[execId] = ExecProposal({
            authId: authId,
            proposer: msg.sender,
            to: address(0),
            token: address(0),
            amount: 0,
            kind: AuthKind.UpdateMultisig,
            confirmCount: 0,
            executed: false,
            cancelled: false
        });
        hasConfirmed[execId][msg.sender] = true;
        executions[execId].confirmCount = 1;
        emit TransferProposed(execId, authId, msg.sender, address(0), address(0), 0);
        emit ExecutionConfirmed(execId, msg.sender, 1);
    }

    function proposeVotingParamsExecution(uint256 authId)
        external
        onlySigner
        returns (uint256 execId)
    {
        AuthProposal storage a = authorizations[authId];
        require(a.voteEnd != 0, "unknown auth");
        require(!a.cancelled && !a.spent, "auth closed");
        require(block.timestamp > a.voteEnd, "voting open");
        require(_authPassed(a), "vote not passed");
        require(a.kind == AuthKind.UpdateVotingParams, "not params auth");

        a.spent = true;
        execId = nextExecId++;
        executions[execId] = ExecProposal({
            authId: authId,
            proposer: msg.sender,
            to: address(0),
            token: address(0),
            amount: 0,
            kind: AuthKind.UpdateVotingParams,
            confirmCount: 0,
            executed: false,
            cancelled: false
        });
        hasConfirmed[execId][msg.sender] = true;
        executions[execId].confirmCount = 1;
        emit TransferProposed(execId, authId, msg.sender, address(0), address(0), 0);
        emit ExecutionConfirmed(execId, msg.sender, 1);
    }

    /// @notice Additional multisig signatures on an execution proposal.
    function confirmExecution(uint256 execId) external onlySigner {
        ExecProposal storage e = executions[execId];
        require(e.proposer != address(0), "unknown");
        require(!e.executed && !e.cancelled, "closed");
        require(!hasConfirmed[execId][msg.sender], "already confirmed");

        hasConfirmed[execId][msg.sender] = true;
        e.confirmCount += 1;
        emit ExecutionConfirmed(execId, msg.sender, e.confirmCount);
    }

    /// @notice Signer cancels a pending (not yet executed) multisig transfer.
    function cancelExecution(uint256 execId) external onlySigner {
        ExecProposal storage e = executions[execId];
        require(e.proposer != address(0), "unknown");
        require(!e.executed && !e.cancelled, "closed");
        e.cancelled = true;
        // Free the auth so another transfer can be proposed from same vote? 
        // Safer: leave spent=true so one auth = one exec attempt. If cancelled, need new vote.
        emit ExecutionCancelled(execId, msg.sender);
    }

    /// @notice Execute when multisig threshold is met. Moves funds / applies config.
    function execute(uint256 execId) external nonReentrant {
        ExecProposal storage e = executions[execId];
        require(e.proposer != address(0), "unknown");
        require(!e.executed && !e.cancelled, "closed");
        require(e.confirmCount >= multisigThreshold, "need multisig");

        e.executed = true;

        if (e.kind == AuthKind.Transfer) {
            _validateTransferAsset(e.token, e.amount);
            if (e.token == address(0)) {
                (bool ok, ) = e.to.call{value: e.amount}("");
                require(ok, "eth send failed");
            } else {
                require(IERC20Minimal(e.token).transfer(e.to, e.amount), "erc20 send");
            }
        } else if (e.kind == AuthKind.UpdateMultisig) {
            _executeMultisigUpdate(e.authId);
        } else if (e.kind == AuthKind.UpdateVotingParams) {
            _executeVotingParamsUpdate(e.authId);
        } else {
            revert("bad kind");
        }

        emit Executed(execId, e.authId, msg.sender);
    }

    // ─── Internal ────────────────────────────────────────────────────────────

    function _authPassed(AuthProposal storage a) internal view returns (bool) {
        if (a.voteEnd == 0 || a.cancelled) return false;
        if (block.timestamp <= a.voteEnd) return false;
        uint256 cast = a.yesVotes + a.noVotes;
        if (cast == 0) return false;
        if (cast * BPS < a.supplySnapshot * quorumBps) return false;
        if (a.yesVotes * BPS < cast * passBps) return false;
        return true;
    }

    function _isHolder(address a) internal view returns (bool) {
        return IERC20Minimal(familyToken).balanceOf(a) > 0;
    }

    function _validateTransferAsset(address token, uint256 amount) internal view {
        if (token == address(0)) {
            require(quoteToken == address(0), "use quote token");
            require(amount <= address(this).balance, "insufficient eth");
        } else if (token == familyToken) {
            require(
                amount <= IERC20Minimal(familyToken).balanceOf(address(this)),
                "insufficient family tokens"
            );
        } else if (token == quoteToken) {
            require(quoteToken != address(0), "no quote token");
            require(
                amount <= IERC20Minimal(quoteToken).balanceOf(address(this)),
                "insufficient quote"
            );
        } else {
            revert("unsupported token");
        }
    }

    function _validateMultisig(address[] calldata signers, uint256 threshold) internal pure {
        require(signers.length > 0, "no signers");
        require(threshold > 0 && threshold <= signers.length, "bad threshold");
        for (uint256 i = 0; i < signers.length; i++) {
            require(signers[i] != address(0), "signer=0");
            for (uint256 j = i + 1; j < signers.length; j++) {
                require(signers[i] != signers[j], "dup signer");
            }
        }
    }

    function _executeMultisigUpdate(uint256 authId) internal {
        MultisigUpdate storage u = _authMultisig[authId];
        require(u.signers.length > 0, "no update");
        for (uint256 i = 0; i < _signers.length; i++) {
            isSigner[_signers[i]] = false;
        }
        delete _signers;
        for (uint256 i = 0; i < u.signers.length; i++) {
            address s = u.signers[i];
            require(s != address(0) && !isSigner[s], "bad signer");
            isSigner[s] = true;
            _signers.push(s);
        }
        multisigThreshold = u.threshold;
        emit MultisigUpdated(_signers, multisigThreshold);
    }

    function _validateVotingParams(
        uint256 newVotingPeriod,
        uint256 newQuorumBps,
        uint256 newPassBps
    ) internal pure {
        require(
            newVotingPeriod >= MIN_VOTING_PERIOD && newVotingPeriod <= MAX_VOTING_PERIOD,
            "period bounds"
        );
        require(newQuorumBps > 0 && newQuorumBps <= BPS, "quorum bounds");
        require(newPassBps > 0 && newPassBps <= BPS, "pass bounds");
    }

    function _executeVotingParamsUpdate(uint256 authId) internal {
        VotingParamsUpdate storage u = _authVoting[authId];
        _validateVotingParams(u.votingPeriod, u.quorumBps, u.passBps);
        votingPeriod = u.votingPeriod;
        quorumBps = u.quorumBps;
        passBps = u.passBps;
        emit VotingParamsUpdated(votingPeriod, quorumBps, passBps);
    }
}
