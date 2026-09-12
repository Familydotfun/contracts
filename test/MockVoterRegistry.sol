// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Test registry for FamilyGovernance vote-signature enforcement.
contract MockVoterRegistry {
    mapping(address => bool) public eligible;
    mapping(address => uint256) public weights;

    function setEligible(address account, bool value) external {
        eligible[account] = value;
    }

    function setWeight(address account, uint256 weight) external {
        weights[account] = weight;
    }

    function isEligibleVoter(address account) external view returns (bool) {
        return eligible[account];
    }

    function voteWeightOf(address account) external view returns (uint256) {
        return weights[account];
    }
}
