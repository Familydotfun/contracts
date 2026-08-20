// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IFamilyLauncherMinimal {
    function tokens(address token) external view returns (TokenInfo memory);

    struct TokenInfo {
        address creator;
        address feeRecipient;
        address tokenAddress;
        bool liquidityMigrated;
        uint16 treasuryBps;
        bool feesToVault;
        address familyVault;
        uint256 treasuryTokens;
        address quoteToken;
        address dexPool;
        uint256 positionTokenId;
        uint64 lpUnlockTime;
    }
}

interface IFamilyVaultMinimal {
    function head() external view returns (address);
}

/// @title FamilyPlotRewards — distributes protocol fee share to Families based on land capacity.
/// @notice Rewards accrue proportionally to a Family's bound land capacity.
///         The authorized binder updates capacity when a Family binds/unbinds/merges/splits territory.
///         Family head claims rewards to the Family Vault.
/// @dev Rewards notified while no capacity is bound are streamed linearly over
///      `unallocatedStreamDuration` once capacity becomes non-zero. Families that bind
///      later during the stream earn from that point forward, not retroactively.
contract FamilyPlotRewards is Ownable2Step, ReentrancyGuard {
    // ─── Errors ──────────────────────────────────────────────────────────────
    error NotBinder();
    error NoRewards();
    error NoCapacity();
    error TransferFailed();
    error NotFamilyHead();

    // ─── State ────────────────────────────────────────────────────────────────
    /// @notice Address authorized to update Family capacity (the plot binder).
    address public binder;
    /// @notice FamilyLauncher used to resolve family vaults/heads.
    address public immutable familyLauncher;

    /// @notice Accumulated rewards per unit of capacity, scaled by 1e18.
    uint256 public rewardPerShare;
    /// @notice Total bound capacity across all Families.
    uint256 public totalCapacity;
    /// @notice ETH rewards received while totalCapacity was zero.
    uint256 public unallocatedRewards;
    /// @notice familyToken => bound capacity.
    mapping(address => uint256) public capacityOf;
    /// @notice familyToken => reward debt, scaled by 1e18.
    mapping(address => uint256) public rewardDebt;
    /// @notice familyToken => rewards already accrued but not yet claimed.
    mapping(address => uint256) public pendingRewards;

    /// @notice Duration over which unallocated rewards are streamed once capacity is non-zero.
    uint256 public unallocatedStreamDuration = 30 days;
    /// @notice Start of the current unallocated-reward stream (0 = not streaming).
    uint256 public unallocatedStreamStart;
    /// @notice End of the current unallocated-reward stream.
    uint256 public unallocatedStreamEnd;
    /// @notice Last timestamp unallocated rewards were released into rewardPerShare.
    uint256 public lastUnallocatedRelease;

    // ─── Events ───────────────────────────────────────────────────────────────
    event BinderUpdated(address indexed newBinder);
    event RewardNotified(uint256 amount, uint256 rewardPerShare);
    event CapacityUpdated(address indexed familyToken, uint256 oldCapacity, uint256 newCapacity);
    event RewardsClaimed(address indexed familyToken, address indexed vault, uint256 amount);
    event UnallocatedStreamStarted(uint256 start, uint256 end, uint256 amount);
    event UnallocatedStreamDurationUpdated(uint256 duration);

    // ─── Constructor ──────────────────────────────────────────────────────────
    constructor(address _familyLauncher, address initialOwner) Ownable(initialOwner) {
        require(_familyLauncher != address(0), "FamilyPlotRewards: launcher=0");
        familyLauncher = _familyLauncher;
    }

    // ─── Admin ────────────────────────────────────────────────────────────────
    function setBinder(address _binder) external onlyOwner {
        binder = _binder;
        emit BinderUpdated(_binder);
    }

    /// @notice Set how long unallocated rewards take to fully release once capacity is bound.
    function setUnallocatedStreamDuration(uint256 duration) external onlyOwner {
        require(duration > 0, "duration=0");
        unallocatedStreamDuration = duration;
        emit UnallocatedStreamDurationUpdated(duration);
    }

    /// @notice Permissionless checkpoint that releases streamed unallocated rewards.
    function checkpoint() external {
        _releaseUnallocated();
    }

    // ─── Rewards ──────────────────────────────────────────────────────────────
    /// @notice Receive protocol fee share. Callable by anyone, intended to be FamilyLauncher.
    receive() external payable {
        _notifyReward(msg.value);
    }

    /// @notice Deposit rewards into the pool.
    function notifyReward() external payable {
        _notifyReward(msg.value);
    }

    function _notifyReward(uint256 amount) internal {
        if (amount == 0) return;
        if (totalCapacity == 0) {
            unallocatedRewards += amount;
            emit RewardNotified(amount, rewardPerShare);
            return;
        }
        rewardPerShare += (amount * 1e18) / totalCapacity;
        emit RewardNotified(amount, rewardPerShare);
    }

    // ─── Capacity management ──────────────────────────────────────────────────
    /// @notice Update a Family's bound capacity. Only the binder can call.
    function updateCapacity(address familyToken, uint256 newCapacity) external {
        if (msg.sender != binder) revert NotBinder();

        uint256 oldCapacity = capacityOf[familyToken];
        if (oldCapacity > 0) {
            // Accrue any pending rewards before changing capacity.
            pendingRewards[familyToken] +=
                (oldCapacity * rewardPerShare) / 1e18 -
                rewardDebt[familyToken];
        }

        totalCapacity = totalCapacity - oldCapacity + newCapacity;
        capacityOf[familyToken] = newCapacity;

        // Release any streamed unallocated rewards using the updated total capacity.
        _releaseUnallocated();

        rewardDebt[familyToken] = (newCapacity * rewardPerShare) / 1e18;

        // If capacity drops to zero, stop the stream and keep remaining rewards for next time.
        if (totalCapacity == 0) {
            unallocatedStreamStart = 0;
            unallocatedStreamEnd = 0;
            lastUnallocatedRelease = 0;
        }

        emit CapacityUpdated(familyToken, oldCapacity, newCapacity);
    }

    // ─── Claims ───────────────────────────────────────────────────────────────
    /// @notice Return rewards earned by a Family (pending + accrued), including
    ///         any unallocated rewards that have streamed up to now.
    function earned(address familyToken) public view returns (uint256) {
        uint256 capacity = capacityOf[familyToken];
        uint256 reward = pendingRewards[familyToken];
        if (capacity > 0) {
            (, uint256 simulatedRps) = _pendingUnallocatedRelease();
            reward += (capacity * simulatedRps) / 1e18 - rewardDebt[familyToken];
        }
        return reward;
    }

    /// @notice Claim rewards for a Family. Only the current Family head may call.
    ///         Rewards are sent to the Family Vault.
    function claim(address familyToken) external nonReentrant {
        address head = _getHead(familyToken);
        if (head != msg.sender) revert NotFamilyHead();

        _releaseUnallocated();

        uint256 capacity = capacityOf[familyToken];
        uint256 reward = pendingRewards[familyToken];
        if (capacity > 0) {
            reward += (capacity * rewardPerShare) / 1e18 - rewardDebt[familyToken];
            rewardDebt[familyToken] = (capacity * rewardPerShare) / 1e18;
        }
        if (reward == 0) revert NoRewards();

        address vault = IFamilyLauncherMinimal(familyLauncher).tokens(familyToken).familyVault;
        if (vault == address(0) || vault.code.length == 0) revert TransferFailed();

        (bool ok, ) = payable(vault).call{value: reward}("");
        if (!ok) revert TransferFailed();

        pendingRewards[familyToken] = 0;
        emit RewardsClaimed(familyToken, vault, reward);
    }

    // ─── Internal ─────────────────────────────────────────────────────────────
    /// @notice Release unallocated rewards into rewardPerShare based on elapsed stream time.
    function _releaseUnallocated() internal {
        if (totalCapacity == 0 || unallocatedRewards == 0) return;

        if (unallocatedStreamStart == 0) {
            unallocatedStreamStart = block.timestamp;
            unallocatedStreamEnd = block.timestamp + unallocatedStreamDuration;
            lastUnallocatedRelease = block.timestamp;
            emit UnallocatedStreamStarted(unallocatedStreamStart, unallocatedStreamEnd, unallocatedRewards);
            return;
        }

        uint256 releaseUntil = block.timestamp > unallocatedStreamEnd ? unallocatedStreamEnd : block.timestamp;
        if (releaseUntil <= lastUnallocatedRelease) return;

        uint256 elapsed = releaseUntil - lastUnallocatedRelease;
        uint256 totalDuration = unallocatedStreamEnd - unallocatedStreamStart;
        uint256 release = (unallocatedRewards * elapsed) / totalDuration;

        if (block.timestamp >= unallocatedStreamEnd) {
            release = unallocatedRewards;
            unallocatedStreamStart = 0;
            unallocatedStreamEnd = 0;
            lastUnallocatedRelease = 0;
        } else {
            lastUnallocatedRelease = block.timestamp;
        }

        if (release == 0) return;
        unallocatedRewards -= release;
        rewardPerShare += (release * 1e18) / totalCapacity;
        emit RewardNotified(release, rewardPerShare);
    }

    /// @notice View: how much of the unallocated stream would be released now.
    function _pendingUnallocatedRelease() internal view returns (uint256 release, uint256 simulatedRps) {
        simulatedRps = rewardPerShare;
        if (totalCapacity == 0 || unallocatedRewards == 0 || unallocatedStreamStart == 0) {
            return (0, simulatedRps);
        }

        uint256 releaseUntil = block.timestamp > unallocatedStreamEnd ? unallocatedStreamEnd : block.timestamp;
        if (releaseUntil <= lastUnallocatedRelease) return (0, simulatedRps);

        uint256 elapsed = releaseUntil - lastUnallocatedRelease;
        uint256 totalDuration = unallocatedStreamEnd - unallocatedStreamStart;
        uint256 r = (unallocatedRewards * elapsed) / totalDuration;
        if (block.timestamp >= unallocatedStreamEnd) {
            r = unallocatedRewards;
        }
        return (r, simulatedRps + (r * 1e18) / totalCapacity);
    }

    function _getHead(address familyToken) internal view returns (address) {
        IFamilyLauncherMinimal.TokenInfo memory info = IFamilyLauncherMinimal(familyLauncher)
            .tokens(familyToken);
        require(info.familyVault != address(0), "FamilyPlotRewards: no vault");
        return IFamilyVaultMinimal(info.familyVault).head();
    }
}
