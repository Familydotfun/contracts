// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

contract MockVoterRegistry {
    mapping(address => bool) public eligible;
    mapping(address => uint256) public weights;

    function setEligible(address voter, bool status) external {
        eligible[voter] = status;
    }

    function setWeight(address voter, uint256 weight) external {
        weights[voter] = weight;
    }

    function isEligibleVoter(address account) external view returns (bool) {
        return eligible[account];
    }

    function voteWeightOf(address account) external view returns (uint256) {
        return weights[account] == 0 ? 1 : weights[account];
    }
}
