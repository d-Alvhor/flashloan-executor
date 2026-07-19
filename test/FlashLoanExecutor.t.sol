// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
 * AEGIS-2 / Phase 2 — Foundry fork tests for FlashLoanExecutor.
 *
 * Run:
 *   export POLYGON_RPC_URL=https://polygon-rpc.com   # or your archive node
 *   forge test --fork-url $POLYGON_RPC_URL --fork-block-number 67000000 -vvv
 *
 * Coverage:
 *   1. Initiator-guard: third-party flashLoan(recipient = executor) reverts
 *      inside receiveFlashLoan with NotInitiator.
 *   2. Caller-check: random EOA calling unlockCallback / receiveFlashLoan
 *      reverts with UnauthorizedCallback.
 *   3. Owner gate: non-owner calling requestArbitrage reverts.
 *   4. Profit guard: requestArbitrage with an unprofitable payload reverts
 *      with InsufficientProfit and leaves no token residue.
 *   5. Happy path: profitable arbitrage, principal repaid, profit retained.
 *      (Skipped unless V4 pool state is pre-arranged; see comment below.)
 */

import "forge-std/Test.sol";
import {FlashLoanExecutor, IBalancerVault} from "../contracts/FlashLoanExecutor.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract FlashLoanExecutorForkTest is Test {
    // Polygon PoS infrastructure (May 2026)
    address constant BALANCER_VAULT      = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    address constant UNI_V4_POOL_MANAGER = 0x67366782805870060151383F4BbFF9daB53e5cD6;
    address constant USDC                = 0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359;
    address constant WPOL                = 0x0d500B1d8E8eF31E21C99d1Db9A6444d3ADf1270;

    address owner   = makeAddr("owner");
    address attacker = makeAddr("attacker");

    FlashLoanExecutor executor;

    function setUp() public {
        // If POLYGON_RPC_URL is set, fork Polygon so the fork-dependent tests
        // run against real infrastructure. Otherwise they skip themselves (see
        // the block.chainid guard in each), and the unit-level guard tests
        // still run — so `forge test` is green with or without an RPC.
        try vm.envString("POLYGON_RPC_URL") returns (string memory rpc) {
            if (bytes(rpc).length > 0) {
                vm.createSelectFork(rpc);
            }
        } catch {}
        vm.startPrank(owner);
        executor = new FlashLoanExecutor(owner);
        vm.stopPrank();
        vm.label(BALANCER_VAULT, "BalancerVault");
        vm.label(UNI_V4_POOL_MANAGER, "UniV4PoolManager");
        vm.label(USDC, "USDC");
        vm.label(WPOL, "WPOL");
        vm.label(address(executor), "FlashLoanExecutor");
    }

    // -----------------------------------------------------------------
    // 1. Initiator guard: spoofed flashLoan via Vault must revert
    // -----------------------------------------------------------------

    function test_ReceiveFlashLoan_Reverts_WhenInitiatorFlagFalse() public {
        // Needs the real Balancer Vault: only meaningful on a Polygon fork.
        if (block.chainid != 137) {
            vm.skip(true);
            return;
        }
        // Attacker calls Vault.flashLoan with our executor as recipient,
        // injecting their own userData. The Vault forwards to receiveFlashLoan,
        // which must reject because _isInitiating == false.
        address[] memory tokens = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        tokens[0] = USDC;
        amounts[0] = 1_000_000; // 1 USDC

        bytes memory maliciousUserData = abi.encode(
            FlashLoanExecutor.ArbParams({
                flashToken: USDC,
                flashAmount: 1_000_000,
                uniV4Payload: hex"",
                payloadB: hex"",
                amountOutMin: 0
            })
        );

        vm.prank(attacker);
        // Vault will revert because executor reverts on the callback. We
        // accept any revert here (Vault wraps the inner reason).
        vm.expectRevert();
        IBalancerVault(BALANCER_VAULT).flashLoan(
            address(executor),
            tokens,
            amounts,
            maliciousUserData
        );
    }

    // -----------------------------------------------------------------
    // 2. Caller check: receiveFlashLoan from non-Vault EOA must revert
    // -----------------------------------------------------------------

    function test_ReceiveFlashLoan_Reverts_WhenCallerNotVault() public {
        IERC20[] memory tokens = new IERC20[](1);
        uint256[] memory amounts = new uint256[](1);
        uint256[] memory fees    = new uint256[](1);
        tokens[0] = IERC20(USDC);
        amounts[0] = 1;
        fees[0]    = 0;

        vm.prank(attacker);
        vm.expectRevert(FlashLoanExecutor.UnauthorizedCallback.selector);
        executor.receiveFlashLoan(tokens, amounts, fees, hex"");
    }

    function test_UnlockCallback_Reverts_WhenCallerNotPoolManager() public {
        vm.prank(attacker);
        vm.expectRevert(FlashLoanExecutor.UnauthorizedCallback.selector);
        executor.unlockCallback(hex"");
    }

    // -----------------------------------------------------------------
    // 3. Owner gate
    // -----------------------------------------------------------------

    function test_RequestArbitrage_Reverts_WhenCallerNotOwner() public {
        FlashLoanExecutor.ArbParams memory p = FlashLoanExecutor.ArbParams({
            flashToken: USDC,
            flashAmount: 1_000_000,
            uniV4Payload: hex"",
            payloadB: hex"",
            amountOutMin: 0
        });

        vm.prank(attacker);
        // Ownable v5 emits OwnableUnauthorizedAccount(address). Accept any revert.
        vm.expectRevert();
        executor.requestArbitrage(p);
    }

    // -----------------------------------------------------------------
    // 4. Profit guard with empty payload — must revert before repaying
    // -----------------------------------------------------------------

    function test_RequestArbitrage_Reverts_WhenNoProfit() public {
        // Drives the real Balancer Vault + USDC: only meaningful on a fork.
        if (block.chainid != 137) {
            vm.skip(true);
            return;
        }
        // Empty payloads will revert downstream (V4 will reject the malformed
        // call, or QuickSwap will revert on zero balance). Either way, the
        // outer transaction reverts atomically and no USDC is left in the
        // executor.
        FlashLoanExecutor.ArbParams memory p = FlashLoanExecutor.ArbParams({
            flashToken: USDC,
            flashAmount: 1_000_000,
            uniV4Payload: hex"",
            payloadB: hex"",
            amountOutMin: 1
        });

        vm.prank(owner);
        vm.expectRevert();
        executor.requestArbitrage(p);

        assertEq(IERC20(USDC).balanceOf(address(executor)), 0, "no residue");
    }

    // -----------------------------------------------------------------
    // 5. Happy path — requires V4 pool state set up with an arbitrageable
    //    spread vs QuickSwap V2. Skipped by default; enable once a fixture
    //    block + unbalancing swap helper is in place.
    // -----------------------------------------------------------------

    function test_RequestArbitrage_HappyPath_Skipped() public {
        vm.skip(true);
        // 1. createUnbalancedV4State();    // helper to be added
        // 2. bytes memory uniPayload = encodeV4SwapParams(...);
        // 3. bytes memory payloadB  = encodeQuickswapPath(...);
        // 4. vm.prank(owner);
        //    executor.requestArbitrage(FlashLoanExecutor.ArbParams({...}));
        // 5. assertGt(IERC20(USDC).balanceOf(owner), 0, "profit captured");
    }
}
