// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

interface IFamilyVaultGov {
    function familyToken() external view returns (address);
    function sendETH(address to, uint256 amount) external;
    function sendToken(address token, address to, uint256 amount) external;
    function sendNFT(address nft, address to, uint256 tokenId) external;
    function acceptController() external;
    function rotateController(address newGovernance) external;
}

/// @notice Succession module surface for the SetHead proposal type.
interface IFamilySuccessionGov {
    function settleSuccession(address token, address newHead) external;
}

/// @notice External registry that decides who can vote and with what weight.
/// @dev Can be an ANS-name + reputation registry, a token-balance registry, or a simple allowlist.
interface IFamilyVoterRegistry {
    /// @return True if `account` is an eligible voter.
    function isEligibleVoter(address account) external view returns (bool);
    /// @return Voting weight of `account` (e.g., 1 for one-person-one-vote).
    function voteWeightOf(address account) external view returns (uint256);
}

/// @title FamilyGovernance — kin council multisig for one FamilyVault.
/// @notice All governance for a family's treasury lives here; the vault only holds
///         assets. Council members propose → confirm → execute; execution instructs
///         the vault to move an asset (or rotate the controller / update the council).
/// @dev Community voting is off-chain (1 vote per wallet with ANS name + reputation).
///      `voteRef` links each proposal to the off-chain vote it honors.
///      Proposals are stamped with the signer-set epoch: changing the council
///      invalidates every pending proposal. Only a proposal's proposer may cancel it.
///
///      Optional on-chain vote enforcement: if `votesRequired` is true and a
///      `voterRegistry` is set, every execution checks that the proposal has
///      accumulated at least `voteThreshold` total vote weight via `submitVoteSignatures`.
///      Voters sign the proposal hash off-chain for free; a signer or relayer submits
///      the signatures on-chain.
contract FamilyGovernance is ReentrancyGuard {
    /// @notice The vault this council governs (immutable).
    IFamilyVaultGov public immutable vault;
    /// @notice Deployer of this governance contract (family founder or backend).
    address public immutable founder;
    /// @notice Succession module this council may settle through (SetHead).
    ///         Set by the founder; defaults to zero (SetHead disabled).
    address public successionModule;

    address[] private _signers;
    mapping(address => bool) public isSigner;
    uint256 public multisigThreshold;
    /// @notice Incremented on every council change; stale-epoch proposals are inert.
    uint256 public signerEpoch;

    enum ExecKind {
        TransferETH,
        TransferToken,
        TransferNFT,
        UpdateMultisig,
        UpdateController,
        UpdateVoterRegistry,
        UpdateVoteThreshold,
        SetHead
    }

    struct ExecProposal {
        address proposer;
        ExecKind kind;
        address to; // recipient (transfers) / new controller (UpdateController) / registry (UpdateVoterRegistry)
        address token; // ERC-20 / NFT contract (unused for ETH)
        uint256 amount; // wei / token amount / NFT tokenId / vote threshold (UpdateVoteThreshold)
        /// @notice Off-chain community vote reference.
        bytes32 voteRef;
        /// @notice Signer-set epoch at creation.
        uint64 epoch;
        /// @notice Timestamp after which confirm/execute revert ("proposal expired").
        uint64 expiry;
        uint256 confirmCount;
        bool executed;
        bool cancelled;
    }

    uint256 public nextExecId;
    mapping(uint256 => ExecProposal) public executions;
    mapping(uint256 => mapping(address => bool)) public hasConfirmed;

    struct MultisigUpdate {
        address[] signers;
        uint256 threshold;
    }
    mapping(uint256 => MultisigUpdate) private _execMultisig;

    // ─── Vote enforcement state ───────────────────────────────────────────────
    /// @notice Registry that reports eligible voters and their weights.
    IFamilyVoterRegistry public voterRegistry;
    /// @notice Total vote weight required before a proposal can be executed.
    uint256 public voteThreshold;
    /// @notice If true, execute() requires proposalVoteWeight[execId] >= voteThreshold.
    bool public votesRequired;
    /// @notice execId => total vote weight submitted.
    mapping(uint256 => uint256) public proposalVoteWeight;
    /// @notice execId => voter => already submitted.
    mapping(uint256 => mapping(address => bool)) public hasVoted;

    // ─── Proposal expiry ──────────────────────────────────────────────────────
    uint256 public constant MIN_PROPOSAL_TTL = 1 hours;
    uint256 public constant MAX_PROPOSAL_TTL = 30 days;
    /// @notice Lifetime of newly created proposals (confirm/execute revert after it).
    uint256 public proposalTtl = 7 days;

    struct Vote {
        address voter;
        bytes signature;
    }

    event TransferProposed(
        uint256 indexed execId,
        address indexed proposer,
        ExecKind kind,
        address to,
        address token,
        uint256 amount,
        bytes32 voteRef
    );
    event MultisigUpdateProposed(uint256 indexed execId, address indexed proposer, uint256 threshold, bytes32 voteRef);
    event ControllerUpdateProposed(uint256 indexed execId, address indexed proposer, address newGovernance, bytes32 voteRef);
    event ExecutionConfirmed(uint256 indexed execId, address indexed signer, uint256 confirmCount);
    event ExecutionCancelled(uint256 indexed execId, address indexed canceller);
    event Executed(uint256 indexed execId, address indexed executor);
    event MultisigUpdated(address[] signers, uint256 threshold);
    event VoterRegistryUpdated(address indexed registry);
    event VoteThresholdUpdated(uint256 threshold);
    event VotesRequiredUpdated(bool required);
    event ProposalTtlUpdated(uint256 ttl);
    event VotesSubmitted(uint256 indexed execId, uint256 totalWeight, uint256 voterCount);

    modifier onlySigner() {
        require(isSigner[msg.sender], "only signer");
        _;
    }

    modifier onlyOwnerOrSigner() {
        require(msg.sender == founder || isSigner[msg.sender], "only founder/signer");
        _;
    }

    /// @param _vault The FamilyVault this council governs.
    /// @param signers Initial council (e.g. 2-of-3 kin).
    /// @param threshold Confirmations required to execute.
    constructor(address _vault, address[] memory signers, uint256 threshold) {
        require(_vault != address(0) && _vault.code.length > 0, "bad vault");
        _validateMultisig(signers, threshold);
        vault = IFamilyVaultGov(_vault);
        founder = msg.sender;
        for (uint256 i = 0; i < signers.length; i++) {
            isSigner[signers[i]] = true;
            _signers.push(signers[i]);
        }
        multisigThreshold = threshold;
        emit MultisigUpdated(signers, threshold);
    }

    /// @notice One-time: accept control of the FamilyVault after the founder/head
    ///         nominated this governance contract. Any initial signer can trigger it.
    function acceptVaultControl() external onlySigner {
        vault.acceptController();
    }

    // ─── Vote enforcement admin ───────────────────────────────────────────────

    /// @notice Toggle whether on-chain vote weight is required before execution.
    /// @dev Enable-only: once turned on it cannot be turned back off.
    function setVotesRequired(bool required) external onlyOwnerOrSigner {
        if (!required && votesRequired) revert("votes locked on");
        votesRequired = required;
        emit VotesRequiredUpdated(required);
    }

    /// @notice Set proposal lifetime for NEW proposals (bounds: 1 hour .. 30 days).
    function setProposalTtl(uint256 ttl) external {
        require(msg.sender == founder, "only founder");
        require(ttl >= MIN_PROPOSAL_TTL && ttl <= MAX_PROPOSAL_TTL, "ttl out of bounds");
        proposalTtl = ttl;
        emit ProposalTtlUpdated(ttl);
    }

    /// @notice Point the council at the succession module it may settle through.
    ///         Founder only. Set to zero to disable SetHead proposals.
    function setSuccessionModule(address module) external {
        require(msg.sender == founder, "only founder");
        successionModule = module;
    }

    // ─── Proposals (council only) ────────────────────────────────────────────

    function proposeTransferETH(address to, uint256 amount, bytes32 voteRef)
        external
        onlySigner
        returns (uint256 execId)
    {
        require(to != address(0) && amount > 0, "bad args");
        execId = _newExec(ExecKind.TransferETH, to, address(0), amount, voteRef);
    }

    function proposeTransferToken(address token, address to, uint256 amount, bytes32 voteRef)
        external
        onlySigner
        returns (uint256 execId)
    {
        require(token != address(0) && to != address(0) && amount > 0, "bad args");
        execId = _newExec(ExecKind.TransferToken, to, token, amount, voteRef);
    }

    /// @notice Propose sending an NFT. `tokenId` rides in the amount field.
    function proposeTransferNFT(address nft, address to, uint256 tokenId, bytes32 voteRef)
        external
        onlySigner
        returns (uint256 execId)
    {
        require(nft != address(0) && to != address(0), "bad args");
        execId = _newExec(ExecKind.TransferNFT, to, nft, tokenId, voteRef);
    }

    function proposeMultisigUpdate(address[] calldata newSigners, uint256 newThreshold, bytes32 voteRef)
        external
        onlySigner
        returns (uint256 execId)
    {
        _validateMultisig(newSigners, newThreshold);
        execId = _newExec(ExecKind.UpdateMultisig, address(0), address(0), 0, voteRef);
        MultisigUpdate storage u = _execMultisig[execId];
        for (uint256 i = 0; i < newSigners.length; i++) {
            u.signers.push(newSigners[i]);
        }
        u.threshold = newThreshold;
        emit MultisigUpdateProposed(execId, msg.sender, newThreshold, voteRef);
    }

    /// @notice Propose migrating the vault to a NEW governance contract.
    function proposeControllerUpdate(address newGovernance, bytes32 voteRef)
        external
        onlySigner
        returns (uint256 execId)
    {
        require(newGovernance != address(0) && newGovernance.code.length > 0, "bad gov");
        execId = _newExec(ExecKind.UpdateController, newGovernance, address(0), 0, voteRef);
        emit ControllerUpdateProposed(execId, msg.sender, newGovernance, voteRef);
    }

    /// @notice Propose setting (or clearing, with address(0)) the voter registry.
    ///         Only executable via the council flow — no direct setter remains.
    function proposeVoterRegistry(address registry, bytes32 voteRef)
        external
        onlySigner
        returns (uint256 execId)
    {
        execId = _newExec(ExecKind.UpdateVoterRegistry, registry, address(0), 0, voteRef);
    }

    /// @notice Propose setting the vote-weight threshold required for execution.
    function proposeVoteThreshold(uint256 threshold, bytes32 voteRef)
        external
        onlySigner
        returns (uint256 execId)
    {
        execId = _newExec(ExecKind.UpdateVoteThreshold, address(0), address(0), threshold, voteRef);
    }

    /// @notice Propose installing a new head via the succession module. Executed
    ///         after the normal confirm threshold (and off-chain vote, if enabled).
    function proposeSetHead(address newHead, bytes32 voteRef)
        external
        onlySigner
        returns (uint256 execId)
    {
        require(newHead != address(0), "head=0");
        require(successionModule != address(0), "no succession module");
        execId = _newExec(ExecKind.SetHead, newHead, address(0), 0, voteRef);
    }

    function _newExec(ExecKind kind, address to, address token, uint256 amount, bytes32 voteRef)
        internal
        returns (uint256 execId)
    {
        require(voteRef != bytes32(0), "voteRef required");
        execId = nextExecId++;
        executions[execId] = ExecProposal({
            proposer: msg.sender,
            kind: kind,
            to: to,
            token: token,
            amount: amount,
            voteRef: voteRef,
            epoch: uint64(signerEpoch),
            expiry: uint64(block.timestamp + proposalTtl),
            confirmCount: 0,
            executed: false,
            cancelled: false
        });
        // Proposer auto-confirms.
        hasConfirmed[execId][msg.sender] = true;
        executions[execId].confirmCount = 1;
        emit ExecutionConfirmed(execId, msg.sender, 1);
        if (
            kind != ExecKind.UpdateMultisig && kind != ExecKind.UpdateController &&
            kind != ExecKind.UpdateVoterRegistry && kind != ExecKind.UpdateVoteThreshold &&
            kind != ExecKind.SetHead
        ) {
            emit TransferProposed(execId, msg.sender, kind, to, token, amount, voteRef);
        }
    }

    // ─── Vote submission ──────────────────────────────────────────────────────

    /// @notice Submit off-chain voter signatures for a proposal.
    /// @dev Voters sign the proposal hash for free off-chain; this function is
    ///      usually called by a signer or relayer. Each voter may only vote once.
    function submitVoteSignatures(uint256 execId, Vote[] calldata votes) external {
        ExecProposal storage e = executions[execId];
        require(e.proposer != address(0), "unknown");
        require(!e.executed && !e.cancelled, "closed");
        require(address(voterRegistry) != address(0), "no registry");

        bytes32 digest = keccak256(
            abi.encodePacked(
                block.chainid,
                address(this),
                execId,
                e.voteRef,
                e.kind,
                e.to,
                e.token,
                e.amount,
                e.expiry
            )
        );
        // Off-chain voters sign the standard Ethereum message for this digest.
        bytes32 ethHash = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", digest));

        uint256 addedWeight;
        uint256 voterCount;
        for (uint256 i = 0; i < votes.length; i++) {
            address voter = votes[i].voter;
            require(!hasVoted[execId][voter], "already voted");
            require(voterRegistry.isEligibleVoter(voter), "not eligible");
            require(
                SignatureChecker.isValidSignatureNow(voter, ethHash, votes[i].signature),
                "bad signature"
            );

            uint256 weight = voterRegistry.voteWeightOf(voter);
            require(weight > 0, "zero weight");

            hasVoted[execId][voter] = true;
            addedWeight += weight;
            voterCount++;
        }

        require(addedWeight > 0, "no votes");
        proposalVoteWeight[execId] += addedWeight;
        emit VotesSubmitted(execId, proposalVoteWeight[execId], voterCount);
    }

    // ─── Confirm / cancel / execute ──────────────────────────────────────────

    function confirmExecution(uint256 execId) external onlySigner {
        ExecProposal storage e = executions[execId];
        require(e.proposer != address(0), "unknown");
        require(!e.executed && !e.cancelled, "closed");
        require(block.timestamp <= e.expiry, "proposal expired");
        require(e.epoch == signerEpoch, "stale epoch");
        require(!hasConfirmed[execId][msg.sender], "already confirmed");

        hasConfirmed[execId][msg.sender] = true;
        e.confirmCount += 1;
        emit ExecutionConfirmed(execId, msg.sender, e.confirmCount);
    }

    /// @notice Only the proposer may cancel their own pending proposal.
    /// @dev Any-signer cancel would let one rogue member gridlock the council forever.
    function cancelExecution(uint256 execId) external {
        ExecProposal storage e = executions[execId];
        require(e.proposer != address(0), "unknown");
        require(msg.sender == e.proposer, "not proposer");
        require(!e.executed && !e.cancelled, "closed");
        e.cancelled = true;
        emit ExecutionCancelled(execId, msg.sender);
    }

    /// @notice Execute when the council threshold is met. Permissionless.
    /// @dev If `votesRequired` is true, the proposal must also have enough on-chain vote weight.
    function execute(uint256 execId) external nonReentrant {
        ExecProposal storage e = executions[execId];
        require(e.proposer != address(0), "unknown");
        require(!e.executed && !e.cancelled, "closed");
        require(block.timestamp <= e.expiry, "proposal expired");
        require(e.epoch == signerEpoch, "stale epoch");
        require(e.confirmCount >= multisigThreshold, "need multisig");

        if (votesRequired) {
            require(proposalVoteWeight[execId] >= voteThreshold, "need votes");
        }

        e.executed = true;

        if (e.kind == ExecKind.TransferETH) {
            vault.sendETH(e.to, e.amount);
        } else if (e.kind == ExecKind.TransferToken) {
            vault.sendToken(e.token, e.to, e.amount);
        } else if (e.kind == ExecKind.TransferNFT) {
            vault.sendNFT(e.token, e.to, e.amount);
        } else if (e.kind == ExecKind.UpdateMultisig) {
            _executeMultisigUpdate(execId);
        } else if (e.kind == ExecKind.UpdateController) {
            vault.rotateController(e.to);
        } else if (e.kind == ExecKind.UpdateVoterRegistry) {
            _setVoterRegistry(e.to);
        } else if (e.kind == ExecKind.UpdateVoteThreshold) {
            _setVoteThreshold(e.amount);
        } else if (e.kind == ExecKind.SetHead) {
            IFamilySuccessionGov(successionModule).settleSuccession(
                vault.familyToken(),
                e.to
            );
        } else {
            revert("bad kind");
        }

        emit Executed(execId, msg.sender);
    }

    // ─── Views ───────────────────────────────────────────────────────────────

    function getSigners() external view returns (address[] memory) {
        return _signers;
    }

    function getExecution(uint256 execId)
        external
        view
        returns (
            address proposer,
            ExecKind kind,
            address to,
            address token,
            uint256 amount,
            bytes32 voteRef,
            uint64 epoch,
            uint64 expiry,
            uint256 confirmCount,
            bool executed,
            bool cancelled,
            bool readyToExecute
        )
    {
        ExecProposal storage e = executions[execId];
        proposer = e.proposer;
        kind = e.kind;
        to = e.to;
        token = e.token;
        amount = e.amount;
        voteRef = e.voteRef;
        epoch = e.epoch;
        expiry = e.expiry;
        confirmCount = e.confirmCount;
        executed = e.executed;
        cancelled = e.cancelled;
        readyToExecute =
            !e.executed && !e.cancelled && e.epoch == signerEpoch &&
            block.timestamp <= e.expiry &&
            e.confirmCount >= multisigThreshold && e.proposer != address(0) &&
            (!votesRequired || proposalVoteWeight[execId] >= voteThreshold);
    }

    // ─── Internal ────────────────────────────────────────────────────────────

    /// @dev Only reachable via an executed council proposal (UpdateVoterRegistry).
    function _setVoterRegistry(address registry) internal {
        voterRegistry = IFamilyVoterRegistry(registry);
        emit VoterRegistryUpdated(registry);
    }

    /// @dev Only reachable via an executed council proposal (UpdateVoteThreshold).
    function _setVoteThreshold(uint256 threshold) internal {
        voteThreshold = threshold;
        emit VoteThresholdUpdated(threshold);
    }

    function _validateMultisig(address[] memory signers, uint256 threshold) internal pure {
        require(signers.length >= 1, "need 1+ signers");
        require(threshold >= 1 && threshold <= signers.length, "threshold 1..n");
        for (uint256 i = 0; i < signers.length; i++) {
            require(signers[i] != address(0), "signer=0");
            for (uint256 j = i + 1; j < signers.length; j++) {
                require(signers[i] != signers[j], "dup signer");
            }
        }
    }

    function _executeMultisigUpdate(uint256 execId) internal {
        MultisigUpdate storage u = _execMultisig[execId];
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
        signerEpoch += 1; // invalidate all proposals confirmed under the old council
        emit MultisigUpdated(_signers, multisigThreshold);
    }
}
