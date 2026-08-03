// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title FamilyVault — Family treasury governed by holder vote + multisig
/// @notice Every outflow (endowment familycoins, liquid ETH/quote, surplus) requires:
///         1) a holder vote that passes (quorum + majority), then
///         2) multisig confirmations ≥ threshold, then
///         3) execute.
/// @dev Launcher settles endowment once and may update `head` for succession (display /
///      proposer role only — head cannot move funds alone).

interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

contract FamilyVault is ReentrancyGuard {
    // ─── Immutable binding ───────────────────────────────────────────────────
    address public immutable familyToken;
    /// @notice Launcher authorized to settle endowment / set head.
    address public immutable factory;
    address public immutable founder;
    /// @notice Quote asset (USDC on Arc, address(0) for native ETH vaults).
    address public immutable quoteToken;

    // ─── Endowment accounting ────────────────────────────────────────────────
    bool public endowmentReceived;
    /// @notice Familycoins settled at graduation (informational + UI).
    uint256 public endowmentTokens;

    // ─── Head (succession / proposer convenience — not sole spender) ─────────
    address public head;

    // ─── Voting params ───────────────────────────────────────────────────────
    uint256 public constant MIN_VOTING_PERIOD = 1 days;
    uint256 public constant MAX_VOTING_PERIOD = 30 days;
    uint256 public constant BPS = 10_000;

    /// @notice How long votes stay open after propose (default 3 days).
    uint256 public votingPeriod;
    /// @notice Min (yes+no) as bps of totalSupply to count (default 10%).
    uint256 public quorumBps;
    /// @notice Min yes as bps of (yes+no) to pass (default 50%).
    uint256 public passBps;

    // ─── Multisig (executes only after vote passes) ──────────────────────────
    address[] private _signers;
    mapping(address => bool) public isSigner;
    uint256 public multisigThreshold;

    // ─── Proposals ───────────────────────────────────────────────────────────
    enum Kind {
        /// @notice Move native ETH, quote ERC20, or familyToken (incl. endowment).
        Transfer,
        /// @notice Replace multisig signers + threshold (also needs vote + old multisig).
        UpdateMultisig,
        /// @notice Update votingPeriod / quorumBps / passBps.
        UpdateVotingParams
    }

    struct Proposal {
        Kind kind;
        address proposer;
        address to;
        /// @notice address(0) = native ETH for Transfer.
        address token;
        uint256 amount;
        uint64 voteStart;
        uint64 voteEnd;
        uint256 yesVotes;
        uint256 noVotes;
        uint256 supplySnapshot;
        bool executed;
        bool cancelled;
        /// @notice Multisig confirmations after vote passes.
        uint256 confirmCount;
    }

    uint256 public nextProposalId;
    mapping(uint256 => Proposal) public proposals;
    mapping(uint256 => mapping(address => bool)) public hasVoted;
    mapping(uint256 => mapping(address => bool)) public hasConfirmed;

    /// @notice Pending multisig config for UpdateMultisig proposals.
    struct MultisigUpdate {
        address[] signers;
        uint256 threshold;
    }
    mapping(uint256 => MultisigUpdate) private _multisigUpdates;

    /// @notice Pending voting params for UpdateVotingParams proposals.
    struct VotingParamsUpdate {
        uint256 votingPeriod;
        uint256 quorumBps;
        uint256 passBps;
    }
    mapping(uint256 => VotingParamsUpdate) private _votingUpdates;

    // ─── Events ──────────────────────────────────────────────────────────────
    event EndowmentReceived(uint256 amount);
    event QuoteReceived(address indexed from, uint256 amount);
    event NativeReceived(address indexed from, uint256 amount);
    event HeadUpdated(address indexed oldHead, address indexed newHead);

    event ProposalCreated(
        uint256 indexed id,
        Kind kind,
        address indexed proposer,
        address to,
        address token,
        uint256 amount,
        uint64 voteEnd
    );
    event VoteCast(
        uint256 indexed id,
        address indexed voter,
        bool support,
        uint256 weight
    );
    event ProposalCancelled(uint256 indexed id, address indexed canceller);
    event ExecutionConfirmed(uint256 indexed id, address indexed signer, uint256 confirmCount);
    event ProposalExecuted(uint256 indexed id, address indexed executor);
    event MultisigUpdated(address[] signers, uint256 threshold);
    event VotingParamsUpdated(uint256 votingPeriod, uint256 quorumBps, uint256 passBps);

    // ─── Modifiers ───────────────────────────────────────────────────────────
    modifier onlyFactory() {
        require(msg.sender == factory, "only factory");
        _;
    }

    modifier onlySigner() {
        require(isSigner[msg.sender], "only signer");
        _;
    }

    /// @param _familyToken Familycoin.
    /// @param _founder Founder (initial head + sole multisig signer).
    /// @param _quoteToken Quote token (0 = native ETH vault).
    /// @param _factory Launcher address.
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
        quorumBps = 1000; // 10% of supply must vote
        passBps = 5000; // 50% of cast votes yes

        _signers.push(_founder);
        isSigner[_founder] = true;
        multisigThreshold = 1;
    }

    // ─── Factory hooks ───────────────────────────────────────────────────────

    function receiveEndowment(uint256 amount) external onlyFactory {
        require(!endowmentReceived, "already received");
        require(amount > 0, "amount=0");
        uint256 bal = IERC20Minimal(familyToken).balanceOf(address(this));
        require(bal >= amount, "balance low");
        endowmentReceived = true;
        endowmentTokens = amount;
        emit EndowmentReceived(amount);
    }

    /// @notice Succession updates head (proposer convenience / UI). Not sole fund control.
    function setHead(address newHead) external onlyFactory {
        require(newHead != address(0), "head=0");
        address old = head;
        head = newHead;
        emit HeadUpdated(old, newHead);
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

    function getProposal(uint256 id)
        external
        view
        returns (
            Kind kind,
            address proposer,
            address to,
            address token,
            uint256 amount,
            uint64 voteStart,
            uint64 voteEnd,
            uint256 yesVotes,
            uint256 noVotes,
            uint256 supplySnapshot,
            bool executed,
            bool cancelled,
            uint256 confirmCount,
            bool votePassed,
            bool readyToExecute
        )
    {
        Proposal storage p = proposals[id];
        kind = p.kind;
        proposer = p.proposer;
        to = p.to;
        token = p.token;
        amount = p.amount;
        voteStart = p.voteStart;
        voteEnd = p.voteEnd;
        yesVotes = p.yesVotes;
        noVotes = p.noVotes;
        supplySnapshot = p.supplySnapshot;
        executed = p.executed;
        cancelled = p.cancelled;
        confirmCount = p.confirmCount;
        votePassed = _votePassed(p);
        readyToExecute = votePassed && !p.executed && !p.cancelled
            && p.confirmCount >= multisigThreshold
            && block.timestamp > p.voteEnd;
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

    // ─── 1) Propose ──────────────────────────────────────────────────────────

    /// @notice Any familycoin holder may propose moving vault assets (incl. endowment).
    /// @param token address(0) = native ETH; familyToken or quoteToken for ERC20.
    function proposeTransfer(address to, address token, uint256 amount)
        external
        returns (uint256 id)
    {
        require(_isHolder(msg.sender), "holders only");
        require(to != address(0), "to=0");
        require(amount > 0, "amount=0");
        _validateTransferAsset(token, amount);

        id = _createBaseProposal(Kind.Transfer, to, token, amount);
        emit ProposalCreated(
            id, Kind.Transfer, msg.sender, to, token, amount, proposals[id].voteEnd
        );
    }

    /// @notice Propose replacing the execution multisig (still needs vote + current multisig).
    function proposeMultisigUpdate(address[] calldata newSigners, uint256 newThreshold)
        external
        returns (uint256 id)
    {
        require(_isHolder(msg.sender), "holders only");
        _validateMultisig(newSigners, newThreshold);

        id = _createBaseProposal(Kind.UpdateMultisig, address(0), address(0), 0);
        MultisigUpdate storage u = _multisigUpdates[id];
        for (uint256 i = 0; i < newSigners.length; i++) {
            u.signers.push(newSigners[i]);
        }
        u.threshold = newThreshold;

        emit ProposalCreated(
            id, Kind.UpdateMultisig, msg.sender, address(0), address(0), 0, proposals[id].voteEnd
        );
    }

    /// @notice Propose new voting parameters.
    function proposeVotingParams(
        uint256 newVotingPeriod,
        uint256 newQuorumBps,
        uint256 newPassBps
    ) external returns (uint256 id) {
        require(_isHolder(msg.sender), "holders only");
        _validateVotingParams(newVotingPeriod, newQuorumBps, newPassBps);

        id = _createBaseProposal(Kind.UpdateVotingParams, address(0), address(0), 0);
        _votingUpdates[id] = VotingParamsUpdate({
            votingPeriod: newVotingPeriod,
            quorumBps: newQuorumBps,
            passBps: newPassBps
        });

        emit ProposalCreated(
            id,
            Kind.UpdateVotingParams,
            msg.sender,
            address(0),
            address(0),
            0,
            proposals[id].voteEnd
        );
    }

    function _createBaseProposal(
        Kind kind,
        address to,
        address token,
        uint256 amount
    ) internal returns (uint256 id) {
        uint256 supply = IERC20Minimal(familyToken).totalSupply();
        require(supply > 0, "no supply");

        id = nextProposalId++;
        uint64 start = uint64(block.timestamp);
        uint64 end = uint64(block.timestamp + votingPeriod);

        proposals[id] = Proposal({
            kind: kind,
            proposer: msg.sender,
            to: to,
            token: token,
            amount: amount,
            voteStart: start,
            voteEnd: end,
            yesVotes: 0,
            noVotes: 0,
            supplySnapshot: supply,
            executed: false,
            cancelled: false,
            confirmCount: 0
        });
    }

    // ─── 2) Vote ─────────────────────────────────────────────────────────────

    /// @notice Cast vote weighted by current familyToken balance (one vote per address).
    function vote(uint256 id, bool support) external {
        Proposal storage p = proposals[id];
        require(p.proposer != address(0) || p.voteEnd != 0, "unknown");
        require(!p.cancelled && !p.executed, "closed");
        require(block.timestamp <= p.voteEnd, "voting ended");
        require(!hasVoted[id][msg.sender], "already voted");

        uint256 weight = IERC20Minimal(familyToken).balanceOf(msg.sender);
        require(weight > 0, "no balance");

        hasVoted[id][msg.sender] = true;
        if (support) p.yesVotes += weight;
        else p.noVotes += weight;

        emit VoteCast(id, msg.sender, support, weight);
    }

    /// @notice Proposer may cancel before any votes are cast.
    function cancelProposal(uint256 id) external {
        Proposal storage p = proposals[id];
        require(msg.sender == p.proposer, "not proposer");
        require(!p.executed && !p.cancelled, "closed");
        require(p.yesVotes == 0 && p.noVotes == 0, "votes cast");
        p.cancelled = true;
        emit ProposalCancelled(id, msg.sender);
    }

    // ─── 3) Multisig confirm (after vote passes) ─────────────────────────────

    /// @notice Multisig signer confirms execution of a *passed* proposal.
    function confirmExecution(uint256 id) external onlySigner {
        Proposal storage p = proposals[id];
        require(!p.executed && !p.cancelled, "closed");
        require(block.timestamp > p.voteEnd, "voting open");
        require(_votePassed(p), "vote not passed");
        require(!hasConfirmed[id][msg.sender], "already confirmed");

        hasConfirmed[id][msg.sender] = true;
        p.confirmCount += 1;
        emit ExecutionConfirmed(id, msg.sender, p.confirmCount);
    }

    // ─── 4) Execute ──────────────────────────────────────────────────────────

    /// @notice Execute after vote passed and multisig threshold met.
    function execute(uint256 id) external nonReentrant {
        Proposal storage p = proposals[id];
        require(!p.executed && !p.cancelled, "closed");
        require(block.timestamp > p.voteEnd, "voting open");
        require(_votePassed(p), "vote not passed");
        require(p.confirmCount >= multisigThreshold, "need multisig");

        p.executed = true;

        if (p.kind == Kind.Transfer) {
            _executeTransfer(p);
        } else if (p.kind == Kind.UpdateMultisig) {
            _executeMultisigUpdate(id);
        } else if (p.kind == Kind.UpdateVotingParams) {
            _executeVotingParamsUpdate(id);
        } else {
            revert("bad kind");
        }

        emit ProposalExecuted(id, msg.sender);
    }

    // ─── Internal: vote result ───────────────────────────────────────────────

    function _votePassed(Proposal storage p) internal view returns (bool) {
        if (p.voteEnd == 0) return false;
        uint256 cast = p.yesVotes + p.noVotes;
        if (cast == 0) return false;
        // Quorum: cast / supplySnapshot
        if (cast * BPS < p.supplySnapshot * quorumBps) return false;
        // Majority of cast votes
        if (p.yesVotes * BPS < cast * passBps) return false;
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

    function _executeTransfer(Proposal storage p) internal {
        _validateTransferAsset(p.token, p.amount);
        if (p.token == address(0)) {
            (bool ok, ) = p.to.call{value: p.amount}("");
            require(ok, "eth send failed");
        } else {
            require(IERC20Minimal(p.token).transfer(p.to, p.amount), "erc20 send");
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

    function _executeMultisigUpdate(uint256 id) internal {
        MultisigUpdate storage u = _multisigUpdates[id];
        require(u.signers.length > 0, "no update");

        // Clear old
        for (uint256 i = 0; i < _signers.length; i++) {
            isSigner[_signers[i]] = false;
        }
        delete _signers;

        for (uint256 i = 0; i < u.signers.length; i++) {
            address s = u.signers[i];
            require(s != address(0), "signer=0");
            require(!isSigner[s], "dup");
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

    function _executeVotingParamsUpdate(uint256 id) internal {
        VotingParamsUpdate storage u = _votingUpdates[id];
        _validateVotingParams(u.votingPeriod, u.quorumBps, u.passBps);
        votingPeriod = u.votingPeriod;
        quorumBps = u.quorumBps;
        passBps = u.passBps;
        emit VotingParamsUpdated(votingPeriod, quorumBps, passBps);
    }
}
