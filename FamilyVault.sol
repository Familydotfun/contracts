// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title FamilyVault — permanent Family endowment + optional fee treasury
/// @notice Holds endowment familycoins (non-sellable / non-founder-withdrawable)
///         and optional quote fees routed at launch. Deployed by FamilyVaultFactory.
/// @dev Endowment tokens may only arrive from the authorized factory (launcher) at graduation.
///      Founder is recorded for UI/roles only — cannot drain endowment.

interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
}

contract FamilyVault {
    address public immutable familyToken;
    /// @notice Launcher factory authorized to settle endowment (not the vault factory).
    address public immutable factory;
    address public immutable founder;
    /// @notice Quote asset (USDC on Arc, address(0) for native ETH vaults).
    address public immutable quoteToken;

    bool public endowmentReceived;
    uint256 public endowmentTokens;

    event EndowmentReceived(uint256 amount);
    event QuoteReceived(address indexed from, uint256 amount);
    event NativeReceived(address indexed from, uint256 amount);

    modifier onlyFactory() {
        require(msg.sender == factory, "only factory");
        _;
    }

    /// @param _familyToken Familycoin address.
    /// @param _founder Founder wallet (display / roles only).
    /// @param _quoteToken Quote token (0 for native ETH).
    /// @param _factory Launcher that may call receiveEndowment.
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
    }

    /// @notice Factory deposits endowment familycoins at graduation (once).
    function receiveEndowment(uint256 amount) external onlyFactory {
        require(!endowmentReceived, "already received");
        require(amount > 0, "amount=0");
        endowmentReceived = true;
        endowmentTokens = amount;
        uint256 bal = IERC20Minimal(familyToken).balanceOf(address(this));
        require(bal >= amount, "balance low");
        emit EndowmentReceived(amount);
    }

    function notifyQuote(uint256 amount) external {
        emit QuoteReceived(msg.sender, amount);
    }

    receive() external payable {
        emit NativeReceived(msg.sender, msg.value);
    }

    function familyTokenBalance() external view returns (uint256) {
        return IERC20Minimal(familyToken).balanceOf(address(this));
    }

    function quoteBalance() external view returns (uint256) {
        if (quoteToken == address(0)) return address(this).balance;
        return IERC20Minimal(quoteToken).balanceOf(address(this));
    }
}
