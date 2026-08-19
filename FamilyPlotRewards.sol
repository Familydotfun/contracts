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
/// @notice Rewards accrue proportionally to a Family's bound land capacity.///         The authorized binder updates capacity when a Family binds/unbinds/merges/splits territory.
///         Family head claims rewards to the Family Vault.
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
    /// @notice ETH rewards received while totalCapacity was zero; distributed on next capacity add.
    uint256 public unallocatedRewards;
    /// @notice familyToken => bound capacity.
    mapping(address => uint256) public capacityOf;
    /// @notice familyToken => reward debt, scaled by 1e18.
    mapping(address => uint256) public rewardDebt;
    /// @notice familyToken => rewards already accrued but not yet claimed.
    mapping(address => uint256) public pendingRewards;

    // ─── Events ───────────────────────────────────────────────────────────────
    event BinderUpdated(address indexed newBinder);
    event RewardNotified(uint256 amount, uint256 rewardPerShare);
    event CapacityUpdated(address indexed familyToken, uint256 oldCapacity, uint256 newCapacity);
    event RewardsClaimed(address indexed familyToken, address indexed vault, uint256 amount);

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
            // No capacity yet; hold rewards and distribute once capacity becomes non-zero.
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
        rewardDebt[familyToken] = (newCapacity * rewardPerShare) / 1e18;

        // Distribute rewards that arrived while no capacity was bound.
        if (totalCapacity > 0 && unallocatedRewards > 0) {
            rewardPerShare += (unallocatedRewards * 1e18) / totalCapacity;
            unallocatedRewards = 0;
        }

        emit CapacityUpdated(familyToken, oldCapacity, newCapacity);
    }

    // ─── Claims ───────────────────────────────────────────────────────────────
    /// @notice Return rewards earned by a Family (pending + accrued).
    function earned(address familyToken) public view returns (uint256) {
        uint256 capacity = capacityOf[familyToken];
        uint256 reward = pendingRewards[familyToken];
        if (capacity > 0) {
            reward += (capacity * rewardPerShare) / 1e18 - rewardDebt[familyToken];
        }
        return reward;
    }

    /// @notice Claim rewards for a Family. Only the current Family head may call.
    ///         Rewards are sent to the Family Vault.
    function claim(address familyToken) external nonReentrant {
        address head = _getHead(familyToken);
        if (head != msg.sender) revert NotFamilyHead();

        uint256 capacity = capacityOf[familyToken];
        uint256 reward = pendingRewards[familyToken];
        if (capacity > 0) {
            reward += (capacity * rewardPerShare) / 1e18 - rewardDebt[familyToken];
            rewardDebt[familyToken] = (capacity * rewardPerShare) / 1e18;
        }
        if (reward == 0) revert NoRewards();
        pendingRewards[familyToken] = 0;

        address vault = IFamilyLauncherMinimal(familyLauncher).tokens(familyToken).familyVault;
        (bool ok, ) = payable(vault).call{value: reward}("");
        if (!ok) revert TransferFailed();

        emit RewardsClaimed(familyToken, vault, reward);
    }

    // ─── Helpers ──────────────────────────────────────────────────────────────
    function _getHead(address familyToken) internal view returns (address) {
        IFamilyLauncherMinimal.TokenInfo memory info = IFamilyLauncherMinimal(familyLauncher)
            .tokens(familyToken);
        require(info.familyVault != address(0), "FamilyPlotRewards: no vault");
        return IFamilyVaultMinimal(info.familyVault).head();
    }
}
