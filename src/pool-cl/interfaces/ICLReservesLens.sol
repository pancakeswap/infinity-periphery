// SPDX-License-Identifier: MIT
/*
 * Copyright 2023 Universal Navigation Inc.
 * Copyright (C) 2026 PancakeSwap
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
 * documentation files (the “Software”), to deal in the Software without restriction, including without limitation the
 * rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 * permit persons to whom the Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
 * Software.
 *
 * THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
 * WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
 * COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
 * OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
pragma solidity ^0.8.0;

import {PoolId} from "infinity-core/src/types/PoolId.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";

/// @title CLReservesLens interface
/// @notice Computes the token amounts represented by an Infinity CL pool's aggregate core liquidity curve
/// @dev Infinity PoolKeys carry their pool manager, so no manager argument is taken: every call reads from
///      key.poolManager, which must be a CLPoolManager. Core amounts are
///      liquidity principal at the current price. They exclude uncollected LP fees, protocol fees, donations, and
///      hook-managed assets. Hook-reported reserves and effective liquidity are returned separately and must not be
///      treated as core-derived values. Calls are intended to use an explicit RPC block tag when results are stored or
///      compared over time.
interface ICLReservesLens {
    /// @notice Status of optional hook statistics
    /// @dev DIRECT means the resolved provider is the hook itself (whether resolved from address(0) or passed
    ///      explicitly); EXTERNAL means a distinct third-party provider. INSUFFICIENT_GAS means a probe or stats call
    ///      was not attempted because remaining gas could not guarantee its stipend after the EIP-150 63/64 reduction
    ///      (checked up front and again before each stats call, since memory-expansion overhead scales with prior
    ///      work in the call frame); core fields are still valid and the caller can retry with more gas.
    enum HookStatsStatus {
        NO_HOOK,
        NOT_SUPPORTED,
        DIRECT,
        EXTERNAL,
        INVALID_PROVIDER,
        CALL_FAILED,
        INVALID_RESPONSE,
        INSUFFICIENT_GAS
    }

    /// @notice Complete pool liquidity-TVL snapshot
    struct PoolTVL {
        /// @notice Fee-excluded token0 principal derived from CLPoolManager liquidity state
        uint256 coreAmount0;
        /// @notice Fee-excluded token1 principal derived from CLPoolManager liquidity state
        uint256 coreAmount1;
        /// @notice Hook-reported token0 assets under management; meaningful only for DIRECT or EXTERNAL status
        uint256 hookReserves0;
        /// @notice Hook-reported token1 assets under management; meaningful only for DIRECT or EXTERNAL status
        uint256 hookReserves1;
        /// @notice Hook-reported token0 liquidity immediately available to swap
        uint256 hookEffective0;
        /// @notice Hook-reported token1 liquidity immediately available to swap
        uint256 hookEffective1;
        /// @notice Pool sqrt price used for the core calculation
        uint160 sqrtPriceX96;
        /// @notice Pool tick used for the core calculation
        int24 tick;
        /// @notice Active core liquidity stored by CLPoolManager
        uint128 activeLiquidity;
        /// @notice Block number at which this snapshot was evaluated
        uint256 blockNumber;
        /// @notice Hook-stats provider queried for hook statistics, if any
        address statsProvider;
        /// @notice The fourteen CL hook registration bits decoded from key.parameters
        uint16 hookPermissions;
        /// @notice Whether any return-delta registration bit permits custom accounting
        bool hasCustomAccounting;
        /// @notice Availability and provenance of the hook-reported fields
        HookStatsStatus statsStatus;
    }

    /// @notice Initialized tick data compatible with the v3 TickLens field layout
    struct PopulatedTick {
        int24 tick;
        int128 liquidityNet;
        uint128 liquidityGross;
    }

    /// @notice Thrown when the pool identified by the supplied key is not initialized
    error PoolNotInitialized(PoolId poolId);

    /// @notice Thrown when tick spacing is outside CL bounds
    error InvalidTickSpacing(int24 tickSpacing);

    /// @notice Thrown when a paged-call work budget is outside supported bounds
    error InvalidScanBudget(uint32 maxReads);

    /// @notice Thrown when the pool manager returns a malformed response to a batched extsload
    error ManagerBatchReadFailed(address manager, bytes32 firstSlot, bytes32 lastSlot, uint256 count);

    /// @notice Thrown when reconstructed liquidity is inconsistent with CLPoolManager state
    error LiquidityInvariantFailed(PoolId poolId);

    /// @notice Thrown when an initialized tick is inconsistent with its bitmap entry or pool bounds
    error TickInvariantFailed(PoolId poolId, int256 tick);

    /// @notice Thrown when a continuation cursor has an invalid encoding
    error InvalidCursor();

    /// @notice Thrown when a continuation cursor version is unsupported
    error UnsupportedCursorVersion(uint8 version);

    /// @notice Thrown when a cursor is used with a different chain, manager, or pool
    error CursorContextMismatch();

    /// @notice Thrown when pages are evaluated at different blocks
    error CursorBlockMismatch(uint256 expected, uint256 actual);

    /// @notice Thrown when a resumed cursor's price, tick, or active liquidity does not match live manager state
    /// @dev Catches forged snapshot fields and same-block state drift (e.g. pages evaluated against a pending tag)
    error CursorStateMismatch();

    /// @notice Thrown when parallel batch inputs have different lengths
    error InputLengthMismatch();

    /// @notice Computes the complete pool snapshot in one call, probing the pool's hook for statistics
    /// @dev Convenience form of getPoolTVL(key, address(0)); see that overload for gas caveats
    /// @param key Complete pool key emitted by CLPoolManager.Initialize
    /// @return result Fee-excluded core amounts and separately labeled optional hook statistics
    function getPoolTVL(PoolKey calldata key) external view returns (PoolTVL memory result);

    /// @notice Computes the complete pool snapshot in one call
    /// @dev The full initialized-tick domain is scanned. Bitmap-word reads alone cost ~25M gas for a tick-spacing-one
    ///      pool even when it is nearly empty (measured in CLReservesLens.t.sol), which is close to a 30M block-style
    ///      gas limit (though most providers cap eth_call higher, e.g. geth's 50M default); use getPoolTVLPaged for
    ///      small tick spacings or providers with low simulation gas limits.
    /// @param key Complete pool key emitted by CLPoolManager.Initialize
    /// @param statsProvider Optional external ICLHookStats provider, or address(0) to probe the hook directly
    /// @return result Fee-excluded core amounts and separately labeled optional hook statistics
    function getPoolTVL(PoolKey calldata key, address statsProvider) external view returns (PoolTVL memory result);

    /// @notice Computes complete snapshots for multiple pools, probing each pool's hook for statistics
    /// @dev Convenience form of getPoolTVLBatch(keys, statsProviders) with every provider zero
    /// @param keys Complete pool keys
    function getPoolTVLBatch(PoolKey[] calldata keys) external view returns (PoolTVL[] memory results);

    /// @notice Computes complete snapshots for multiple pools
    /// @dev One expensive pool reverts the complete batch. Prefer independent RPC calls for large or untrusted batches.
    /// @param keys Complete pool keys
    /// @param statsProviders One optional provider per key; use address(0) to probe each hook directly
    function getPoolTVLBatch(PoolKey[] calldata keys, address[] calldata statsProviders)
        external
        view
        returns (PoolTVL[] memory results);

    /// @notice Returns all initialized ticks in one compressed bitmap word, in ascending tick order
    /// @dev Field layout mirrors v3 TickLens, adapted to an Infinity CLPoolManager and PoolKey.
    function getPopulatedTicksInWord(PoolKey calldata key, int16 wordPos)
        external
        view
        returns (PopulatedTick[] memory populatedTicks);

    /// @notice Computes a bounded portion of a pool snapshot with the default page budget, probing the pool's hook
    /// @dev Convenience form of getPoolTVLPaged(key, address(0), cursor, 0); see that overload for cursor
    ///      handling requirements
    /// @param key Complete pool key emitted by CLPoolManager.Initialize
    /// @param cursor Empty to start or the exact opaque cursor returned by the prior page
    function getPoolTVLPaged(PoolKey calldata key, bytes calldata cursor)
        external
        view
        returns (PoolTVL memory result, bytes memory nextCursor, bool done);

    /// @notice Computes a bounded portion of a pool snapshot
    /// @dev Pass an empty cursor to start and pass returned cursors unchanged. All pages must use the same explicit block
    ///      tag. Intermediate results are incomplete and must not be treated as TVL. Cursor provenance cannot be
    ///      authenticated by this stateless contract, so pagination is intended for offchain callers. The cursor's
    ///      price, tick, and active-liquidity fields are verified against live manager state on resume, but the scan
    ///      position and amount accumulators are trusted as-is: a caller-crafted cursor yields a garbage result for
    ///      that caller only. Never treat a result resumed from a third party's cursor as authentic.
    /// @param key Complete pool key emitted by CLPoolManager.Initialize
    /// @param statsProvider Optional external ICLHookStats provider, or address(0) to probe the hook directly
    /// @param cursor Empty to start or the exact opaque cursor returned by the prior page
    /// @param maxReads Approximate bitmap/tick storage-read work budget for this page; 0 selects the default budget
    ///                 of 512 reads (~2M gas per page)
    /// @return result Complete only when done is true
    /// @return nextCursor Opaque continuation cursor, empty when done is true
    /// @return done Whether the complete result has been produced
    function getPoolTVLPaged(PoolKey calldata key, address statsProvider, bytes calldata cursor, uint32 maxReads)
        external
        view
        returns (PoolTVL memory result, bytes memory nextCursor, bool done);
}
