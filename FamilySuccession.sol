// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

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
    /// @notice Registered launcher factories (V3 launcher, V4 factory, ...).
    mapping(address => bool) public launchers;
    /// @notice Per-token launcher that owns the token's head (set at launch).
    mapping(address token => address launcher) public tokenLauncher;

    /// @notice Head must act within this window or anyone can open succession (seconds).
    uint256 public inactivePeriod;

    /// @notice True while succession is open. Does not freeze fee *income*:
    ///         launcher/LpLocker route creator share to Family Vault instead.
    ///         Still blocks head claim, heartbeat, and abdicate until settle.
    mapping(address => bool) public feesFrozen;
    mapping(address => uint64) public lastHeadAction;
    mapping(address => uint8) public successionReason;

    /// @notice Per-token council (FamilyGovernance) that may settle/open succession.
    ///         Address(0) = council not wired yet (platform owner only).
    mapping(address token => address council) public councilFor;

    /// @notice Head's family-token balance snapshotted at launch (post creator buy).
    ///         Used to gate "abandonment on dump": only a head that once held tokens
    ///         and now holds zero is eligible for reason-5 succession.
    mapping(address token => uint256) public headLaunchBalance;

    /// @notice Active petition per token.
    mapping(address token => Petition) public petitions;

    struct Petition {
        address petitioner;
        uint256 stake; // family tokens escrowed (5% of supply)
        uint8 reason;
        uint64 openedAt;
        bool ruled;
        bool legal;
    }

    /// @notice Petition bond as bps of total supply (5%).
    uint256 public constant PETITION_STAKE_BPS = 500;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    address public constant BURN_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    event LauncherAdded(address indexed launcher);
    event LauncherRemoved(address indexed launcher);
    event InactivePeriodUpdated(uint256 periodSeconds);
    event Heartbeat(address indexed token, address indexed head, uint64 at);
    event FeesFrozen(address indexed token, bool frozen);
    event CouncilSet(address indexed token, address indexed council);
    event PetitionOpened(address indexed token, address indexed petitioner, uint256 stake);
    event PetitionRuled(address indexed token, address indexed petitioner, bool legal, uint256 stake);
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

    /// @param _launcher Initial launcher factory (ETH or Arc); more can be added later.
    /// @param _inactivePeriod Seconds (e.g. 10 minutes test, 14 days prod).
    constructor(address _launcher, uint256 _inactivePeriod) Ownable(msg.sender) {
        require(_inactivePeriod >= 10 minutes, "period < 10m");
        require(_launcher != address(0), "zero launcher");
        launchers[_launcher] = true;
        inactivePeriod = _inactivePeriod;
        emit LauncherAdded(_launcher);
        emit InactivePeriodUpdated(_inactivePeriod);
    }

    // ─── Admin (no factory redeploy) ─────────────────────────────────────────

    function setInactivePeriod(uint256 periodSeconds) external onlyOwner {
        require(periodSeconds >= 10 minutes, "period < 10m");
        require(periodSeconds <= 365 days, "period too long");
        inactivePeriod = periodSeconds;
        emit InactivePeriodUpdated(periodSeconds);
    }

    function addLauncher(address _launcher) external onlyOwner {
        require(_launcher != address(0), "zero launcher");
        launchers[_launcher] = true;
        emit LauncherAdded(_launcher);
    }

    function removeLauncher(address _launcher) external onlyOwner {
        launchers[_launcher] = false;
        emit LauncherRemoved(_launcher);
    }

    // ─── Launcher hooks ──────────────────────────────────────────────────────

    /// @notice Called by a registered launcher on each new family launch.
    ///         Records which launcher owns the token's head from here on.
    function onTokenLaunched(address token, address head) external {
        require(launchers[msg.sender], "only launcher");
        require(token != address(0) && head != address(0), "bad args");
        tokenLauncher[token] = msg.sender;
        lastHeadAction[token] = uint64(block.timestamp);
        feesFrozen[token] = false;
        successionReason[token] = 0;
        // Snapshot the head's launch balance (caller must invoke this AFTER the
        // creator buy so a dev-buy head registers a non-zero balance). Raw
        // staticcall so a non-ERC20 token (test mock / edge) never reverts launch.
        (bool ok, bytes memory data) = token.staticcall(
            abi.encodeWithSelector(IERC20.balanceOf.selector, head)
        );
        headLaunchBalance[token] =
            ok && data.length >= 32 ? abi.decode(data, (uint256)) : 0;
    }

    /// @notice Called by launcher when head claims fees (counts as activity).
    function noteHeadAction(address token) external {
        require(launchers[msg.sender], "only launcher");
        if (!feesFrozen[token]) {
            lastHeadAction[token] = uint64(block.timestamp);
        }
    }

    /// @notice Launcher recorded for a token; address(0) if never launched here.
    function launcherFor(address token) external view returns (address) {
        return tokenLauncher[token];
    }

    // ─── Head actions ────────────────────────────────────────────────────────

    function heartbeat(address token) external {
        ILauncherForSuccession launcher = _tokenLauncher(token);
        address head = launcher.headOf(token);
        require(head != address(0), "unknown token");
        require(msg.sender == head, "not head");
        require(!feesFrozen[token], "in succession");
        lastHeadAction[token] = uint64(block.timestamp);
        emit Heartbeat(token, msg.sender, uint64(block.timestamp));
    }

    function abdicate(address token, address newHead) external nonReentrant {
        ILauncherForSuccession launcher = _tokenLauncher(token);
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
        ILauncherForSuccession launcher = _tokenLauncher(token);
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
        ILauncherForSuccession launcher = _tokenLauncher(token);
        require(launcher.headOf(token) != address(0), "unknown token");
        feesFrozen[token] = frozen;
        emit FeesFrozen(token, frozen);
        if (frozen && successionReason[token] == 0) {
            successionReason[token] = 4;
            emit SuccessionOpened(token, msg.sender, 4, uint64(block.timestamp));
        }
    }

    function openSuccession(address token, uint8 reason) external {
        require(
            _isController() || msg.sender == councilFor[token],
            "not controller/council"
        );
        ILauncherForSuccession launcher = _tokenLauncher(token);
        require(launcher.headOf(token) != address(0), "unknown token");
        require(!feesFrozen[token], "already open");
        require(reason >= 1 && reason <= 4, "bad reason");
        feesFrozen[token] = true;
        successionReason[token] = reason;
        emit FeesFrozen(token, true);
        emit SuccessionOpened(token, msg.sender, reason, uint64(block.timestamp));
    }

    function settleSuccession(address token, address newHead) external nonReentrant {
        require(
            _isController() || msg.sender == councilFor[token],
            "not controller/council"
        );
        ILauncherForSuccession launcher = _tokenLauncher(token);
        address oldHead = launcher.headOf(token);
        require(oldHead != address(0), "unknown token");
        // Controller-initiated head changes require an open succession.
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
        ILauncherForSuccession launcher = _tokenLauncher(token);
        address head = launcher.headOf(token);
        require(head != address(0), "unknown token");
        require(newHead != address(0), "zero addr");
        bool isCtrl = _isController();
        bool auth = isCtrl || msg.sender == head;
        require(auth, "not authorized");
        if (isCtrl) {
            // Controller-initiated head changes require an open succession.
            require(feesFrozen[token], "no open succession");
        } else {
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

    // ─── Council ──────────────────────────────────────────────────────────────

    /// @notice Wire a family's council (FamilyGovernance) so it can settle/open
    ///         succession for that token. Callable by the platform owner, the
    ///         token's registered launcher, or the currently recorded council.
    function setCouncil(address token, address council) external {
        require(token != address(0), "token=0");
        require(
            msg.sender == owner() || msg.sender == tokenLauncher[token] ||
                msg.sender == councilFor[token],
            "not authorized"
        );
        councilFor[token] = council;
        emit CouncilSet(token, council);
    }

    // ─── Petition ─────────────────────────────────────────────────────────────

    /// @notice Open a petition against the head, staking 5% of the token supply as
    ///         a bond. A legal ruling returns the bond and opens succession; an
    ///         illegal ruling burns half the bond and returns the rest.
    function petition(address token) external nonReentrant {
        ILauncherForSuccession launcher = _tokenLauncher(token);
        address head = launcher.headOf(token);
        require(head != address(0), "unknown token");
        require(msg.sender != head, "head cannot petition");
        require(!feesFrozen[token], "already in succession");
        Petition storage p = petitions[token];
        require(p.ruled || p.petitioner == address(0), "petition active");

        uint256 stake = (IERC20(token).totalSupply() * PETITION_STAKE_BPS) /
            BPS_DENOMINATOR;
        require(stake > 0, "zero stake");
        require(
            IERC20(token).transferFrom(msg.sender, address(this), stake),
            "stake failed"
        );

        petitions[token] = Petition(
            msg.sender,
            stake,
            4,
            uint64(block.timestamp),
            false,
            false
        );
        emit PetitionOpened(token, msg.sender, stake);
    }

    /// @notice Rule on an active petition. legal=true returns the bond and opens
    ///         succession (reason 4); legal=false burns half and returns half.
    function rulePetition(address token, bool legal) external nonReentrant {
        require(
            _isController() || msg.sender == councilFor[token],
            "not controller/council"
        );
        Petition storage p = petitions[token];
        require(p.petitioner != address(0) && !p.ruled, "no active petition");
        p.ruled = true;
        p.legal = legal;
        if (legal) {
            require(!feesFrozen[token], "already in succession");
            feesFrozen[token] = true;
            successionReason[token] = 4;
            IERC20(token).transfer(p.petitioner, p.stake);
            emit SuccessionOpened(token, p.petitioner, 4, uint64(block.timestamp));
        } else {
            uint256 slash = p.stake / 2;
            uint256 refund = p.stake - slash;
            if (refund > 0) IERC20(token).transfer(p.petitioner, refund);
            if (slash > 0) IERC20(token).transfer(BURN_ADDRESS, slash);
        }
        emit PetitionRuled(token, p.petitioner, legal, p.stake);
    }

    // ─── Dump abandonment ─────────────────────────────────────────────────────

    /// @notice Open succession when the head has fully sold out (balance 0), but
    ///         only for heads that held tokens at launch (a dev-buy head).
    function openSuccessionByDump(address token) external {
        ILauncherForSuccession launcher = _tokenLauncher(token);
        address head = launcher.headOf(token);
        require(head != address(0), "unknown token");
        require(!feesFrozen[token], "already open");
        require(headLaunchBalance[token] > 0, "head never held tokens");
        require(IERC20(token).balanceOf(head) == 0, "head still holds");
        feesFrozen[token] = true;
        successionReason[token] = 5;
        emit FeesFrozen(token, true);
        emit SuccessionOpened(token, msg.sender, 5, uint64(block.timestamp));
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

    /// @dev Resolve the launcher that owns `token`'s head. Unknown token reverts,
    ///      preserving the old "unknown token" behavior of the single-launcher version.
    function _tokenLauncher(address token) internal view returns (ILauncherForSuccession) {
        ILauncherForSuccession l = ILauncherForSuccession(tokenLauncher[token]);
        require(address(l) != address(0), "unknown token");
        return l;
    }
}
