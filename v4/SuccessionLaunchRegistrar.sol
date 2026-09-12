// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

interface IFamilySuccessionRegister {
    function onTokenLaunched(address token, address head) external;
}

/**
 * @notice Temporary launcher authorized on FamilySuccession so we can
 *         backfill `onTokenLaunched` for tokens whose factory bytecode
 *         never called it at launch time.
 */
contract SuccessionLaunchRegistrar is Ownable {
    IFamilySuccessionRegister public immutable succession;

    event Registered(address indexed token, address indexed head);

    constructor(address succession_) Ownable(msg.sender) {
        require(succession_ != address(0), "zero succession");
        succession = IFamilySuccessionRegister(succession_);
    }

    function register(address token, address head) external onlyOwner {
        require(token != address(0) && head != address(0), "bad args");
        succession.onTokenLaunched(token, head);
        emit Registered(token, head);
    }

    function registerMany(address[] calldata tokens, address[] calldata heads) external onlyOwner {
        require(tokens.length == heads.length, "len");
        for (uint256 i = 0; i < tokens.length; i++) {
            require(tokens[i] != address(0) && heads[i] != address(0), "bad args");
            succession.onTokenLaunched(tokens[i], heads[i]);
            emit Registered(tokens[i], heads[i]);
        }
    }
}
