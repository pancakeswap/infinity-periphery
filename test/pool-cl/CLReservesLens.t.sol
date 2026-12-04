// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "infinity-core/src/types/Currency.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";
import {PoolId} from "infinity-core/src/types/PoolId.sol";
import {BalanceDelta} from "infinity-core/src/types/BalanceDelta.sol";
import {IVault} from "infinity-core/src/interfaces/IVault.sol";
import {Vault} from "infinity-core/src/Vault.sol";
import {IHooks} from "infinity-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "infinity-core/src/interfaces/IPoolManager.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {CLPoolManager} from "infinity-core/src/pool-cl/CLPoolManager.sol";
import {Tick} from "infinity-core/src/pool-cl/libraries/Tick.sol";
import {TickMath} from "infinity-core/src/pool-cl/libraries/TickMath.sol";
import {CLPoolManagerRouter} from "infinity-core/test/pool-cl/helpers/CLPoolManagerRouter.sol";
import {LiquidityAmounts} from "infinity-core/test/pool-cl/helpers/LiquidityAmounts.sol";
import {TokenFixture} from "../helpers/TokenFixture.sol";
import {ICLReservesLens} from "../../src/pool-cl/interfaces/ICLReservesLens.sol";
import {ICLHookStats} from "../../src/pool-cl/interfaces/ICLHookStats.sol";
import {CLReservesLens} from "../../src/pool-cl/lens/CLReservesLens.sol";
import {Create3Factory} from "pancake-create3-factory/src/Create3Factory.sol";
import {DeployCLReservesLensScript} from "../../script/10_DeployCLReservesLens.s.sol";

contract MockStatsHook is ICLHookStats {
    uint16 public bitmap;
    address public hookOverride;
    uint256 public r0;
    uint256 public r1;
    uint256 public e0;
    uint256 public e1;
    bool public supportsStats = true;

    constructor(uint16 _bitmap) {
        bitmap = _bitmap;
    }

    function set(uint256 _r0, uint256 _r1, uint256 _e0, uint256 _e1) external {
        (r0, r1, e0, e1) = (_r0, _r1, _e0, _e1);
    }

    function setSupportsStats(bool v) external {
        supportsStats = v;
    }

    function setHookOverride(address h) external {
        hookOverride = h;
    }

    function getHooksRegistrationBitmap() external view returns (uint16) {
        return bitmap;
    }

    function supportsInterface(bytes4 interfaceId) external view returns (bool) {
        return
            interfaceId == type(IERC165).interfaceId || (supportsStats && interfaceId == type(ICLHookStats).interfaceId);
    }

    function hook() external view returns (address) {
        return hookOverride == address(0) ? address(this) : hookOverride;
    }

    function getReserves(PoolKey calldata) external view returns (uint256, uint256) {
        return (r0, r1);
    }

    function getEffectiveLiquidity(PoolKey calldata) external view returns (uint256, uint256) {
        return (e0, e1);
    }
}

/// @dev Hook + stats provider whose responses can be broken in specific ways
contract ConfigurableProvider {
    enum Mode {
        OK,
        REVERT_HOOK,
        LONG_HOOK,
        BIG_HOOK,
        REVERT_RESERVES,
        SHORT_RESERVES,
        REVERT_EFFECTIVE,
        BURN_GAS
    }

    Mode public mode;

    function setMode(Mode m) external {
        mode = m;
    }

    function getHooksRegistrationBitmap() external pure returns (uint16) {
        return 0;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(ICLHookStats).interfaceId;
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        bytes4 selector = bytes4(data[:4]);
        Mode m = mode;
        if (m == Mode.BURN_GAS) {
            while (true) {}
        }
        if (selector == ICLHookStats.hook.selector) {
            if (m == Mode.REVERT_HOOK) revert("hook");
            if (m == Mode.LONG_HOOK) return abi.encode(address(this), uint256(0));
            if (m == Mode.BIG_HOOK) return abi.encode(type(uint256).max);
            return abi.encode(address(this));
        }
        if (selector == ICLHookStats.getReserves.selector) {
            if (m == Mode.REVERT_RESERVES) revert("reserves");
            if (m == Mode.SHORT_RESERVES) return abi.encode(uint256(10));
            return abi.encode(uint256(10), uint256(20));
        }
        if (selector == ICLHookStats.getEffectiveLiquidity.selector) {
            if (m == Mode.REVERT_EFFECTIVE) revert("effective");
            return abi.encode(uint256(1), uint256(2));
        }
        revert("unknown");
    }
}

/// @dev Minimal CLPoolManager stand-in with raw, writable storage for invariant-failure tests. Raw slots follow the
///      real CLPoolManager layout (pools at slot 4, ticks at +4, tickBitmap at +5).
contract MockCLPoolManager {
    uint160 public sqrtPriceX96;
    int24 public tick;
    uint128 public liquidity;
    bool public truncateBatch;
    mapping(bytes32 => bytes32) public raw;

    function setSlot0(uint160 _sqrtPriceX96, int24 _tick) external {
        (sqrtPriceX96, tick) = (_sqrtPriceX96, _tick);
    }

    function setLiquidity(uint128 _liquidity) external {
        liquidity = _liquidity;
    }

    function setTruncateBatch(bool v) external {
        truncateBatch = v;
    }

    function setRaw(bytes32 slot, bytes32 value) external {
        raw[slot] = value;
    }

    function getSlot0(PoolId) external view returns (uint160, int24, uint24, uint24) {
        return (sqrtPriceX96, tick, 0, 0);
    }

    function getLiquidity(PoolId) external view returns (uint128) {
        return liquidity;
    }

    function getPoolBitmapInfo(PoolId id, int16 word) external view returns (uint256) {
        bytes32 mappingSlot = bytes32(uint256(keccak256(abi.encode(id, uint256(4)))) + 5);
        return uint256(raw[keccak256(abi.encode(int256(word), mappingSlot))]);
    }

    function extsload(bytes32 slot) external view returns (bytes32) {
        return raw[slot];
    }

    function extsload(bytes32[] calldata slots) external view returns (bytes32[] memory values) {
        uint256 n = truncateBatch ? slots.length - 1 : slots.length;
        values = new bytes32[](n);
        for (uint256 i; i < n; i++) {
            values[i] = raw[slots[i]];
        }
    }
}

contract CLReservesLensTest is TokenFixture, Test {
    /// @dev Mirror of CLReservesLens.ScanState, used to tamper with cursors
    struct CursorState {
        uint8 version;
        uint256 blockNumber;
        bytes32 contextHash;
        uint160 sqrtPriceX96;
        int24 currentTick;
        uint128 activeLiquidity;
        int16 wordPos;
        uint16 bitPos;
        bool hasPreviousTick;
        int24 previousTick;
        uint128 runningLiquidity;
        uint256 amount0;
        uint256 amount1;
        bool observedCurrentLiquidity;
        uint128 currentLiquidity;
    }

    struct Position {
        int24 lower;
        int24 upper;
        uint128 liquidity;
    }

    IVault vault;
    ICLPoolManager poolManager;
    CLPoolManagerRouter router;
    CLReservesLens lens;

    PoolKey key; // tickSpacing 10, price 1
    mapping(PoolId => Position[]) positionsOf;

    function setUp() public {
        vault = new Vault();
        poolManager = new CLPoolManager(vault);
        vault.registerApp(address(poolManager));

        initializeTokens();
        MockERC20(Currency.unwrap(currency0)).mint(address(this), 1e36);
        MockERC20(Currency.unwrap(currency1)).mint(address(this), 1e36);
        MockERC20(Currency.unwrap(currency2)).mint(address(this), 1e36);

        router = new CLPoolManagerRouter(vault, poolManager);
        IERC20(Currency.unwrap(currency0)).approve(address(router), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(router), type(uint256).max);
        IERC20(Currency.unwrap(currency2)).approve(address(router), type(uint256).max);

        key = _key(address(0), 0, 10, 3000);
        poolManager.initialize(key, TickMath.getSqrtRatioAtTick(0));

        lens = new CLReservesLens();
    }

    // ---------------------------------------------------------------- helpers

    function _key(address hook, uint16 bitmap, int24 tickSpacing, uint24 fee) internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: currency0,
            currency1: currency1,
            hooks: IHooks(hook),
            poolManager: poolManager,
            fee: fee,
            parameters: bytes32(uint256(uint24(tickSpacing)) << 16 | uint256(bitmap))
        });
    }

    function _add(PoolKey memory k, int24 lower, int24 upper, uint128 liquidity)
        internal
        returns (uint256 amount0, uint256 amount1)
    {
        (BalanceDelta delta,) = router.modifyPosition(
            k,
            ICLPoolManager.ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: int256(uint256(liquidity)), salt: bytes32(0)
            }),
            ""
        );
        amount0 = uint256(uint128(-delta.amount0()));
        amount1 = uint256(uint128(-delta.amount1()));
        positionsOf[k.toId()].push(Position(lower, upper, liquidity));
    }

    function _swap(PoolKey memory k, bool zeroForOne, int256 amountSpecified) internal {
        router.swap(
            k,
            ICLPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_RATIO + 1 : TickMath.MAX_SQRT_RATIO - 1
            }),
            CLPoolManagerRouter.SwapTestSettings({withdrawTokens: true, settleUsingTransfer: true}),
            ""
        );
    }

    /// @dev Independent per-position reference using LiquidityAmounts (rounds down per position)
    function _reference(PoolKey memory k) internal view returns (uint256 amount0, uint256 amount1) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(k.toId());
        Position[] storage ps = positionsOf[k.toId()];
        for (uint256 i; i < ps.length; i++) {
            (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(
                sqrtPriceX96,
                TickMath.getSqrtRatioAtTick(ps[i].lower),
                TickMath.getSqrtRatioAtTick(ps[i].upper),
                ps[i].liquidity
            );
            amount0 += a0;
            amount1 += a1;
        }
    }

    function _paged(PoolKey memory k, uint32 maxReads) internal view returns (ICLReservesLens.PoolTVL memory result) {
        bytes memory cursor;
        bool done;
        uint256 pages;
        while (!done) {
            (result, cursor, done) = lens.getPoolTVLPaged(k, address(0), cursor, maxReads);
            pages++;
            require(pages < 10_000, "too many pages");
        }
    }

    // ---------------------------------------------------------------- core amounts

    function test_emptyPool() public view {
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        assertEq(r.coreAmount0, 0);
        assertEq(r.coreAmount1, 0);
        assertEq(r.activeLiquidity, 0);
        assertEq(r.sqrtPriceX96, TickMath.getSqrtRatioAtTick(0));
        assertEq(r.tick, 0);
        assertEq(r.blockNumber, block.number);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.NO_HOOK));
    }

    function test_singleInRangePosition_matchesDeposit() public {
        (uint256 d0, uint256 d1) = _add(key, -300, 300, 10 ether);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        // deposits round up, lens rounds down
        assertApproxEqAbs(r.coreAmount0, d0, 1);
        assertApproxEqAbs(r.coreAmount1, d1, 1);
        assertLe(r.coreAmount0, d0);
        assertLe(r.coreAmount1, d1);
        assertEq(r.activeLiquidity, 10 ether);
    }

    function test_mixedPositions_matchDepositsAndReference() public {
        uint256 total0;
        uint256 total1;
        (uint256 a, uint256 b) = _add(key, -300, 300, 10 ether);
        (total0, total1) = (total0 + a, total1 + b);
        (a, b) = _add(key, -1000, -100, 3 ether); // below price: token1 only
        (total0, total1) = (total0 + a, total1 + b);
        (a, b) = _add(key, 200, 5000, 7 ether); // above price: token0 only
        (total0, total1) = (total0 + a, total1 + b);
        (a, b) = _add(key, -300, 300, 1 ether); // overlap same ticks
        (total0, total1) = (total0 + a, total1 + b);
        (a, b) = _add(key, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 1 ether); // full range
        (total0, total1) = (total0 + a, total1 + b);

        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        assertApproxEqAbs(r.coreAmount0, total0, positionsOf[key.toId()].length);
        assertApproxEqAbs(r.coreAmount1, total1, positionsOf[key.toId()].length);

        (uint256 ref0, uint256 ref1) = _reference(key);
        assertApproxEqAbs(r.coreAmount0, ref0, positionsOf[key.toId()].length);
        assertApproxEqAbs(r.coreAmount1, ref1, positionsOf[key.toId()].length);
    }

    function test_afterSwaps_matchesReference() public {
        _add(key, -300, 300, 10 ether);
        _add(key, -1000, -100, 3 ether);
        _add(key, 200, 5000, 7 ether);
        _add(key, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 1 ether);

        _swap(key, false, -0.5 ether); // push price up across tick 200
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        (uint256 ref0, uint256 ref1) = _reference(key);
        assertApproxEqAbs(r.coreAmount0, ref0, positionsOf[key.toId()].length);
        assertApproxEqAbs(r.coreAmount1, ref1, positionsOf[key.toId()].length);
        assertEq(r.activeLiquidity, poolManager.getLiquidity(key.toId()));
        assertGt(r.tick, 200);

        _swap(key, true, -2 ether); // push price down across -100
        r = lens.getPoolTVL(key);
        (ref0, ref1) = _reference(key);
        assertApproxEqAbs(r.coreAmount0, ref0, positionsOf[key.toId()].length);
        assertApproxEqAbs(r.coreAmount1, ref1, positionsOf[key.toId()].length);
        assertLt(r.tick, -100);
    }

    function test_tickSpacingOne_fullScan() public {
        PoolKey memory k = _key(address(0), 0, 1, 500);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(-7));
        (uint256 d0, uint256 d1) = _add(k, -50, 33, 5 ether);
        uint256 gasBefore = gasleft();
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        emit log_named_uint("getPoolTVL gas (tickSpacing 1)", gasBefore - gasleft());
        assertApproxEqAbs(r.coreAmount0, d0, 1);
        assertApproxEqAbs(r.coreAmount1, d1, 1);
    }

    function test_maxTickSpacing() public {
        int24 ts = TickMath.MAX_TICK_SPACING;
        PoolKey memory k = _key(address(0), 0, ts, 500);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(0));
        (uint256 d0, uint256 d1) = _add(k, TickMath.minUsableTick(ts), TickMath.maxUsableTick(ts), 5 ether);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertApproxEqAbs(r.coreAmount0, d0, 1);
        assertApproxEqAbs(r.coreAmount1, d1, 1);
    }

    function test_revert_poolNotInitialized() public {
        PoolKey memory k = _key(address(0), 0, 60, 3000);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.PoolNotInitialized.selector, k.toId()));
        lens.getPoolTVL(k);
    }

    function test_revert_invalidTickSpacing() public {
        PoolKey memory k = _key(address(0), 0, 0, 3000);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.InvalidTickSpacing.selector, int24(0)));
        lens.getPoolTVL(k);
    }

    // ---------------------------------------------------------------- populated ticks / storage layout

    function test_getPopulatedTicksInWord_matchesPoolManager() public {
        _add(key, -300, 300, 10 ether);
        _add(key, -1000, -100, 3 ether);
        _add(key, -2550, -10, 2 ether);

        // compressed ticks -255, -100, -30, -10, -1 all live in word -1
        ICLReservesLens.PopulatedTick[] memory ticks = lens.getPopulatedTicksInWord(key, -1);
        assertEq(ticks.length, 5);
        int24[5] memory expected = [int24(-2550), -1000, -300, -100, -10];
        for (uint256 i; i < ticks.length; i++) {
            assertEq(ticks[i].tick, expected[i]);
            Tick.Info memory info = poolManager.getPoolTickInfo(key.toId(), ticks[i].tick);
            assertEq(ticks[i].liquidityGross, info.liquidityGross);
            assertEq(ticks[i].liquidityNet, info.liquidityNet);
        }
        ICLReservesLens.PopulatedTick[] memory word0 = lens.getPopulatedTicksInWord(key, 0);
        assertEq(word0.length, 1);
        assertEq(word0[0].tick, 300);
    }

    // ---------------------------------------------------------------- paging

    function test_paged_matchesFull() public {
        _add(key, -300, 300, 10 ether);
        _add(key, -1000, -100, 3 ether);
        _add(key, 200, 5000, 7 ether);
        _add(key, TickMath.minUsableTick(10), TickMath.maxUsableTick(10), 1 ether);
        _swap(key, false, -0.3 ether);

        ICLReservesLens.PoolTVL memory full = lens.getPoolTVL(key);
        uint32[4] memory budgets = [uint32(2), 3, 17, 0];
        for (uint256 i; i < budgets.length; i++) {
            ICLReservesLens.PoolTVL memory paged = _paged(key, budgets[i]);
            assertEq(paged.coreAmount0, full.coreAmount0);
            assertEq(paged.coreAmount1, full.coreAmount1);
            assertEq(paged.activeLiquidity, full.activeLiquidity);
        }
    }

    function test_paged_revert_invalidBudget() public {
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.InvalidScanBudget.selector, uint32(1)));
        lens.getPoolTVLPaged(key, address(0), "", 1);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.InvalidScanBudget.selector, uint32(4097)));
        lens.getPoolTVLPaged(key, address(0), "", 4097);
    }

    function test_paged_revert_cursorMismatches() public {
        _add(key, -300, 300, 10 ether);
        (, bytes memory cursor, bool done) = lens.getPoolTVLPaged(key, address(0), "", 2);
        assertFalse(done);

        // different pool
        PoolKey memory other = _key(address(0), 0, 10, 500);
        poolManager.initialize(other, TickMath.getSqrtRatioAtTick(0));
        vm.expectRevert(ICLReservesLens.CursorContextMismatch.selector);
        lens.getPoolTVLPaged(other, address(0), cursor, 2);

        // bad length
        vm.expectRevert(ICLReservesLens.InvalidCursor.selector);
        lens.getPoolTVLPaged(key, address(0), abi.encode(uint256(1)), 2);

        // state drift within the same block
        _swap(key, true, -0.1 ether);
        vm.expectRevert(ICLReservesLens.CursorStateMismatch.selector);
        lens.getPoolTVLPaged(key, address(0), cursor, 2);

        // different block
        vm.roll(block.number + 1);
        vm.expectRevert(
            abi.encodeWithSelector(ICLReservesLens.CursorBlockMismatch.selector, block.number - 1, block.number)
        );
        lens.getPoolTVLPaged(key, address(0), cursor, 2);
    }

    // ---------------------------------------------------------------- batch

    function test_batch() public {
        _add(key, -300, 300, 10 ether);
        PoolKey memory other = _key(address(0), 0, 60, 500);
        poolManager.initialize(other, TickMath.getSqrtRatioAtTick(600));
        _add(other, 0, 1200, 4 ether);

        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = key;
        keys[1] = other;
        ICLReservesLens.PoolTVL[] memory results = lens.getPoolTVLBatch(keys);
        assertEq(results.length, 2);
        assertEq(results[0].coreAmount0, lens.getPoolTVL(key).coreAmount0);
        assertEq(results[1].coreAmount1, lens.getPoolTVL(other).coreAmount1);

        vm.expectRevert(ICLReservesLens.InputLengthMismatch.selector);
        lens.getPoolTVLBatch(keys, new address[](1));
    }

    // ---------------------------------------------------------------- hooks

    function _hookPool(uint16 bitmap) internal returns (MockStatsHook hook, PoolKey memory k) {
        hook = new MockStatsHook(bitmap);
        k = _key(address(hook), bitmap, 10, 3000);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(0));
        _add(k, -600, 600, 1 ether);
    }

    function test_hookStats_direct() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.set(100, 200, 50, 60);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.DIRECT));
        assertEq(r.statsProvider, address(hook));
        assertEq(r.hookReserves0, 100);
        assertEq(r.hookReserves1, 200);
        assertEq(r.hookEffective0, 50);
        assertEq(r.hookEffective1, 60);
        assertGt(r.coreAmount0, 0);
    }

    function test_hookStats_notSupported() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.setSupportsStats(false);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.NOT_SUPPORTED));
    }

    function test_hookStats_external_and_invalidProvider() public {
        (, PoolKey memory k) = _hookPool(0);
        MockStatsHook provider = new MockStatsHook(0);
        provider.set(10, 10, 1, 1);

        // provider reports a different hook
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k, address(provider));
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_PROVIDER));

        provider.setHookOverride(address(k.hooks));
        r = lens.getPoolTVL(k, address(provider));
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.EXTERNAL));
        assertEq(r.statsProvider, address(provider));
        assertEq(r.hookReserves0, 10);
    }

    function test_hookStats_invalidResponse() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.set(1, 1, 2, 0); // effective > reserves
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_RESPONSE));
        assertEq(r.hookReserves0, 0);
        assertEq(r.hookEffective0, 0);
    }

    function test_hookPermissions_customAccounting() public {
        // afterSwap (7) + afterSwapReturnsDelta (11): never invoked by liquidity ops
        uint16 bitmap = uint16((1 << 7) | (1 << 11));
        (, PoolKey memory k) = _hookPool(bitmap);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        assertEq(r.hookPermissions, bitmap);
        assertTrue(r.hasCustomAccounting);

        (, PoolKey memory k2) = _hookPool(uint16(1 << 7));
        r = lens.getPoolTVL(k2);
        assertEq(r.hookPermissions, uint16(1 << 7));
        assertFalse(r.hasCustomAccounting);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_matchesReference(int24 lower, int24 upper, uint128 liquidity, int24 priceTick) public {
        int24 minT = TickMath.minUsableTick(10);
        int24 maxT = TickMath.maxUsableTick(10);
        lower = int24(bound(lower, minT, maxT - 10)) / 10 * 10;
        upper = int24(bound(upper, lower + 10, maxT)) / 10 * 10;
        if (upper <= lower) upper = lower + 10;
        liquidity = uint128(bound(liquidity, 1e6, 1e24));
        priceTick = int24(bound(priceTick, -200_000, 200_000));

        PoolKey memory k = _key(address(0), 0, 10, 100);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(priceTick));
        _add(k, lower, upper, liquidity);
        _add(k, -300, 300, 1 ether);

        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        (uint256 ref0, uint256 ref1) = _reference(k);
        assertApproxEqAbs(r.coreAmount0, ref0, 2);
        assertApproxEqAbs(r.coreAmount1, ref1, 2);
    }

    // ================================================================ additional coverage

    // ---------------------------------------------------------------- extra helpers

    function _remove(PoolKey memory k, int24 lower, int24 upper, uint128 liquidity) internal {
        router.modifyPosition(
            k,
            ICLPoolManager.ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: -int256(uint256(liquidity)), salt: bytes32(0)
            }),
            ""
        );
        Position[] storage ps = positionsOf[k.toId()];
        for (uint256 i; i < ps.length; i++) {
            if (ps[i].lower == lower && ps[i].upper == upper && ps[i].liquidity >= liquidity) {
                ps[i].liquidity -= liquidity;
                return;
            }
        }
        revert("position not tracked");
    }

    /// @dev Swaps a large amount so the price stops exactly at sqrtPriceLimitX96
    function _swapToPrice(PoolKey memory k, bool zeroForOne, uint160 sqrtPriceLimitX96) internal {
        router.swap(
            k,
            ICLPoolManager.SwapParams({
                zeroForOne: zeroForOne, amountSpecified: -1e30, sqrtPriceLimitX96: sqrtPriceLimitX96
            }),
            CLPoolManagerRouter.SwapTestSettings({withdrawTokens: true, settleUsingTransfer: true}),
            ""
        );
    }

    function _assertMatchesReference(PoolKey memory k) internal view returns (ICLReservesLens.PoolTVL memory r) {
        r = lens.getPoolTVL(k);
        (uint256 ref0, uint256 ref1) = _reference(k);
        uint256 tolerance = positionsOf[k.toId()].length + 1;
        assertApproxEqAbs(r.coreAmount0, ref0, tolerance, "amount0 vs reference");
        assertApproxEqAbs(r.coreAmount1, ref1, tolerance, "amount1 vs reference");
        assertEq(r.activeLiquidity, poolManager.getLiquidity(k.toId()), "active liquidity");
    }

    function _mockKey(MockCLPoolManager mock) internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: currency0,
            currency1: currency1,
            hooks: IHooks(address(0)),
            poolManager: IPoolManager(address(mock)),
            fee: 3000,
            parameters: bytes32(uint256(10) << 16)
        });
    }

    function _stateSlot(PoolId id) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(id, uint256(4))));
    }

    function _bitmapSlot(PoolId id, int16 word) internal pure returns (bytes32) {
        return keccak256(abi.encode(int256(word), bytes32(_stateSlot(id) + 5)));
    }

    function _tickSlot(PoolId id, int24 t) internal pure returns (bytes32) {
        return keccak256(abi.encode(int256(t), bytes32(_stateSlot(id) + 4)));
    }

    /// @dev Marks `t` initialized in the bitmap and writes its liquidityGross/liquidityNet word
    function _mockTick(MockCLPoolManager mock, PoolId id, int24 tickSpacing, int24 t, uint128 gross, int128 net)
        internal
    {
        int24 compressed = t / tickSpacing;
        int16 word = int16(compressed >> 8);
        uint8 bit = uint8(int8(compressed % 256 < 0 ? compressed % 256 + 256 : compressed % 256));
        bytes32 slot = _bitmapSlot(id, word);
        mock.setRaw(slot, bytes32(uint256(mock.raw(slot)) | (uint256(1) << bit)));
        mock.setRaw(_tickSlot(id, t), bytes32((uint256(uint128(net)) << 128) | uint256(gross)));
    }

    function _mockPool() internal returns (MockCLPoolManager mock, PoolKey memory k) {
        mock = new MockCLPoolManager();
        mock.setSlot0(TickMath.getSqrtRatioAtTick(0), 0);
        k = _mockKey(mock);
    }

    // ---------------------------------------------------------------- core amounts: curve shapes

    /// @dev Two positions sharing a boundary tick: liquidityNet at tick 0 is zero but the tick stays initialized
    function test_sharedBoundaryTick_zeroNetIsSkipped() public {
        _swapToPrice(key, false, TickMath.getSqrtRatioAtTick(100)); // empty pool: price jumps to tick 100
        (uint256 a0, uint256 a1) = _add(key, -300, 0, 5 ether);
        (uint256 b0, uint256 b1) = _add(key, 0, 300, 5 ether);

        ICLReservesLens.PopulatedTick[] memory ticks = lens.getPopulatedTicksInWord(key, 0);
        assertEq(ticks[0].tick, 0);
        assertEq(ticks[0].liquidityNet, 0);
        assertEq(ticks[0].liquidityGross, 10 ether);

        ICLReservesLens.PoolTVL memory r = _assertMatchesReference(key);
        assertApproxEqAbs(r.coreAmount0, a0 + b0, 2);
        assertApproxEqAbs(r.coreAmount1, a1 + b1, 2);
        assertEq(r.activeLiquidity, 5 ether);
    }

    /// @dev Price sits in a gap between positions, so no interval contains the current tick and active liquidity is 0
    function test_priceInLiquidityGap() public {
        (, uint256 below1) = _add(key, -1000, -500, 2 ether);
        (uint256 above0,) = _add(key, 500, 1000, 3 ether);
        ICLReservesLens.PoolTVL memory r = _assertMatchesReference(key);
        assertEq(r.activeLiquidity, 0);
        assertApproxEqAbs(r.coreAmount0, above0, 1);
        assertApproxEqAbs(r.coreAmount1, below1, 1);
    }

    function test_removeLiquidity_partialAndFull() public {
        _add(key, -300, 300, 10 ether);
        _add(key, -1000, -100, 3 ether);

        _remove(key, -300, 300, 4 ether);
        _assertMatchesReference(key);

        _remove(key, -300, 300, 6 ether);
        _remove(key, -1000, -100, 3 ether);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key);
        assertEq(r.coreAmount0, 0);
        assertEq(r.coreAmount1, 0);
        assertEq(r.activeLiquidity, 0);
        assertEq(lens.getPopulatedTicksInWord(key, -1).length, 0);
        assertEq(lens.getPopulatedTicksInWord(key, 0).length, 0);
    }

    /// @dev Moving down onto a tick leaves slot0.tick = boundary - 1 with sqrtPrice exactly at the boundary
    function test_priceExactlyOnTickBoundary_fromAbove() public {
        _add(key, -300, 300, 10 ether);
        _add(key, -1000, -100, 3 ether);
        _swapToPrice(key, true, TickMath.getSqrtRatioAtTick(-100));
        ICLReservesLens.PoolTVL memory r = _assertMatchesReference(key);
        assertEq(r.sqrtPriceX96, TickMath.getSqrtRatioAtTick(-100));
        assertEq(r.tick, -101);
    }

    /// @dev Moving up onto a tick crosses it, leaving slot0.tick = boundary
    function test_priceExactlyOnTickBoundary_fromBelow() public {
        _add(key, -300, 300, 10 ether);
        _add(key, 100, 1000, 3 ether);
        _swapToPrice(key, false, TickMath.getSqrtRatioAtTick(300));
        ICLReservesLens.PoolTVL memory r = _assertMatchesReference(key);
        assertEq(r.sqrtPriceX96, TickMath.getSqrtRatioAtTick(300));
        assertEq(r.tick, 300);
        assertEq(r.activeLiquidity, 3 ether);
    }

    /// @dev Price pushed beyond every usable tick: the whole curve is token0 (below) or token1 (above)
    function test_priceBeyondAllTicks() public {
        _add(key, -300, 300, 1e12);
        _swapToPrice(key, true, TickMath.MIN_SQRT_RATIO + 1);
        ICLReservesLens.PoolTVL memory r = _assertMatchesReference(key);
        assertLt(r.tick, TickMath.minUsableTick(10));
        assertEq(r.coreAmount1, 0);
        assertGt(r.coreAmount0, 0);

        _swapToPrice(key, false, TickMath.MAX_SQRT_RATIO - 1);
        r = _assertMatchesReference(key);
        assertGt(r.tick, TickMath.maxUsableTick(10));
        assertEq(r.coreAmount0, 0);
        assertGt(r.coreAmount1, 0);
    }

    function test_revert_tickSpacingTooLarge() public {
        int24 ts = TickMath.MAX_TICK_SPACING + 1;
        PoolKey memory k = _key(address(0), 0, ts, 3000);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.InvalidTickSpacing.selector, ts));
        lens.getPoolTVL(k);
    }

    /// @dev The manager is part of the pool id, so pointing the key at another manager finds no pool
    function test_revert_keyWithOtherManager() public {
        _add(key, -300, 300, 1 ether);
        PoolKey memory k = key;
        k.poolManager = IPoolManager(address(new CLPoolManager(vault)));
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.PoolNotInitialized.selector, k.toId()));
        lens.getPoolTVL(k);
    }

    // ---------------------------------------------------------------- getPopulatedTicksInWord

    function test_getPopulatedTicksInWord_emptyWord() public {
        _add(key, -300, 300, 1 ether);
        assertEq(lens.getPopulatedTicksInWord(key, 100).length, 0);
        assertEq(lens.getPopulatedTicksInWord(key, type(int16).max).length, 0);
    }

    function test_getPopulatedTicksInWord_revert_poolNotInitialized() public {
        PoolKey memory k = _key(address(0), 0, 60, 3000);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.PoolNotInitialized.selector, k.toId()));
        lens.getPopulatedTicksInWord(k, 0);
    }

    // ---------------------------------------------------------------- paging

    function test_paged_defaultOverload() public {
        _add(key, -300, 300, 10 ether);
        _add(key, 200, 5000, 7 ether);
        ICLReservesLens.PoolTVL memory full = lens.getPoolTVL(key);

        bytes memory cursor;
        bool done;
        ICLReservesLens.PoolTVL memory r;
        uint256 pages;
        while (!done) {
            (r, cursor, done) = lens.getPoolTVLPaged(key, cursor);
            pages++;
        }
        // 694 bitmap words + 4 ticks at 512 reads per page
        assertEq(pages, 2);
        assertEq(cursor.length, 0);
        assertEq(r.coreAmount0, full.coreAmount0);
        assertEq(r.coreAmount1, full.coreAmount1);
    }

    function test_paged_budgetBoundaries() public {
        _add(key, -300, 300, 10 ether);
        ICLReservesLens.PoolTVL memory full = lens.getPoolTVL(key);
        assertEq(_paged(key, 2).coreAmount0, full.coreAmount0);
        // 4096 reads covers all 694 words of a tickSpacing-10 pool in one page
        (ICLReservesLens.PoolTVL memory r, bytes memory cursor, bool done) =
            lens.getPoolTVLPaged(key, address(0), "", 4096);
        assertTrue(done);
        assertEq(cursor.length, 0);
        assertEq(r.coreAmount0, full.coreAmount0);
    }

    /// @dev Several ticks share word -1, so a 2-read budget must stop and resume mid-word
    function test_paged_resumesMidWord() public {
        _add(key, -2550, -10, 2 ether);
        _add(key, -1000, -100, 3 ether);
        _add(key, -300, 300, 10 ether);
        ICLReservesLens.PoolTVL memory full = lens.getPoolTVL(key);

        bytes memory cursor;
        bool done;
        bool sawMidWord;
        ICLReservesLens.PoolTVL memory r;
        while (!done) {
            (r, cursor, done) = lens.getPoolTVLPaged(key, address(0), cursor, 2);
            if (!done) {
                assertEq(cursor.length, 15 * 32);
                CursorState memory c = abi.decode(cursor, (CursorState));
                if (c.wordPos == -1 && c.bitPos != 0) sawMidWord = true;
            }
        }
        assertTrue(sawMidWord);
        assertEq(r.coreAmount0, full.coreAmount0);
        assertEq(r.coreAmount1, full.coreAmount1);
    }

    function test_paged_tickSpacingOne_defaultBudget() public {
        PoolKey memory k = _key(address(0), 0, 1, 500);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(-7));
        _add(k, -50, 33, 5 ether);
        _add(k, -887000, 887000, 1 ether);
        ICLReservesLens.PoolTVL memory full = lens.getPoolTVL(k);
        ICLReservesLens.PoolTVL memory paged = _paged(k, 0);
        assertEq(paged.coreAmount0, full.coreAmount0);
        assertEq(paged.coreAmount1, full.coreAmount1);
    }

    /// @dev Hook stats are only probed on the final page; intermediate pages report partial core data
    function test_paged_hookStatsOnlyOnFinalPage() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.set(100, 200, 50, 60);

        (ICLReservesLens.PoolTVL memory r, bytes memory cursor, bool done) = lens.getPoolTVLPaged(k, address(0), "", 2);
        assertFalse(done);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.NOT_SUPPORTED));
        assertEq(r.hookReserves0, 0);

        while (!done) {
            (r, cursor, done) = lens.getPoolTVLPaged(k, address(0), cursor, 4096);
        }
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.DIRECT));
        assertEq(r.hookReserves0, 100);
        assertEq(r.coreAmount0, lens.getPoolTVL(k).coreAmount0);
    }

    function test_paged_revert_cursorVersionAndBitPos() public {
        _add(key, -300, 300, 10 ether);
        (, bytes memory cursor,) = lens.getPoolTVLPaged(key, address(0), "", 2);
        CursorState memory c = abi.decode(cursor, (CursorState));

        c.version = 2;
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.UnsupportedCursorVersion.selector, uint8(2)));
        lens.getPoolTVLPaged(key, address(0), abi.encode(c), 2);

        c.version = 1;
        c.bitPos = 257;
        vm.expectRevert(ICLReservesLens.InvalidCursor.selector);
        lens.getPoolTVLPaged(key, address(0), abi.encode(c), 2);

        // bitPos 256 is valid: it skips the rest of the current word
        c.bitPos = 256;
        lens.getPoolTVLPaged(key, address(0), abi.encode(c), 2);
    }

    /// @dev Snapshot fields are re-checked against live state, so a forged price, tick or liquidity is rejected
    function test_paged_revert_forgedSnapshot() public {
        _add(key, -300, 300, 10 ether);
        (, bytes memory cursor,) = lens.getPoolTVLPaged(key, address(0), "", 2);
        CursorState memory c = abi.decode(cursor, (CursorState));

        CursorState memory forged = c;
        forged.activeLiquidity = c.activeLiquidity + 1;
        vm.expectRevert(ICLReservesLens.CursorStateMismatch.selector);
        lens.getPoolTVLPaged(key, address(0), abi.encode(forged), 2);

        forged = abi.decode(cursor, (CursorState));
        forged.currentTick = c.currentTick + 1;
        vm.expectRevert(ICLReservesLens.CursorStateMismatch.selector);
        lens.getPoolTVLPaged(key, address(0), abi.encode(forged), 2);

        forged = abi.decode(cursor, (CursorState));
        forged.sqrtPriceX96 = c.sqrtPriceX96 + 1;
        vm.expectRevert(ICLReservesLens.CursorStateMismatch.selector);
        lens.getPoolTVLPaged(key, address(0), abi.encode(forged), 2);
    }

    // ---------------------------------------------------------------- batch

    function test_batch_withProviders() public {
        _add(key, -300, 300, 10 ether);
        (MockStatsHook hook, PoolKey memory hooked) = _hookPool(0);
        hook.set(7, 8, 1, 2);

        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = key;
        keys[1] = hooked;
        address[] memory providers = new address[](2);
        providers[1] = address(hook);

        ICLReservesLens.PoolTVL[] memory results = lens.getPoolTVLBatch(keys, providers);
        assertEq(uint8(results[0].statsStatus), uint8(ICLReservesLens.HookStatsStatus.NO_HOOK));
        assertEq(uint8(results[1].statsStatus), uint8(ICLReservesLens.HookStatsStatus.DIRECT));
        assertEq(results[1].hookReserves0, 7);
        assertEq(results[0].coreAmount0, lens.getPoolTVL(key).coreAmount0);

        assertEq(lens.getPoolTVLBatch(new PoolKey[](0)).length, 0);
    }

    // ---------------------------------------------------------------- hook stats

    function test_hookStats_noHookIgnoresProvider() public {
        _add(key, -300, 300, 1 ether);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(key, address(0xBEEF));
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.NO_HOOK));
        assertEq(r.statsProvider, address(0));
    }

    function test_hookStats_explicitProviderEqualToHookIsDirect() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.set(1, 1, 1, 1);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k, address(hook));
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.DIRECT));
        assertEq(r.statsProvider, address(hook));
    }

    function test_hookStats_externalProviderWithoutInterface() public {
        (, PoolKey memory k) = _hookPool(0);
        // EOA provider
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k, address(0xBEEF));
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_PROVIDER));
        // contract that does not implement ERC165
        r = lens.getPoolTVL(k, address(lens));
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_PROVIDER));
    }

    function _providerPool() internal returns (ConfigurableProvider provider, PoolKey memory k) {
        provider = new ConfigurableProvider();
        k = _key(address(provider), 0, 10, 3000);
        poolManager.initialize(k, TickMath.getSqrtRatioAtTick(0));
        _add(k, -600, 600, 1 ether);
    }

    function _statusFor(ConfigurableProvider provider, PoolKey memory k, ConfigurableProvider.Mode mode)
        internal
        returns (ICLReservesLens.PoolTVL memory r)
    {
        provider.setMode(mode);
        r = lens.getPoolTVL(k);
        assertGt(r.coreAmount0, 0, "core amounts must survive hook failures");
    }

    function test_hookStats_providerFailureModes() public {
        (ConfigurableProvider provider, PoolKey memory k) = _providerPool();

        ICLReservesLens.PoolTVL memory r = _statusFor(provider, k, ConfigurableProvider.Mode.OK);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.DIRECT));
        assertEq(r.hookReserves1, 20);
        assertEq(r.hookEffective1, 2);

        r = _statusFor(provider, k, ConfigurableProvider.Mode.REVERT_HOOK);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.CALL_FAILED));

        r = _statusFor(provider, k, ConfigurableProvider.Mode.LONG_HOOK);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_RESPONSE));

        r = _statusFor(provider, k, ConfigurableProvider.Mode.BIG_HOOK);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_PROVIDER));

        r = _statusFor(provider, k, ConfigurableProvider.Mode.REVERT_RESERVES);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.CALL_FAILED));

        r = _statusFor(provider, k, ConfigurableProvider.Mode.SHORT_RESERVES);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INVALID_RESPONSE));

        r = _statusFor(provider, k, ConfigurableProvider.Mode.REVERT_EFFECTIVE);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.CALL_FAILED));
        assertEq(r.hookReserves0, 0, "partial stats must not leak");
    }

    /// @dev A provider that burns all gas it is given is bounded by HOOK_STATS_GAS_LIMIT and reported as CALL_FAILED
    function test_hookStats_gasBurningProviderIsBounded() public {
        (ConfigurableProvider provider, PoolKey memory k) = _providerPool();

        provider.setMode(ConfigurableProvider.Mode.OK);
        uint256 gasBefore = gasleft();
        lens.getPoolTVL(k);
        uint256 honestGas = gasBefore - gasleft();

        provider.setMode(ConfigurableProvider.Mode.BURN_GAS);
        gasBefore = gasleft();
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        uint256 burnGas = gasBefore - gasleft();

        // supportsInterface is a real function so ERC165 passes; hook() then burns its whole 500k stipend
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.CALL_FAILED));
        assertGt(r.coreAmount0, 0);
        assertLt(burnGas, honestGas + 520_000);
    }

    /// @dev With enough gas for the core scan but not the stats budget, stats degrade to INSUFFICIENT_GAS
    function test_hookStats_insufficientGas() public {
        (MockStatsHook hook, PoolKey memory k) = _hookPool(0);
        hook.set(1, 1, 1, 1);

        // measure the core scan on an identical pool without a hook
        PoolKey memory twin = _key(address(0), 0, 10, 500);
        poolManager.initialize(twin, TickMath.getSqrtRatioAtTick(0));
        _add(twin, -600, 600, 1 ether);
        uint256 gasBefore = gasleft();
        lens.getPoolTVL(twin);
        uint256 coreGas = gasBefore - gasleft();

        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL{gas: coreGas + 1_000_000}(k);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.INSUFFICIENT_GAS));
        assertEq(r.statsProvider, address(hook));
        assertGt(r.coreAmount0, 0);

        r = lens.getPoolTVL(k);
        assertEq(uint8(r.statsStatus), uint8(ICLReservesLens.HookStatsStatus.DIRECT));
    }

    function test_hookPermissions_allBits() public {
        // every return-delta flag on its own, together with the callback it requires
        uint8[4] memory deltaBits = [uint8(10), 11, 12, 13];
        uint8[4] memory requiredBits = [uint8(6), 7, 3, 5];
        for (uint256 i; i < 4; i++) {
            uint16 bitmap = uint16((1 << deltaBits[i]) | (1 << requiredBits[i]));
            // no liquidity is added, so the mock hook is never called back
            MockStatsHook hook = new MockStatsHook(bitmap);
            PoolKey memory k = _key(address(hook), bitmap, 10, 3000);
            poolManager.initialize(k, TickMath.getSqrtRatioAtTick(0));
            ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
            assertEq(r.hookPermissions, bitmap);
            assertTrue(r.hasCustomAccounting);
        }
    }

    // ---------------------------------------------------------------- invariant failures (mock manager)

    function test_mock_happyPath() public {
        (MockCLPoolManager mock, PoolKey memory k) = _mockPool();
        _mockTick(mock, k.toId(), 10, -100, 1 ether, 1 ether);
        _mockTick(mock, k.toId(), 10, 100, 1 ether, -1 ether);
        mock.setLiquidity(1 ether);
        ICLReservesLens.PoolTVL memory r = lens.getPoolTVL(k);
        (uint256 e0, uint256 e1) = LiquidityAmounts.getAmountsForLiquidity(
            TickMath.getSqrtRatioAtTick(0), TickMath.getSqrtRatioAtTick(-100), TickMath.getSqrtRatioAtTick(100), 1 ether
        );
        assertEq(r.coreAmount0, e0);
        assertEq(r.coreAmount1, e1);
        assertEq(_paged(k, 2).coreAmount0, e0);
    }

    function test_mock_revert_activeLiquidityMismatch() public {
        (MockCLPoolManager mock, PoolKey memory k) = _mockPool();
        _mockTick(mock, k.toId(), 10, -100, 1 ether, 1 ether);
        _mockTick(mock, k.toId(), 10, 100, 1 ether, -1 ether);
        mock.setLiquidity(1 ether + 1);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.LiquidityInvariantFailed.selector, k.toId()));
        lens.getPoolTVL(k);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.LiquidityInvariantFailed.selector, k.toId()));
        lens.getPoolTVLPaged(k, address(0), "", 4096);
    }

    function test_mock_revert_runningLiquidityNotClosed() public {
        (MockCLPoolManager mock, PoolKey memory k) = _mockPool();
        _mockTick(mock, k.toId(), 10, -100, 1 ether, 1 ether);
        mock.setLiquidity(1 ether);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.LiquidityInvariantFailed.selector, k.toId()));
        lens.getPoolTVL(k);
    }

    function test_mock_revert_negativeRunningLiquidity() public {
        (MockCLPoolManager mock, PoolKey memory k) = _mockPool();
        _mockTick(mock, k.toId(), 10, -100, 1 ether, -1 ether);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.LiquidityInvariantFailed.selector, k.toId()));
        lens.getPoolTVL(k);
    }

    function test_mock_revert_bitmapBitWithoutTickData() public {
        (MockCLPoolManager mock, PoolKey memory k) = _mockPool();
        _mockTick(mock, k.toId(), 10, -100, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.TickInvariantFailed.selector, k.toId(), int256(-100)));
        lens.getPoolTVL(k);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.TickInvariantFailed.selector, k.toId(), int256(-100)));
        lens.getPopulatedTicksInWord(k, -1);
    }

    function test_mock_revert_bitBeyondUsableRange() public {
        (MockCLPoolManager mock, PoolKey memory k) = _mockPool();
        // maxUsableTick(10) = 887270 (compressed 88727, word 346 bit 151); bit 152 decodes to tick 887280
        int16 word = 346;
        bytes32 slot = _bitmapSlot(k.toId(), word);
        mock.setRaw(slot, bytes32(uint256(1) << 152));
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.TickInvariantFailed.selector, k.toId(), int256(887280)));
        lens.getPoolTVL(k);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.TickInvariantFailed.selector, k.toId(), int256(887280)));
        lens.getPopulatedTicksInWord(k, word);
    }

    function test_mock_revert_truncatedBatchRead() public {
        (MockCLPoolManager mock, PoolKey memory k) = _mockPool();
        mock.setTruncateBatch(true);
        int16 firstWord = int16((TickMath.minUsableTick(10) / 10) >> 8);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICLReservesLens.ManagerBatchReadFailed.selector,
                address(mock),
                _bitmapSlot(k.toId(), firstWord),
                _bitmapSlot(k.toId(), firstWord + 255),
                uint256(256)
            )
        );
        lens.getPoolTVL(k);
    }

    function test_mock_revert_cursorAfterPoolReset() public {
        (MockCLPoolManager mock, PoolKey memory k) = _mockPool();
        (, bytes memory cursor, bool done) = lens.getPoolTVLPaged(k, address(0), "", 2);
        assertFalse(done);
        mock.setSlot0(0, 0);
        vm.expectRevert(abi.encodeWithSelector(ICLReservesLens.PoolNotInitialized.selector, k.toId()));
        lens.getPoolTVLPaged(k, address(0), cursor, 2);
    }

    // ---------------------------------------------------------------- deployment

    /// @dev Mirrors script/10_DeployCLReservesLens.s.sol: deploy through Create3Factory with the script's salt, then
    ///      use the deployed lens against a live pool
    function test_deployViaCreate3Factory() public {
        Create3Factory factory = new Create3Factory();
        DeployCLReservesLensScript script = new DeployCLReservesLensScript();
        bytes32 salt = script.getDeploymentSalt();
        assertEq(salt, keccak256("INFINITY-PERIPHERY/CLReservesLens/1.0.0"));

        bytes memory creationCode = type(CLReservesLens).creationCode;
        address expected = factory.computeAddress(salt);
        address deployed = factory.deploy(salt, creationCode, keccak256(creationCode), 0, new bytes(0), 0);
        assertEq(deployed, expected);
        assertGt(deployed.code.length, 0);

        (uint256 d0, uint256 d1) = _add(key, -300, 300, 10 ether);
        ICLReservesLens.PoolTVL memory r = CLReservesLens(deployed).getPoolTVL(key);
        assertApproxEqAbs(r.coreAmount0, d0, 1);
        assertApproxEqAbs(r.coreAmount1, d1, 1);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_multiplePositionsAndSwap(uint256 seed, bool zeroForOne, uint128 swapAmount) public {
        for (uint256 i; i < 4; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            int24 lower = int24(int256(bound(r % 1e9, 0, 4000))) * 10 - 20000;
            int24 upper = lower + int24(int256(bound((r >> 64) % 1e9, 1, 2000))) * 10;
            _add(key, lower, upper, uint128(bound(r >> 128, 1e15, 1e22)));
        }
        swapAmount = uint128(bound(swapAmount, 1, 1e21));
        _swap(key, zeroForOne, -int256(uint256(swapAmount)));
        _assertMatchesReference(key);
    }

    function testFuzz_pagedMatchesFull(uint256 seed, uint32 budget) public {
        for (uint256 i; i < 3; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            int24 lower = int24(int256(bound(r % 1e9, 0, 4000))) * 10 - 20000;
            int24 upper = lower + int24(int256(bound((r >> 64) % 1e9, 1, 2000))) * 10;
            _add(key, lower, upper, uint128(bound(r >> 128, 1e15, 1e22)));
        }
        budget = uint32(bound(budget, 2, 4096));
        ICLReservesLens.PoolTVL memory full = lens.getPoolTVL(key);
        ICLReservesLens.PoolTVL memory paged = _paged(key, budget);
        assertEq(paged.coreAmount0, full.coreAmount0);
        assertEq(paged.coreAmount1, full.coreAmount1);
    }
}
