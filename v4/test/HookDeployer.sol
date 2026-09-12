// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Deterministic CREATE2 deployer used to mine valid V4 hook addresses.
contract HookDeployer {
    event HookDeployed(address indexed hook, bytes32 salt);

    function deploy(bytes32 salt, bytes calldata creationCode) external returns (address hook) {
        bytes memory code = creationCode;
        assembly {
            hook := create2(0, add(code, 32), mload(code), salt)
            if iszero(extcodesize(hook)) { revert(0, 0) }
        }
        emit HookDeployed(hook, salt);
    }
}
