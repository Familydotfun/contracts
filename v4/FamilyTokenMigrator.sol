// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {MigrationDepositBucket} from "./MigrationDepositBucket.sol";

/// @title FamilyTokenMigrator
/// @notice Snapshot-based airdrop / migration contract for Family V4 tokens.
///         A merkle tree of `(account, oldBalance, newAllocation)` is stored by
///         the family head after launch. Holders can:
///         - claim() without sending old tokens
///         - migrate() via approve + pull
///         - send old tokens to their personal depositAddress, then
///           completeSend() (permissionless) burns the deposit and pays new tokens
///         Only the family head can reassign an unclaimed row. Unclaimed tokens
///         sweep to the family vault after the deadline.
contract FamilyTokenMigrator is Ownable {
    /// @notice New Family token being distributed.
    address public immutable newToken;

    /// @notice Optional token being migrated from. Zero address means this is
    ///         a pure community airdrop with no old token to burn.
    address public immutable oldToken;

    /// @notice Family vault that receives unclaimed tokens after expiry.
    address public immutable familyVault;

    /// @notice Timestamp after which claims are closed and sweep is enabled.
    uint256 public immutable deadline;

    /// @notice Merkle root of `(account, oldBalance, newAllocation)` leaves.
    bytes32 public merkleRoot;
    bool public claimsStarted;

    /// @notice Accounts that have already claimed or migrated.
    mapping(address => bool) public claimed;

    /// @notice New-token allocation moved to an address via reassign, claimable
    ///         without a merkle proof (the destination is not in the tree).
    mapping(address => uint256) public reallocation;

    /// @notice Common burn address for old tokens.
    address public constant BURN_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    /// @dev Cached init-code hash for CREATE2 deposit buckets (includes this migrator).
    bytes32 private immutable _bucketInitCodeHash;

    error ZeroAddress();
    error InvalidProof();
    error AlreadyClaimed();
    error DeadlinePassed();
    error NotExpired();
    error NoOldToken();
    error NothingToSweep();
    error ZeroAllocation();
    error TransferFailed();
    error SameAccount();
    error InsufficientDeposit();
    error RootFrozen();

    event MerkleRootSet(bytes32 indexed root);
    event Claimed(address indexed account, uint256 oldBalance, uint256 newAllocation);
    event Migrated(address indexed account, uint256 oldBalance, uint256 newAllocation);
    event Reassigned(address indexed from, address indexed to, uint256 newAllocation);
    event Swept(uint256 amount);
    event DepositBucketCreated(address indexed account, address indexed bucket);

    constructor(
        address _newToken,
        address _oldToken,
        address _familyVault,
        uint256 _deadline,
        address _owner
    ) Ownable(_owner) {
        if (_newToken == address(0)) revert ZeroAddress();
        if (_familyVault == address(0)) revert ZeroAddress();
        if (_owner == address(0)) revert ZeroAddress();
        newToken = _newToken;
        oldToken = _oldToken;
        familyVault = _familyVault;
        deadline = _deadline;
        _bucketInitCodeHash = keccak256(
            abi.encodePacked(type(MigrationDepositBucket).creationCode, abi.encode(address(this)))
        );
    }

    /// @notice Personal CREATE2 address where `account` should send old tokens.
    ///         Safe to copy before the bucket is deployed — ERC20 balances stick
    ///         to the address and are swept on completeSend.
    function depositAddress(address account) public view returns (address) {
        return Create2.computeAddress(_bucketSalt(account), _bucketInitCodeHash);
    }

    /// @notice Set the merkle root that defines the snapshot allocations.
    ///         Callable by the owner until the first claim, migration or reassignment.
    function setMerkleRoot(bytes32 _merkleRoot) external onlyOwner {
        if (claimsStarted) revert RootFrozen();
        merkleRoot = _merkleRoot;
        emit MerkleRootSet(_merkleRoot);
    }

    /// @notice Claim the snapshot allocation without requiring old tokens.
    ///         Burns any old tokens currently held and approved, up to the
    ///         CSV oldBalance, but never reverts if the old token is missing.
    ///         A wallet that received a reassign claims its moved allocation
    ///         without a proof — pass oldBalance 0, newAllocation 0 and an
    ///         empty proof in that case. It may also claim its own sheet row
    ///         in the same call by passing the usual values.
    function claim(uint256 oldBalance, uint256 newAllocation, bytes32[] calldata proof) external {
        if (block.timestamp > deadline) revert DeadlinePassed();
        claimsStarted = true;
        uint256 moved = reallocation[msg.sender];
        if (moved > 0) {
            reallocation[msg.sender] = 0;
            uint256 total = moved;
            if (newAllocation > 0) {
                if (claimed[msg.sender]) revert AlreadyClaimed();
                _verifyLeaf(msg.sender, oldBalance, newAllocation, proof);
                total += newAllocation;
                claimed[msg.sender] = true;
            }
            _burnOldIfHeld(oldBalance);
            _transferTo(msg.sender, total);
            emit Claimed(msg.sender, oldBalance, total);
            return;
        }
        _verifyAndMark(msg.sender, oldBalance, newAllocation, proof);
        _burnOldIfHeld(oldBalance);
        _transferTo(msg.sender, newAllocation);
        emit Claimed(msg.sender, oldBalance, newAllocation);
    }

    /// @notice Migrate by approving this contract, then pulling the CSV oldBalance.
    function migrate(uint256 oldBalance, uint256 newAllocation, bytes32[] calldata proof) external {
        if (oldToken == address(0)) revert NoOldToken();
        if (block.timestamp > deadline) revert DeadlinePassed();
        _verifyAndMark(msg.sender, oldBalance, newAllocation, proof);
        _pullAndBurnOld(msg.sender, oldBalance);
        _transferTo(msg.sender, newAllocation);
        emit Migrated(msg.sender, oldBalance, newAllocation);
    }

    /// @notice Complete a send-first migration. `account` must have already
    ///         transferred at least `oldBalance` of `oldToken` to
    ///         `depositAddress(account)`. Permissionless — a relayer or the
    ///         holder may call once the deposit is visible.
    function completeSend(address account, uint256 oldBalance, uint256 newAllocation, bytes32[] calldata proof)
        external
    {
        if (oldToken == address(0)) revert NoOldToken();
        if (account == address(0)) revert ZeroAddress();
        if (block.timestamp > deadline) revert DeadlinePassed();

        address bucket = depositAddress(account);
        uint256 deposited = IERC20(oldToken).balanceOf(bucket);
        if (deposited < oldBalance) revert InsufficientDeposit();

        _verifyAndMark(account, oldBalance, newAllocation, proof);

        // Deploy the bucket if the holder sent to the predicted address first.
        if (bucket.code.length == 0) {
            bucket = _deployBucket(account);
        }
        MigrationDepositBucket(bucket).pull(oldToken, BURN_ADDRESS, oldBalance);
        _transferTo(account, newAllocation);
        emit Migrated(account, oldBalance, newAllocation);
    }

    /// @notice Move an unclaimed CSV row to any address. Head / owner only.
    function reassign(
        address from,
        uint256 fromOldBalance,
        uint256 fromAllocation,
        bytes32[] calldata fromProof,
        address to
    ) external onlyOwner {
        if (from == address(0) || to == address(0)) revert ZeroAddress();
        if (from == to) revert SameAccount();
        if (claimed[from]) revert AlreadyClaimed();
        if (fromAllocation == 0) revert ZeroAllocation();

        _verifyLeaf(from, fromOldBalance, fromAllocation, fromProof);

        claimsStarted = true;
        claimed[from] = true;
        reallocation[to] += fromAllocation;
        emit Reassigned(from, to, fromAllocation);
    }

    /// @notice Sweep any unclaimed new tokens to the family vault after the
    ///         deadline. Callable only by the family head / owner.
    function sweep() external onlyOwner {
        if (block.timestamp <= deadline) revert NotExpired();
        uint256 balance = IERC20(newToken).balanceOf(address(this));
        if (balance == 0) revert NothingToSweep();
        IERC20(newToken).transfer(familyVault, balance);
        emit Swept(balance);
    }

    function _bucketSalt(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function _deployBucket(address account) internal returns (address bucket) {
        bytes32 salt = _bucketSalt(account);
        bucket = Create2.deploy(
            0,
            salt,
            abi.encodePacked(type(MigrationDepositBucket).creationCode, abi.encode(address(this)))
        );
        emit DepositBucketCreated(account, bucket);
    }

    function _leaf(address account, uint256 oldBalance, uint256 newAllocation) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(account, oldBalance, newAllocation))));
    }

    function _verifyLeaf(
        address account,
        uint256 oldBalance,
        uint256 newAllocation,
        bytes32[] calldata proof
    ) internal view {
        if (newAllocation == 0) revert ZeroAllocation();
        if (!MerkleProof.verify(proof, merkleRoot, _leaf(account, oldBalance, newAllocation))) {
            revert InvalidProof();
        }
    }

    /// @dev Verify the merkle proof and mark the account as claimed.
    function _verifyAndMark(
        address account,
        uint256 oldBalance,
        uint256 newAllocation,
        bytes32[] calldata proof
    ) internal {
        if (claimed[account]) revert AlreadyClaimed();
        _verifyLeaf(account, oldBalance, newAllocation, proof);
        claimsStarted = true;
        claimed[account] = true;
    }

    /// @dev Best-effort burn of held old tokens. Uses low-level call so a
    ///      misbehaving old token cannot block the claim.
    function _burnOldIfHeld(uint256 oldBalance) internal {
        if (oldToken == address(0) || oldBalance == 0) return;
        uint256 held = _oldTokenValue(abi.encodeCall(IERC20.balanceOf, (msg.sender)));
        if (held == 0) return;
        uint256 allowance = _oldTokenValue(abi.encodeCall(IERC20.allowance, (msg.sender, address(this))));
        if (allowance == 0) return;

        uint256 toBurn = held > oldBalance ? oldBalance : held;
        if (toBurn > allowance) toBurn = allowance;

        (bool ok,) = oldToken.call{gas: 100_000}(
            abi.encodeWithSelector(IERC20.transferFrom.selector, msg.sender, BURN_ADDRESS, toBurn)
        );
        (ok);
    }

    /// @dev Bound gas and return-data copying for an untrusted optional token read.
    function _oldTokenValue(bytes memory data) private view returns (uint256 value) {
        address target = oldToken;
        assembly ("memory-safe") {
            let output := mload(0x40)
            let ok := staticcall(30000, target, add(data, 32), mload(data), output, 32)
            if and(ok, iszero(lt(returndatasize(), 32))) { value := mload(output) }
        }
    }

    /// @dev Pull the exact oldBalance from `from` and send it to the burn address.
    function _pullAndBurnOld(address from, uint256 oldBalance) internal {
        bool ok = IERC20(oldToken).transferFrom(from, BURN_ADDRESS, oldBalance);
        if (!ok) revert TransferFailed();
    }

    function _transferTo(address to, uint256 newAllocation) internal {
        bool ok = IERC20(newToken).transfer(to, newAllocation);
        if (!ok) revert TransferFailed();
    }
}
