// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title ExternalTokenFeeSplitter
/// @notice Receives quote-token fees from ExternalTokenSwapRouter and credits
///         head, vault, and platform shares per external/platform family token.
/// @dev Only the swap router may deposit. Beneficiaries are keyed by family
///      token, but balances are tracked per fee-token so a family can accrue
///      fees in WETH (buys) and/or its own token (sells).
contract ExternalTokenFeeSplitter is Ownable2Step {
    struct Beneficiaries {
        address head;
        address vault;
    }

    /// @notice Address allowed to call depositFees.
    address public swapRouter;

    /// @notice Platform treasury address that receives the platform share.
    address public platformTreasury;

    /// @notice familyToken => beneficiary addresses.
    mapping(address => Beneficiaries) public beneficiaries;

    struct TokenBalances {
        uint256 head;
        uint256 vault;
        uint256 platform;
    }

    /// @notice feeToken => familyToken => accrued balances.
    mapping(address => mapping(address => TokenBalances)) public balances;

    /// @notice feeToken => total amount still backing outstanding beneficiary
    ///         claims (head + vault + platform legs across all family tokens).
    mapping(address feeToken => uint256) public outstanding;

    event SwapRouterUpdated(address indexed oldRouter, address indexed newRouter);
    event PlatformTreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event BeneficiariesSet(
        address indexed familyToken,
        address indexed head,
        address indexed vault
    );
    event FeesDeposited(
        address indexed feeToken,
        address indexed familyToken,
        uint256 headAmount,
        uint256 vaultAmount,
        uint256 platformAmount
    );
    event Claimed(address indexed feeToken, address indexed familyToken, address indexed beneficiary, uint256 amount);

    error OnlySwapRouter();
    error ZeroToken();
    error ZeroAmount();
    error ZeroAddress();
    error NoClaimableBalance();
    error NoBeneficiaries();

    modifier onlySwapRouter() {
        if (msg.sender != swapRouter) revert OnlySwapRouter();
        _;
    }

    constructor(address _owner, address _platformTreasury) Ownable(_owner) {
        if (_platformTreasury == address(0)) revert ZeroAddress();
        platformTreasury = _platformTreasury;
    }

    /// @notice Owner can rotate the trusted swap router.
    function setSwapRouter(address _swapRouter) external onlyOwner {
        if (_swapRouter == address(0)) revert ZeroAddress();
        address old = swapRouter;
        swapRouter = _swapRouter;
        emit SwapRouterUpdated(old, _swapRouter);
    }

    /// @notice Owner can update the platform treasury recipient.
    function setPlatformTreasury(address _platformTreasury) external onlyOwner {
        if (_platformTreasury == address(0)) revert ZeroAddress();
        address old = platformTreasury;
        platformTreasury = _platformTreasury;
        emit PlatformTreasuryUpdated(old, _platformTreasury);
    }

    /// @notice Set the head and vault addresses for a family token. Usually called
    ///         when the external token is activated and the vault is deployed.
    function setBeneficiaries(address familyToken, address head, address vault) external onlyOwner {
        if (familyToken == address(0)) revert ZeroToken();
        if (head == address(0) || vault == address(0)) revert ZeroAddress();
        beneficiaries[familyToken] = Beneficiaries(head, vault);
        emit BeneficiariesSet(familyToken, head, vault);
    }

    /// @notice Called by the swap router to record fee shares. The router must
    ///         already have transferred the fee tokens (feeToken) to this contract.
    function depositFees(
        address feeToken,
        address familyToken,
        uint256 headAmount,
        uint256 vaultAmount,
        uint256 platformAmount
    ) external onlySwapRouter {
        if (feeToken == address(0) || familyToken == address(0)) revert ZeroToken();
        if (headAmount == 0 && vaultAmount == 0 && platformAmount == 0) revert ZeroAmount();
        if (beneficiaries[familyToken].head == address(0)) revert NoBeneficiaries();

        TokenBalances storage b = balances[feeToken][familyToken];
        b.head += headAmount;
        b.vault += vaultAmount;
        b.platform += platformAmount;
        outstanding[feeToken] += headAmount + vaultAmount + platformAmount;

        emit FeesDeposited(feeToken, familyToken, headAmount, vaultAmount, platformAmount);
    }

    /// @notice Claim the caller's accrued share for a given fee/family token pair.
    function claim(address feeToken, address familyToken) external {
        if (feeToken == address(0) || familyToken == address(0)) revert ZeroToken();

        TokenBalances storage b = balances[feeToken][familyToken];
        Beneficiaries memory ben = beneficiaries[familyToken];
        uint256 amount;

        if (msg.sender == platformTreasury) {
            amount = b.platform;
            b.platform = 0;
        } else if (msg.sender == ben.head) {
            amount = b.head;
            b.head = 0;
        } else if (msg.sender == ben.vault) {
            amount = b.vault;
            b.vault = 0;
        }

        if (amount == 0) revert NoClaimableBalance();

        outstanding[feeToken] -= amount;
        _transferToken(feeToken, msg.sender, amount);
        emit Claimed(feeToken, familyToken, msg.sender, amount);
    }

    /// @notice View the claimable balance for a beneficiary on a fee/family pair.
    function claimable(address feeToken, address familyToken, address beneficiary) external view returns (uint256) {
        TokenBalances storage b = balances[feeToken][familyToken];
        Beneficiaries memory ben = beneficiaries[familyToken];
        if (beneficiary == platformTreasury) return b.platform;
        if (beneficiary == ben.head) return b.head;
        if (beneficiary == ben.vault) return b.vault;
        return 0;
    }

    function _transferToken(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory data) = token.call(
            abi.encodeWithSignature("transfer(address,uint256)", to, amount)
        );
        if (!ok || (data.length > 0 && !abi.decode(data, (bool)))) {
            revert("fee transfer failed");
        }
    }

    /// @notice Rescue tokens accidentally sent to the splitter. Owner only.
    ///         Cannot sweep tokens that back outstanding beneficiary claims.
    function rescue(address token, address to, uint256 amount) external onlyOwner {
        require(
            amount <= IERC20(token).balanceOf(address(this)) - outstanding[token],
            "outstanding claims"
        );
        _transferToken(token, to, amount);
    }
}

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
}
