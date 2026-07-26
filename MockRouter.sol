// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

contract MockPair {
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

contract MockFactory {
    mapping(address => mapping(address => address)) public getPair;

    function createPair(address tokenA, address tokenB) external returns (address pair) {
        pair = address(new MockPair());
        getPair[tokenA][tokenB] = pair;
        getPair[tokenB][tokenA] = pair;
    }
}

contract MockRouter {
    address public WETH = 0x4200000000000000000000000000000000000006;
    address public factory;

    constructor() {
        factory = address(new MockFactory());
    }

    function addLiquidityETH(
        address token,
        uint amountTokenDesired,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline
    ) external payable returns (uint amountToken, uint amountETH, uint liquidity) {
        MockFactory f = MockFactory(factory);
        address pair = f.getPair(token, WETH);
        if (pair == address(0)) {
            pair = f.createPair(token, WETH);
        }
        liquidity = MockPair(pair).mint(to);
        return (amountTokenDesired, msg.value, liquidity);
    }
}
