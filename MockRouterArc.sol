// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title MockRouterArc — V2-compatible mock router for Arc Network testing
/// @notice Simulates Uniswap V2 addLiquidity with two ERC-20 tokens (no ETH).
///         Used to test LauncherArcFactory without a live DEX on Arc testnet.

contract MockPairArc {
    mapping(address => uint256) public balanceOf;

    function mint(address to) external returns (uint256 liquidity) {
        liquidity = 1000;
        balanceOf[to] += liquidity;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        require(balanceOf[msg.sender] >= value, "Insufficient LP balance");
        balanceOf[msg.sender] -= value;
        balanceOf[to] += value;
        return true;
    }
}

contract MockFactoryArc {
    mapping(address => mapping(address => address)) public getPair;

    function createPair(address tokenA, address tokenB) external returns (address pair) {
        pair = address(new MockPairArc());
        getPair[tokenA][tokenB] = pair;
        getPair[tokenB][tokenA] = pair;
    }
}

contract MockRouterArc {
    address public factory;

    constructor() {
        factory = address(new MockFactoryArc());
    }

    function addLiquidity(
        address tokenA,
        address tokenB,
        uint amountADesired,
        uint amountBDesired,
        uint amountAMin,
        uint amountBMin,
        address to,
        uint deadline
    ) external returns (uint amountA, uint amountB, uint liquidity) {
        MockFactoryArc f = MockFactoryArc(factory);
        address pair = f.getPair(tokenA, tokenB);
        if (pair == address(0)) {
            pair = f.createPair(tokenA, tokenB);
        }
        liquidity = MockPairArc(pair).mint(to);
        return (amountADesired, amountBDesired, liquidity);
    }
}
