// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Minimal Uniswap V3–shaped stack for testnets (1% fee, mint, collect, swap).
/// @dev Not bit-compatible with production Uniswap math; sufficient for Family graduation + UI.

interface IERC20Minimal {
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
}

contract MockWETH {
    string public name = "Wrapped Ether";
    string public symbol = "WETH";
    uint8 public decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Deposit(address indexed dst, uint256 wad);
    event Withdrawal(address indexed src, uint256 wad);

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
        emit Deposit(msg.sender, msg.value);
        emit Transfer(address(0), msg.sender, msg.value);
    }

    function withdraw(uint256 wad) external {
        require(balanceOf[msg.sender] >= wad, "WETH");
        balanceOf[msg.sender] -= wad;
        emit Withdrawal(msg.sender, wad);
        emit Transfer(msg.sender, address(0), wad);
        (bool ok, ) = msg.sender.call{value: wad}("");
        require(ok, "ETH");
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        return _transfer(msg.sender, to, value);
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            require(a >= value, "allowance");
            allowance[from][msg.sender] = a - value;
        }
        return _transfer(from, to, value);
    }

    function _transfer(address from, address to, uint256 value) internal returns (bool) {
        require(balanceOf[from] >= value, "bal");
        balanceOf[from] -= value;
        balanceOf[to] += value;
        emit Transfer(from, to, value);
        return true;
    }

    receive() external payable {
        balanceOf[msg.sender] += msg.value;
        emit Deposit(msg.sender, msg.value);
    }
}

contract MockV3Pool {
    address public token0;
    address public token1;
    uint24 public fee;
    uint128 public liquidity;
    uint256 public reserve0;
    uint256 public reserve1;
    /// @notice Accrued fees owed to LPs (simplified global bucket).
    uint256 public fees0;
    uint256 public fees1;
    /// @notice Stored sqrt price set by initialize; used when reserves are one-sided.
    uint160 public sqrtPriceX96;

    constructor(address _t0, address _t1, uint24 _fee) {
        token0 = _t0;
        token1 = _t1;
        fee = _fee;
        sqrtPriceX96 = uint160(1 << 96);
    }

    function initialize(uint160 _sqrtPriceX96) external {
        if (_sqrtPriceX96 == 0) _sqrtPriceX96 = uint160(1 << 96);
        sqrtPriceX96 = _sqrtPriceX96;
    }

    function slot0()
        external
        view
        returns (
            uint160 _sqrtPriceX96,
            int24 tick,
            uint16,
            uint16,
            uint16,
            uint8,
            bool
        )
    {
        return (sqrtPriceX96, 0, 0, 0, 0, 0, true);
    }

    function addLiquidity(uint256 amount0, uint256 amount1) external returns (uint128 liq) {
        if (amount0 > 0) {
            require(IERC20Minimal(token0).transferFrom(msg.sender, address(this), amount0), "t0");
            reserve0 += amount0;
        }
        if (amount1 > 0) {
            require(IERC20Minimal(token1).transferFrom(msg.sender, address(this), amount1), "t1");
            reserve1 += amount1;
        }
        liq = uint128(amount0 + amount1);
        if (liq == 0) liq = 1;
        liquidity += liq;
    }

    /// @notice Credit reserves when tokens are already transferred to the pool.
    function creditReserves(uint256 amount0, uint256 amount1) external returns (uint128 liq) {
        reserve0 += amount0;
        reserve1 += amount1;
        liq = uint128(amount0 + amount1);
        if (liq == 0) liq = 1;
        liquidity += liq;
    }

    /// @dev Return price token1/token0 scaled by 1e18 from the stored sqrtPriceX96.
    function _price() internal view returns (uint256) {
        uint256 sp = uint256(sqrtPriceX96);
        // price = (sqrtPriceX96^2 / 2^192); return price * 1e18 without overflowing.
        uint256 p = Math.mulDiv(sp, sp * 1e18, 1 << 192);
        if (p == 0) return 1e18;
        return p;
    }

    /// @dev Constant-product swap with `fee` in hundredths of a bip (10000 = 1%).
    ///      Supports single-sided liquidity by pricing against sqrtPriceX96 when one reserve is empty.
    function swap(
        address recipient,
        bool zeroForOne,
        uint256 amountIn,
        uint256 /*sqrtPriceLimitX96*/
    ) external returns (uint256 amountOut) {
        require(amountIn > 0, "in=0");
        uint256 feeAmount = (amountIn * fee) / 1_000_000; // fee is in pips: 10000 = 1% of 1e6
        uint256 amountInLessFee = amountIn - feeAmount;

        if (zeroForOne) {
            require(IERC20Minimal(token0).transferFrom(msg.sender, address(this), amountIn), "t0in");
            fees0 += feeAmount;

            if (reserve0 == 0) {
                // Single-sided liquidity: swapping token0 into a pool that only holds token1.
                amountOut = (amountInLessFee * _price()) / 1e18;
                require(amountOut > 0 && amountOut <= reserve1, "out");
                reserve0 += amountInLessFee;
                reserve1 -= amountOut;
                require(IERC20Minimal(token1).transfer(recipient, amountOut), "t1out");
            } else {
                reserve0 += amountInLessFee;
                require(reserve1 > 0 && reserve0 > amountInLessFee, "empty");
                uint256 k = (reserve0 - amountInLessFee) * reserve1;
                uint256 newReserve1 = k / reserve0;
                amountOut = reserve1 - newReserve1;
                require(amountOut > 0 && amountOut < reserve1, "out");
                reserve1 = newReserve1;
                require(IERC20Minimal(token1).transfer(recipient, amountOut), "t1out");
            }
        } else {
            require(IERC20Minimal(token1).transferFrom(msg.sender, address(this), amountIn), "t1in");
            fees1 += feeAmount;

            if (reserve1 == 0) {
                // Single-sided liquidity: swapping token1 into a pool that only holds token0.
                amountOut = (amountInLessFee * 1e18) / _price();
                require(amountOut > 0 && amountOut <= reserve0, "out");
                reserve1 += amountInLessFee;
                reserve0 -= amountOut;
                require(IERC20Minimal(token0).transfer(recipient, amountOut), "t0out");
            } else {
                reserve1 += amountInLessFee;
                require(reserve0 > 0 && reserve1 > amountInLessFee, "empty");
                uint256 k = reserve0 * (reserve1 - amountInLessFee);
                uint256 newReserve0 = k / reserve1;
                amountOut = reserve0 - newReserve0;
                require(amountOut > 0 && amountOut < reserve0, "out");
                reserve0 = newReserve0;
                require(IERC20Minimal(token0).transfer(recipient, amountOut), "t0out");
            }
        }
    }

    function collectFees(address recipient, uint128 /*max0*/, uint128 /*max1*/)
        external
        returns (uint256 c0, uint256 c1)
    {
        c0 = fees0;
        c1 = fees1;
        fees0 = 0;
        fees1 = 0;
        if (c0 > 0) require(IERC20Minimal(token0).transfer(recipient, c0), "c0");
        if (c1 > 0) require(IERC20Minimal(token1).transfer(recipient, c1), "c1");
    }
}

contract MockV3Factory {
    mapping(address => mapping(address => mapping(uint24 => address))) public getPool;
    event PoolCreated(address token0, address token1, uint24 fee, address pool);

    function createPool(address tokenA, address tokenB, uint24 fee) external returns (address pool) {
        require(tokenA != tokenB, "same");
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        require(getPool[t0][t1][fee] == address(0), "exists");
        pool = address(new MockV3Pool(t0, t1, fee));
        getPool[t0][t1][fee] = pool;
        getPool[t1][t0][fee] = pool;
        emit PoolCreated(t0, t1, fee, pool);
    }
}

/// @notice Simplified position manager — ERC721-like id tracking without full NFT standard.
contract MockNonfungiblePositionManager {
    struct Position {
        address owner;
        address token0;
        address token1;
        uint24 fee;
        address pool;
        uint128 liquidity;
        uint256 tokensOwed0;
        uint256 tokensOwed1;
    }

    address public factory;
    uint256 public nextId = 1;
    mapping(uint256 => Position) public positions;
    mapping(uint256 => address) public ownerOf;

    event IncreaseLiquidity(uint256 indexed tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);

    constructor(address _factory) {
        factory = _factory;
    }

    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function mint(MintParams calldata params)
        external
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        require(block.timestamp <= params.deadline, "deadline");
        (address t0, address t1) = params.token0 < params.token1
            ? (params.token0, params.token1)
            : (params.token1, params.token0);
        uint256 a0 = params.token0 < params.token1 ? params.amount0Desired : params.amount1Desired;
        uint256 a1 = params.token0 < params.token1 ? params.amount1Desired : params.amount0Desired;
        // If caller ordered differently, remap amounts
        if (params.token0 > params.token1) {
            a0 = params.amount1Desired;
            a1 = params.amount0Desired;
        } else {
            a0 = params.amount0Desired;
            a1 = params.amount1Desired;
        }

        address pool = MockV3Factory(factory).getPool(t0, t1, params.fee);
        if (pool == address(0)) {
            pool = MockV3Factory(factory).createPool(t0, t1, params.fee);
        }

        // Pull from msg.sender in original token order
        if (params.amount0Desired > 0) {
            require(
                IERC20Minimal(params.token0).transferFrom(msg.sender, address(this), params.amount0Desired),
                "p0"
            );
            IERC20Minimal(params.token0).approve(pool, params.amount0Desired);
        }
        if (params.amount1Desired > 0) {
            require(
                IERC20Minimal(params.token1).transferFrom(msg.sender, address(this), params.amount1Desired),
                "p1"
            );
            IERC20Minimal(params.token1).approve(pool, params.amount1Desired);
        }

        uint256 sorted0 = t0 == params.token0 ? params.amount0Desired : params.amount1Desired;
        uint256 sorted1 = t1 == params.token1 ? params.amount1Desired : params.amount0Desired;
        if (sorted0 > 0) require(IERC20Minimal(t0).transfer(pool, sorted0), "t0p");
        if (sorted1 > 0) require(IERC20Minimal(t1).transfer(pool, sorted1), "t1p");
        liquidity = MockV3Pool(pool).creditReserves(sorted0, sorted1);

        tokenId = nextId++;
        positions[tokenId] = Position({
            owner: params.recipient,
            token0: t0,
            token1: t1,
            fee: params.fee,
            pool: pool,
            liquidity: liquidity,
            tokensOwed0: 0,
            tokensOwed1: 0
        });
        ownerOf[tokenId] = params.recipient;
        amount0 = params.amount0Desired;
        amount1 = params.amount1Desired;
        emit IncreaseLiquidity(tokenId, liquidity, amount0, amount1);
        emit Transfer(address(0), params.recipient, tokenId);
    }

    function safeTransferFrom(address from, address to, uint256 tokenId) external {
        require(ownerOf[tokenId] == from, "owner");
        require(msg.sender == from || msg.sender == ownerOf[tokenId], "auth");
        ownerOf[tokenId] = to;
        positions[tokenId].owner = to;
        emit Transfer(from, to, tokenId);
    }

    function transferFrom(address from, address to, uint256 tokenId) external {
        require(ownerOf[tokenId] == from, "owner");
        require(msg.sender == from || msg.sender == ownerOf[tokenId], "auth");
        ownerOf[tokenId] = to;
        positions[tokenId].owner = to;
        emit Transfer(from, to, tokenId);
    }

    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function collect(CollectParams calldata params) external returns (uint256 amount0, uint256 amount1) {
        Position storage pos = positions[params.tokenId];
        require(pos.owner == msg.sender || ownerOf[params.tokenId] == msg.sender, "auth");
        (amount0, amount1) = MockV3Pool(pos.pool).collectFees(
            params.recipient,
            params.amount0Max,
            params.amount1Max
        );
    }
}

contract MockSwapRouter {
    address public factory;
    address public WETH;

    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    constructor(address _factory, address _weth) {
        factory = _factory;
        WETH = _weth;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut)
    {
        address pool = MockV3Factory(factory).getPool(params.tokenIn, params.tokenOut, params.fee);
        require(pool != address(0), "no pool");

        uint256 amountIn = params.amountIn;
        if (params.tokenIn == WETH && msg.value > 0) {
            MockWETH(payable(WETH)).deposit{value: msg.value}();
            amountIn = msg.value;
            IERC20Minimal(WETH).approve(pool, amountIn);
        } else {
            require(
                IERC20Minimal(params.tokenIn).transferFrom(msg.sender, address(this), amountIn),
                "in"
            );
            IERC20Minimal(params.tokenIn).approve(pool, amountIn);
        }

        bool zeroForOne = params.tokenIn < params.tokenOut;
        // Pool expects transferFrom router
        amountOut = MockV3Pool(pool).swap(address(this), zeroForOne, amountIn, params.sqrtPriceLimitX96);
        require(amountOut >= params.amountOutMinimum, "slippage");

        // FamilyLauncher expects ERC-20 output (including WETH) so it can custody
        // and unwrap itself. Sending native ETH would hit launcher's "no donations"
        // receive guard.
        require(IERC20Minimal(params.tokenOut).transfer(params.recipient, amountOut), "out");
    }

    function multicall(bytes[] calldata data) external payable returns (bytes[] memory results) {
        results = new bytes[](data.length);
        for (uint256 i = 0; i < data.length; i++) {
            (bool ok, bytes memory ret) = address(this).delegatecall(data[i]);
            require(ok, "multicall");
            results[i] = ret;
        }
    }

    receive() external payable {}
}

/// @notice Deploy helper: one tx spins full mock V3 stack.
contract MockUniswapV3Deployer {
    address public weth;
    address public factory;
    address public positionManager;
    address public swapRouter;

    constructor() {
        weth = address(new MockWETH());
        factory = address(new MockV3Factory());
        positionManager = address(new MockNonfungiblePositionManager(factory));
        swapRouter = address(new MockSwapRouter(factory, weth));
    }
}
