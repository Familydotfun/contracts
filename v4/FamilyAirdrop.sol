// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/// @title FamilyAirdrop
/// @notice Standalone merkle airdrop for Family V4 tokens. The family head
///         deploys it against their token, funds it with a plain ERC20
///         transfer, and publishes a merkle root of `(account, allocation)`
///         leaves. Holders claim before the deadline. The head can reassign
///         an unclaimed row to another address (lost wallet), and unclaimed
///         tokens sweep to the family vault after expiry.
contract FamilyAirdrop is Ownable {
    /// @notice Family token being distributed.
    address public immutable token;

    /// @notice Family vault that receives unclaimed tokens after expiry.
    address public immutable familyVault;

    /// @notice Timestamp after which claims are closed and sweep is enabled.
    uint256 public immutable deadline;

    /// @notice Merkle root of `(account, allocation)` leaves.
    bytes32 public merkleRoot;

    /// @notice True once any claim or reassignment has occurred; the root is then frozen.
    bool public claimsStarted;

    /// @notice Accounts that have already claimed.
    mapping(address => bool) public claimed;

    /// @notice Allocation moved to an address via reassign, claimable without
    ///         a merkle proof (the destination is not in the tree).
    mapping(address => uint256) public reallocation;

    error ZeroAddress();
    error ZeroAllocation();
    error InvalidProof();
    error AlreadyClaimed();
    error DeadlinePassed();
    error NotExpired();
    error NothingToSweep();
    error SameAccount();
    error TransferFailed();
    error RootFrozen();

    event MerkleRootSet(bytes32 indexed root);
    event Claimed(address indexed account, uint256 allocation);
    event Reassigned(address indexed from, address indexed to, uint256 allocation);
    event Swept(uint256 amount);

    constructor(address _token, address _familyVault, uint256 _deadline, address _owner, bytes32 _merkleRoot)
        Ownable(_owner)
    {
        if (_token == address(0)) revert ZeroAddress();
        if (_familyVault == address(0)) revert ZeroAddress();
        if (_owner == address(0)) revert ZeroAddress();
        token = _token;
        familyVault = _familyVault;
        deadline = _deadline;
        merkleRoot = _merkleRoot;
        if (_merkleRoot != bytes32(0)) emit MerkleRootSet(_merkleRoot);
    }

    /// @notice Set (or update) the merkle root that defines the allocations.
    ///         Callable only by the family head / owner before any claim has
    ///         started. Updating the root does not reset `claimed` marks.
    function setMerkleRoot(bytes32 _merkleRoot) external onlyOwner {
        if (claimsStarted) revert RootFrozen();
        merkleRoot = _merkleRoot;
        emit MerkleRootSet(_merkleRoot);
    }

    /// @notice Claim the caller's allocation. Reverts after the deadline.
    ///         A wallet that received a reassign claims its moved allocation
    ///         without a proof — pass allocation 0 and an empty proof in that
    ///         case. It may also claim its own sheet row in the same call by
    ///         passing the usual allocation and proof.
    function claim(uint256 allocation, bytes32[] calldata proof) external {
        if (block.timestamp > deadline) revert DeadlinePassed();
        claimsStarted = true;
        uint256 moved = reallocation[msg.sender];
        if (moved > 0) {
            reallocation[msg.sender] = 0;
            uint256 total = moved;
            if (allocation > 0) {
                if (claimed[msg.sender]) revert AlreadyClaimed();
                _verifyLeaf(msg.sender, allocation, proof);
                total += allocation;
                claimed[msg.sender] = true;
            }
            _transferTo(msg.sender, total);
            emit Claimed(msg.sender, total);
            return;
        }
        _verifyAndMark(msg.sender, allocation, proof);
        _transferTo(msg.sender, allocation);
        emit Claimed(msg.sender, allocation);
    }

    /// @notice Move an unclaimed row to any address — it does NOT need to be
    ///         on the sheet (e.g. a holder lost access to their wallet).
    ///         Family head / owner only. Does not wait for the claim deadline.
    ///         `from` is marked claimed so they cannot also pull the same
    ///         allocation. The tokens stay in this contract and `to` claims
    ///         them proof-free via claim().
    function reassign(address from, uint256 fromAllocation, bytes32[] calldata fromProof, address to)
        external
        onlyOwner
    {
        if (from == address(0) || to == address(0)) revert ZeroAddress();
        if (from == to) revert SameAccount();
        if (claimed[from]) revert AlreadyClaimed();
        _verifyLeaf(from, fromAllocation, fromProof);

        claimsStarted = true;
        claimed[from] = true;
        reallocation[to] += fromAllocation;
        emit Reassigned(from, to, fromAllocation);
    }

    /// @notice Sweep any unclaimed tokens to the family vault after the
    ///         deadline. Callable only by the family head / owner.
    function sweep() external onlyOwner {
        if (block.timestamp <= deadline) revert NotExpired();
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance == 0) revert NothingToSweep();
        IERC20(token).transfer(familyVault, balance);
        emit Swept(balance);
    }

    function _leaf(address account, uint256 allocation) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(account, allocation))));
    }

    function _verifyLeaf(address account, uint256 allocation, bytes32[] calldata proof) internal view {
        if (allocation == 0) revert ZeroAllocation();
        if (!MerkleProof.verify(proof, merkleRoot, _leaf(account, allocation))) {
            revert InvalidProof();
        }
    }

    /// @dev Verify the merkle proof and mark the account as claimed.
    function _verifyAndMark(address account, uint256 allocation, bytes32[] calldata proof) internal {
        if (claimed[account]) revert AlreadyClaimed();
        _verifyLeaf(account, allocation, proof);
        claimed[account] = true;
    }

    function _transferTo(address to, uint256 allocation) internal {
        bool ok = IERC20(token).transfer(to, allocation);
        if (!ok) revert TransferFailed();
    }
}
