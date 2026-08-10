// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice Minimal launcher surface required by the succession module.
interface ILauncherForSuccession {
    /// @return head Current fee/succession head for `token` (address(0) if unknown).
    function headOf(address token) external view returns (address head);

    /// @notice Only the succession module may apply a new head after open/settle/abdicate.
    function applySuccessionHead(address token, address newHead) external;
}

/**
 * @title FamilySuccession
 * @notice Standalone succession policy for Familycoin heads.
 * @dev Deploy once, point factories at this module via `setSuccessionModule`.
 *      Tune `inactivePeriod` with `setInactivePeriod` — no factory redeploy needed.
 *
 * Reason codes: 0=none 1=abandonment 2=abdication 3=betrayal 4=petition
 */
contract FamilySuccession is Ownable2Step, ReentrancyGuard {
    ILauncherForSuccession public launcher;

    /// @notice Head must act within this window or anyone can open succession (seconds).
    uint256 public inactivePeriod;

    /// @notice True while succession is open. Does not freeze fee *income*:
    ///         launcher/LpLocker route creator share to Family Vault instead.
    ///         Still blocks head claim, heartbeat, and abdicate until settle.
    mapping(address => bool) public feesFrozen;
    mapping(address => uint64) public lastHeadAction;
    mapping(address => uint8) public successionReason;

    event LauncherUpdated(address indexed launcher);
    event InactivePeriodUpdated(uint256 periodSeconds);
    event Heartbeat(address indexed token, address indexed head, uint64 at);
    event FeesFrozen(address indexed token, bool frozen);
    event FeeRecipientUpdated(
        address indexed token,
        address indexed oldHead,
        address indexed newHead,
        uint8 reason
    );
    event SuccessionOpened(
        address indexed token,
        address indexed opener,
        uint8 reason,
        uint64 at
    );
    event SuccessionSettled(
        address indexed token,
        address indexed newHead,
        uint8 reason,
        uint64 at
    );

    /// @param _launcher Family launcher factory (ETH or Arc).
    /// @param _inactivePeriod Seconds (e.g. 1 hours test, 14 days prod).
    constructor(address _launcher, uint256 _inactivePeriod) Ownable(msg.sender) {
        require(_inactivePeriod >= 1 hours, "period < 1h");
        launcher = ILauncherForSuccession(_launcher);
        inactivePeriod = _inactivePeriod;
        emit LauncherUpdated(_launcher);
        emit InactivePeriodUpdated(_inactivePeriod);
    }

    // ─── Admin (no factory redeploy) ─────────────────────────────────────────

    function setInactivePeriod(uint256 periodSeconds) external onlyOwner {
        require(periodSeconds >= 1 hours, "period < 1h");
        require(periodSeconds <= 365 days, "period too long");
        inactivePeriod = periodSeconds;
        emit InactivePeriodUpdated(periodSeconds);
    }

    function setLauncher(address _launcher) external onlyOwner {
        require(_launcher != address(0), "zero launcher");
        launcher = ILauncherForSuccession(_launcher);
        emit LauncherUpdated(_launcher);
    }

    // ─── Launcher hooks ──────────────────────────────────────────────────────

    /// @notice Called by launcher on each new family launch.
    function onTokenLaunched(address token, address head) external {
        require(msg.sender == address(launcher), "only launcher");
        require(token != address(0) && head != address(0), "bad args");
        lastHeadAction[token] = uint64(block.timestamp);
        feesFrozen[token] = false;
        successionReason[token] = 0;
    }

    /// @notice Called by launcher when head claims fees (counts as activity).
    function noteHeadAction(address token) external {
        require(msg.sender == address(launcher), "only launcher");
        if (!feesFrozen[token]) {
            lastHeadAction[token] = uint64(block.timestamp);
        }
    }

    // ─── Head actions ────────────────────────────────────────────────────────

    function heartbeat(address token) external {
        address head = launcher.headOf(token);
        require(head != address(0), "unknown token");
        require(msg.sender == head, "not head");
        require(!feesFrozen[token], "in succession");
        lastHeadAction[token] = uint64(block.timestamp);
        emit Heartbeat(token, msg.sender, uint64(block.timestamp));
    }

    function abdicate(address token, address newHead) external nonReentrant {
        address head = launcher.headOf(token);
        require(head != address(0), "unknown token");
        require(msg.sender == head, "not head");
        require(newHead != address(0), "zero addr");
        require(newHead != head, "same head");
        require(!feesFrozen[token], "in succession");

        successionReason[token] = 2;
        lastHeadAction[token] = uint64(block.timestamp);
        launcher.applySuccessionHead(token, newHead);
        emit FeeRecipientUpdated(token, head, newHead, 2);
    }

    // ─── Open / settle ───────────────────────────────────────────────────────

    function openSuccessionByInactivity(address token) external {
        address head = launcher.headOf(token);
        require(head != address(0), "unknown token");
        require(!feesFrozen[token], "already open");
        require(lastHeadAction[token] > 0, "no head clock");
        require(
            block.timestamp >= uint256(lastHeadAction[token]) + inactivePeriod,
            "still active"
        );

        feesFrozen[token] = true;
        successionReason[token] = 1;
        emit FeesFrozen(token, true);
        emit SuccessionOpened(token, msg.sender, 1, uint64(block.timestamp));
    }

    function setFeesFrozen(address token, bool frozen) external {
        require(_isController(), "not controller");
        require(launcher.headOf(token) != address(0), "unknown token");
        feesFrozen[token] = frozen;
        emit FeesFrozen(token, frozen);
        if (frozen && successionReason[token] == 0) {
            successionReason[token] = 4;
            emit SuccessionOpened(token, msg.sender, 4, uint64(block.timestamp));
        }
    }

    function openSuccession(address token, uint8 reason) external {
        require(_isController(), "not controller");
        require(launcher.headOf(token) != address(0), "unknown token");
        require(!feesFrozen[token], "already open");
        require(reason >= 1 && reason <= 4, "bad reason");
        feesFrozen[token] = true;
        successionReason[token] = reason;
        emit FeesFrozen(token, true);
        emit SuccessionOpened(token, msg.sender, reason, uint64(block.timestamp));
    }

    function settleSuccession(address token, address newHead) external nonReentrant {
        require(_isController(), "not controller");
        address oldHead = launcher.headOf(token);
        require(oldHead != address(0), "unknown token");
        require(feesFrozen[token], "not in succession");
        require(newHead != address(0), "zero addr");

        uint8 reason = successionReason[token];
        feesFrozen[token] = false;
        lastHeadAction[token] = uint64(block.timestamp);
        launcher.applySuccessionHead(token, newHead);

        emit FeesFrozen(token, false);
        emit FeeRecipientUpdated(token, oldHead, newHead, reason);
        emit SuccessionSettled(token, newHead, reason, uint64(block.timestamp));
    }

    function setFeeRecipient(address token, address newHead) external nonReentrant {
        address head = launcher.headOf(token);
        require(head != address(0), "unknown token");
        require(newHead != address(0), "zero addr");
        bool isCtrl = _isController();
        bool auth = isCtrl || msg.sender == head;
        require(auth, "not authorized");
        if (msg.sender == head && !isCtrl) {
            require(!feesFrozen[token], "in succession");
        }

        uint8 reason = feesFrozen[token] ? successionReason[token] : 2;
        // Controller installing a new head during an active succession closes it:
        // fees were already routed to the Family Vault, so the new head unfreezes them.
        if (isCtrl && feesFrozen[token]) {
            feesFrozen[token] = false;
            emit FeesFrozen(token, false);
        }
        lastHeadAction[token] = uint64(block.timestamp);
        launcher.applySuccessionHead(token, newHead);
        emit FeeRecipientUpdated(token, head, newHead, reason);
    }

    // ─── Views ───────────────────────────────────────────────────────────────

    /// @notice Alias for UI/ABI parity with old factory constant name.
    function HEAD_INACTIVE_PERIOD() external view returns (uint256) {
        return inactivePeriod;
    }

    function inactiveDeadline(address token) external view returns (uint64) {
        uint64 last = lastHeadAction[token];
        if (last == 0) return 0;
        return uint64(uint256(last) + inactivePeriod);
    }

    function _isController() internal view returns (bool) {
        return msg.sender == owner();
    }
}
