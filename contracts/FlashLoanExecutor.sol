// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
 * AEGIS-2 / Phase 2 — FlashLoanExecutor
 * -------------------------------------
 * Atomic arbitrage executor on Polygon PoS (May 2026).
 *
 * Flow per call:
 *   1. requestArbitrage(p)             [onlyOwner]
 *   2. Balancer V2 Vault.flashLoan()   -> receiveFlashLoan(this)
 *   3. Uniswap V4 PoolManager.unlock() -> unlockCallback(this)  [Leg A swap]
 *   4. QuickSwap V2 Router.swapExactTokensForTokens(...)         [Leg B swap]
 *   5. Profit guard, then repay Balancer; revert atomically on shortfall.
 *
 * Security invariants:
 *   - onlyOwner gates the entrypoint.
 *   - _isInitiating prevents an attacker from spoofing receiveFlashLoan() by
 *     calling vault.flashLoan(recipient = thisContract, ...) themselves with
 *     malicious userData. The flag is only true between requestArbitrage and
 *     vault.flashLoan, so any unsolicited callback reverts.
 *   - unlockCallback NEVER uses delegatecall. Swap parameters are decoded
 *     statically into typed memory structs and passed to PoolManager.swap
 *     directly. Flash-accounting deltas are settled via sync/settle/take.
 *   - QuickSwap V2 leg uses fresh approve(amount) -> swap -> approve(0) so no
 *     dangling allowance survives the call.
 *   - Profit guard requires final loaned-token balance >=
 *     principal + premium + amountOutMin; otherwise revert deletes the trade.
 */

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

// -------------------------------------------------------------------------
// Minimal external interfaces
// -------------------------------------------------------------------------

interface IBalancerVault {
    function flashLoan(
        address recipient,
        address[] memory tokens,
        uint256[] memory amounts,
        bytes memory userData
    ) external;
}

interface IFlashLoanRecipient {
    function receiveFlashLoan(
        IERC20[] memory tokens,
        uint256[] memory amounts,
        uint256[] memory feeAmounts,
        bytes memory userData
    ) external;
}

interface IUniswapV2Router {
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
}

interface IUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

// -------------------------------------------------------------------------
// Uniswap V4 minimal types (kept local so the file compiles standalone)
// -------------------------------------------------------------------------

type Currency is address;

struct PoolKey {
    Currency currency0;
    Currency currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

type BalanceDelta is int256;

library BalanceDeltaLib {
    function amount0(BalanceDelta bd) internal pure returns (int128) {
        return int128(BalanceDelta.unwrap(bd) >> 128);
    }

    function amount1(BalanceDelta bd) internal pure returns (int128) {
        return int128(int256(BalanceDelta.unwrap(bd)));
    }
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);

    function swap(
        PoolKey memory key,
        SwapParams memory params,
        bytes calldata hookData
    ) external returns (BalanceDelta);

    function sync(Currency currency) external;

    function settle() external payable returns (uint256 paid);

    function take(Currency currency, address to, uint256 amount) external;
}

// -------------------------------------------------------------------------
// FlashLoanExecutor
// -------------------------------------------------------------------------

contract FlashLoanExecutor is Ownable, IFlashLoanRecipient, IUnlockCallback {
    using SafeERC20 for IERC20;
    using BalanceDeltaLib for BalanceDelta;

    // Polygon PoS infrastructure (May 2026) — declared as constants for gas.
    address public constant BALANCER_VAULT      = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    address public constant UNI_V4_POOL_MANAGER = 0x67366782805870060151383F4BbFF9daB53e5cD6;
    address public constant QUICKSWAP_V2_ROUTER = 0xa5E0829CaCEd8fFDD4De3c43696c57F7D7A678ff;
    address public constant WPOL                = 0x0d500B1d8E8eF31E21C99d1Db9A6444d3ADf1270;
    address public constant USDC                = 0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359;

    /// @dev True only between requestArbitrage entry and Balancer callback exit.
    bool private _isInitiating;

    struct ArbParams {
        address flashToken;     // Token to borrow from Balancer (e.g. USDC).
        uint256 flashAmount;    // Principal to borrow.
        bytes   uniV4Payload;   // ABI-encoded (PoolKey, SwapParams, bytes hookData).
        bytes   payloadB;       // ABI-encoded (address tokenIn, address[] path, uint256 minOutB, uint256 deadline).
        uint256 amountOutMin;   // Profit floor over (principal + premium).
    }

    error NotInitiator();
    error UnauthorizedCallback();
    error InsufficientProfit(uint256 expected, uint256 actual);
    error LegBNoInput();

    event ArbitrageExecuted(address indexed token, uint256 principal, uint256 profit);

    constructor(address initialOwner) Ownable(initialOwner) {}

    // ---------------------------------------------------------------------
    // Entrypoint
    // ---------------------------------------------------------------------

    /// @notice Initiates the atomic arbitrage. Reverts if no profit.
    /// @dev Sets the initiator window; resets it after the Vault returns.
    function requestArbitrage(ArbParams calldata p) external onlyOwner {
        _isInitiating = true;

        address[] memory tokens  = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        tokens[0]  = p.flashToken;
        amounts[0] = p.flashAmount;

        IBalancerVault(BALANCER_VAULT).flashLoan(
            address(this),
            tokens,
            amounts,
            abi.encode(p)
        );

        // If flashLoan reverted, the whole tx rolls back including this slot.
        _isInitiating = false;
    }

    // ---------------------------------------------------------------------
    // Balancer callback
    // ---------------------------------------------------------------------

    /// @inheritdoc IFlashLoanRecipient
    function receiveFlashLoan(
        IERC20[] memory tokens,
        uint256[] memory amounts,
        uint256[] memory feeAmounts,
        bytes memory userData
    ) external override {
        // Two independent gates:
        //   (a) caller is the canonical Vault address;
        //   (b) we are the originator of *this specific* flash loan call.
        // Either one alone is insufficient: an attacker can call
        // vault.flashLoan(recipient = thisContract) and would otherwise reach
        // this function with msg.sender == BALANCER_VAULT.
        if (msg.sender != BALANCER_VAULT) revert UnauthorizedCallback();
        if (!_isInitiating)               revert NotInitiator();

        ArbParams memory p = abi.decode(userData, (ArbParams));
        IERC20 token       = tokens[0];
        uint256 principal  = amounts[0];
        uint256 premium    = feeAmounts[0]; // Balancer V2 = 0; kept for compat.

        // ---- Leg A: Uniswap V4 ----
        // unlock() reenters this contract via unlockCallback, which performs
        // the actual swap and settles deltas atomically.
        IPoolManager(UNI_V4_POOL_MANAGER).unlock(p.uniV4Payload);

        // ---- Leg B: QuickSwap V2 ----
        _executeLegB(p.payloadB);

        // ---- Profit guard ----
        uint256 owed     = principal + premium;
        uint256 finalBal = token.balanceOf(address(this));
        uint256 mustHave = owed + p.amountOutMin;
        if (finalBal < mustHave) revert InsufficientProfit(mustHave, finalBal);

        // Repay the Vault. Vault pulls via transfer-based accounting in V2.
        token.safeTransfer(BALANCER_VAULT, owed);

        emit ArbitrageExecuted(address(token), principal, finalBal - owed);
    }

    // ---------------------------------------------------------------------
    // Uniswap V4 callback — static decode, no delegatecall
    // ---------------------------------------------------------------------

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != UNI_V4_POOL_MANAGER) revert UnauthorizedCallback();

        // Static, typed decode. The payload's shape is fixed at build time by
        // the Python trigger; arbitrary calldata cannot be forwarded.
        (PoolKey memory key, SwapParams memory params, bytes memory hookData) =
            abi.decode(data, (PoolKey, SwapParams, bytes));

        IPoolManager pm = IPoolManager(UNI_V4_POOL_MANAGER);

        BalanceDelta delta = pm.swap(key, params, hookData);

        // Settle each currency leg according to the sign of its delta.
        _settleOrTake(pm, key.currency0, delta.amount0());
        _settleOrTake(pm, key.currency1, delta.amount1());

        return "";
    }

    /// @dev Negative delta => we owe the pool; positive => pool owes us.
    function _settleOrTake(
        IPoolManager pm,
        Currency currency,
        int128 amount
    ) private {
        if (amount < 0) {
            uint256 owed = uint256(uint128(-amount));
            address token = Currency.unwrap(currency);
            pm.sync(currency);
            IERC20(token).safeTransfer(UNI_V4_POOL_MANAGER, owed);
            pm.settle();
        } else if (amount > 0) {
            pm.take(currency, address(this), uint256(uint128(amount)));
        }
    }

    // ---------------------------------------------------------------------
    // QuickSwap V2 leg
    // ---------------------------------------------------------------------

    function _executeLegB(bytes memory payloadB) private {
        (address tokenIn, address[] memory path, uint256 amountOutMinB, uint256 deadline) =
            abi.decode(payloadB, (address, address[], uint256, uint256));

        uint256 amountIn = IERC20(tokenIn).balanceOf(address(this));
        if (amountIn == 0) revert LegBNoInput();

        // Fresh, exact-balance approval. forceApprove handles non-standard
        // ERC20s (e.g. USDT) that require allowance to be 0 before resetting.
        IERC20(tokenIn).forceApprove(QUICKSWAP_V2_ROUTER, amountIn);

        IUniswapV2Router(QUICKSWAP_V2_ROUTER).swapExactTokensForTokens(
            amountIn,
            amountOutMinB,
            path,
            address(this),
            deadline
        );

        // Drop any residual allowance.
        IERC20(tokenIn).forceApprove(QUICKSWAP_V2_ROUTER, 0);
    }

    // ---------------------------------------------------------------------
    // Owner rescue (atomic flow leaves no residue, but recoverable in edge cases)
    // ---------------------------------------------------------------------

    function rescue(address token, address to, uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(to, amount);
    }
}
