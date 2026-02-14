// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/**
 * @title GasPriceFeesHook
 * @author Cyfrin Audit Course
 * @notice A Uniswap V4 hook that implements dynamic swap fees based on network gas prices
 * @dev This hook adjusts LP fees inversely to gas prices:
 *      - High gas prices (>110% of moving average) result in lower fees to incentivize trading
 *      - Low gas prices (<90% of moving average) result in higher fees to maximize revenue
 *      - Normal gas prices (90-110% range) result in base fees
 *      The moving average is calculated across all pools using this hook (global state)
 */
contract GasPriceFeesHook is BaseHook {
    using LPFeeLibrary for uint24;

    /*//////////////////////////////////////////////////////////////
                            STATE VARIABLES
    //////////////////////////////////////////////////////////////*/

    /// @notice The moving average gas price tracked across all transactions
    /// @dev GLOBAL state variable shared across all pools using this hook
    /// @dev Uses uint128 to store gas price in wei
    uint128 public movingAverageGasPrice;

    /// @notice The number of times the moving average has been updated
    /// @dev GLOBAL state variable shared across all pools using this hook
    /// @dev Used as the denominator in the moving average calculation:
    ///      newAvg = (oldAvg * count + currentPrice) / (count + 1)
    uint104 public movingAverageGasPriceCount;

    /// @notice The base swap fee percentage charged under normal gas conditions
    /// @dev Represented in hundredths of a basis point (5000 = 0.5%)
    /// @dev This fee is halved during high gas prices and doubled during low gas prices
    uint24 public constant BASE_FEE = 5000; // 0.5%

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    /// @notice Thrown when attempting to initialize a pool without dynamic fee flag
    /// @dev Pools must have the dynamic fee flag enabled to use this hook
    error MustUseDynamicFee();

    /*//////////////////////////////////////////////////////////////
                            CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /// @notice Initializes the GasPriceFeesHook contract
    /// @dev Calls BaseHook constructor and initializes the moving average with current gas price
    /// @param _poolManager The Uniswap V4 PoolManager contract address
    constructor(IPoolManager _poolManager) BaseHook(_poolManager) {
        _updateMovingAverage();
    }

    /*//////////////////////////////////////////////////////////////
                             HOOK FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Returns the hook permissions for this contract
    /// @dev Required override function for BaseHook to let the PoolManager know which hooks are implemented
    /// @dev This hook enables: beforeInitialize, beforeSwap, and afterSwap
    /// @return Hooks.Permissions struct indicating which hook functions are implemented
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterAddLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice Hook called before a pool is initialized
    /// @dev Validates that the pool has the dynamic fee flag enabled
    /// @dev Reverts with MustUseDynamicFee if the pool doesn't support dynamic fees
    /// @param key The pool key containing pool parameters
    /// @return bytes4 The function selector to confirm successful execution
    function _beforeInitialize(address, PoolKey calldata key, uint160) internal pure override returns (bytes4) {
        // Ensure that no pool can be initialized with this hook attached that did not identify itself as a pool with dynamic fees
        if (!key.fee.isDynamicFee()) revert MustUseDynamicFee();
        return this.beforeInitialize.selector;
    }

    /// @notice Hook called before a swap is executed
    /// @dev Calculates and applies dynamic swap fee based on current gas price relative to moving average
    /// @dev Returns the fee with OVERRIDE_FEE_FLAG to override the pool's static fee
    /// @param key The pool key identifying the pool
    /// @return bytes4 The function selector to confirm successful execution
    /// @return BeforeSwapDelta The delta to apply before the swap (zero in this implementation)
    /// @return uint24 The dynamic fee with override flag set
    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        view
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        uint24 fee = _getFee();
        // If we wanted to generally update LP fee for a longer-term than per-swap
        // poolManager.updateDynamicLPFee(key, fee);
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @notice Hook called after a swap is executed
    /// @dev Updates the moving average gas price with the current transaction's gas price
    /// @dev This ensures the gas price tracking stays current for future fee calculations
    /// @return bytes4 The function selector to confirm successful execution
    /// @return int128 The hook fee to charge (zero in this implementation)
    function _afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        _updateMovingAverage();
        return (this.afterSwap.selector, 0);
    }

    /*//////////////////////////////////////////////////////////////
                            HELPER FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Updates the moving average gas price with the current transaction's gas price
     * @dev Implements the moving average formula:
     *      newAvg = ((oldAvg * count) + currentGasPrice) / (count + 1)
     * @dev IMPORTANT: This function should ideally be called in every hook to preserve accuracy.
     *      Currently only called in constructor and afterSwap, but for maximum precision it should
     *      be called in all enabled hooks (beforeInitialize, beforeSwap, afterSwap, etc.)
     * @dev Updates both movingAverageGasPrice and increments movingAverageGasPriceCount
     * @dev Gas price is stored as uint128 but tx.gasprice is uint256, so casting is safe for realistic gas prices
     */
    function _updateMovingAverage() internal {
        uint128 gasPrice = uint128(tx.gasprice);

        // New Average = ((Old Average * # of Txns Tracked) + Current Gas Price) / (# of Txns Tracked + 1)
        movingAverageGasPrice =
            ((movingAverageGasPrice * movingAverageGasPriceCount) + gasPrice) / (movingAverageGasPriceCount + 1);

        movingAverageGasPriceCount++;
    }

    /**
     * @notice Calculates the dynamic swap fee based on current gas price relative to the moving average
     * @dev Implements an inverse fee mechanism to balance incentives:
     *      1. High gas price (>110% of average) → LOWER fees (BASE_FEE / 2 = 0.25%)
     *         - Incentivizes trading when network is congested by reducing costs
     *         - Helps maintain liquidity during high-gas periods
     *      2. Low gas price (<90% of average) → HIGHER fees (BASE_FEE * 2 = 1.0%)
     *         - Increases protocol revenue when network is cheap to use
     *         - Capitalizes on favorable conditions for users
     *      3. Normal gas price (90-110% range) → Normal fees (BASE_FEE = 0.5%)
     *         - Standard fee during typical network conditions
     * @dev Uses integer math with multipliers to avoid floating point:
     *      - 11/10 represents 110% (1.1x)
     *      - 9/10 represents 90% (0.9x)
     * @return uint24 The calculated fee in hundredths of a basis point
     */
    function _getFee() internal view returns (uint24) {
        uint128 gasPrice = uint128(tx.gasprice);

        // if gasPrice > movingAverageGasPrice * 1.1, then half the fees
        if (gasPrice > (movingAverageGasPrice * 11) / 10) {
            return BASE_FEE / 2;
        }

        // if gasPrice < movingAverageGasPrice * 0.9, then double the fees
        if (gasPrice < (movingAverageGasPrice * 9) / 10) {
            return BASE_FEE * 2;
        }

        return BASE_FEE;
    }
}
