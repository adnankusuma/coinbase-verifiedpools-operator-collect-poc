// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Topic62Base} from "./Topic62Base.sol";
import {console2} from "forge-std/Test.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {IV4Router} from "v4-periphery/src/interfaces/IV4Router.sol";
import {IV4Quoter} from "v4-periphery/src/interfaces/IV4Quoter.sol";
import {Commands} from "universal-router/contracts/libraries/Commands.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IHookPolicy} from "../src/verified/interfaces/IHookPolicy.sol";

/// @title Topic 62 directed truth-table cells (vulnerable hook, live topology).
contract OperatorCollectTest is Topic62Base {
    using PoolIdLibrary for PoolKey;

    address constant MSG_SENDER_SENTINEL = address(1);

    // ---------- external wrappers for expectRevert ----------
    function extDirectPm(address caller, bytes memory actions, bytes[] memory params) external {
        _directPm(caller, actions, params);
    }

    function extUrPmCall(address caller, uint8 routerSel, bytes memory actions, bytes[] memory params) external {
        _urPmCall(caller, routerSel == 0 ? routerLive : routerCB, actions, params);
    }

    function extSwapAs(address user, uint8 routerSel, uint128 amountIn) external {
        _swapAs(user, routerSel == 0 ? routerLive : routerCB, amountIn);
    }

    function extOperatorModify(address caller, bytes memory unlockData) external {
        vm.prank(caller);
        operatorC.modify(pm, unlockData);
    }

    function extOperatorNoMsgModify(address caller, bytes memory unlockData) external {
        vm.prank(caller);
        operatorNoMsg.modify(pm, unlockData);
    }

    function extAggPmCall(address caller, bytes memory actions, bytes[] memory params) external {
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_POSITION_MANAGER_CALL));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _pmCallData(actions, params);
        vm.prank(caller);
        aggregator.executeUR(routerCB, commands, inputs);
    }

    function extAggNoMsgPmCall(address caller, bytes memory actions, bytes[] memory params) external {
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_POSITION_MANAGER_CALL));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _pmCallData(actions, params);
        vm.prank(caller);
        aggregatorNoMsg.executeUR(routerCB, commands, inputs);
    }

    function _swapCommands(uint128 amountIn) internal view returns (bytes memory, bytes[] memory) {
        (bytes memory actions, bytes[] memory params) = _swapParams(amountIn);
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        return (commands, inputs);
    }

    // ---------- policy probes (truth-table anchors) ----------
    function test_PolicyProbes() public {
        assertFalse(basicPolicy.verify(address(routerLive), ""));
        assertFalse(basicPolicy.verify(address(routerCB), ""));
        assertFalse(basicPolicy.verify(address(pm), ""));
        assertFalse(basicPolicy.verify(address(hook), ""));
        assertFalse(basicPolicy.verify(address(quoter), ""));
        assertFalse(basicPolicy.verify(address(aggregator), ""));
        assertFalse(basicPolicy.verify(address(operatorNoMsg), ""));
        assertTrue(basicPolicy.verify(address(attestedAgg), ""));
        assertTrue(basicPolicy.verify(address(attestedAggNoMsg), ""));
        assertTrue(basicPolicy.verify(address(operatorC), ""));
        assertTrue(basicPolicy.verify(address(wallet), ""));
        assertTrue(basicPolicy.verify(lp, ""));
        assertFalse(basicPolicy.verify(unverified, ""));
        assertTrue(removePolicy.verify(address(routerLive), ""));
        assertTrue(removePolicy.verify(address(routerCB), ""));
        assertTrue(removePolicy.verify(address(pm), ""));
        assertTrue(removePolicy.verify(address(hook), ""));
        assertTrue(removePolicy.verify(address(aggregator), ""));
        assertTrue(removePolicy.verify(address(operatorNoMsg), ""));
        assertTrue(removePolicy.verify(address(0), ""));
        sanctions.setSanctioned(lp, true);
        assertFalse(removePolicy.verify(lp, ""));
        assertFalse(basicPolicy.verify(lp, ""));
        _logCell("PROBES", "basic contracts false except attested; remove contracts true", 1, 0);
    }

    // ---------- SWAP cells (BasicPolicy) ----------
    function test_R1_directCollectSanctionedReverts() public {
        sanctions.setSanctioned(lp, true);
        (bytes memory actions, bytes[] memory params) = _collectActions(tokenId, lp);
        vm.expectRevert();
        this.extDirectPm(lp, actions, params);
        _logCell("R1", "REVERT direct collect sanctioned", 0, 0);
    }

    function test_R2LIVE_routerLiveCollectMissesCoinbasePosition() public {
        sanctions.setSanctioned(lp, true);
        vm.prank(lp);
        pm.approve(address(routerLive), tokenId);
        (bytes memory actions, bytes[] memory params) = _collectFromDeltasActions(tokenId, lp);
        vm.expectRevert();
        this.extUrPmCall(lp, 0, actions, params);
        assertEq(pm.getPositionLiquidity(tokenId), uint128(LIQUIDITY));
        _logCell("R2LIVE-a", "REVERT live UR nested collect: call targets canonical PM, NotApproved", 0, 0);

        // tokenId collision: canonical PM position #1 is accomplice's plain-pool position.
        vm.prank(accomplice);
        canonicalPm.approve(address(routerLive), canonicalTokenId);
        bytes memory cActions = abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY_FROM_DELTAS), uint8(Actions.TAKE_PAIR));
        bytes[] memory cParams = new bytes[](2);
        cParams[0] = abi.encode(canonicalTokenId, type(uint256).max, type(uint256).max, bytes(""));
        cParams[1] = abi.encode(plainKey.currency0, plainKey.currency1, accomplice);
        uint256 accBefore = token0.balanceOf(accomplice);
        uint256 lpBefore = token0.balanceOf(lp);
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_POSITION_MANAGER_CALL));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encodeWithSelector(
            canonicalPm.modifyLiquidities.selector, abi.encode(cActions, cParams), block.timestamp + 1 days
        );
        vm.prank(accomplice);
        routerLive.execute(commands, inputs, block.timestamp + 1 days);
        uint256 accFees = token0.balanceOf(accomplice) - accBefore;
        assertGt(accFees, 0);
        assertEq(token0.balanceOf(lp), lpBefore);
        assertEq(pm.getPositionLiquidity(tokenId), uint128(LIQUIDITY));
        _logCell("R2LIVE-b", "PASS live UR collects CANONICAL position fees only; Coinbase position untouched", accFees, 0);
    }

    function test_R3_operatorCollectSanctioned() public {
        sanctions.setSanctioned(lp, true);
        vm.prank(lp);
        pm.approve(address(operatorC), tokenId);
        (bytes memory actions, bytes[] memory params) = _collectActions(tokenId, lp);
        uint256 before = token0.balanceOf(lp);
        vm.prank(lp);
        operatorC.modify(pm, abi.encode(actions, params));
        uint256 fees = token0.balanceOf(lp) - before;
        assertGt(fees, 0);
        assertEq(pm.getPositionLiquidity(tokenId), uint128(LIQUIDITY));
        _logCell("R3", "PASS operator-contract collect sanctioned fees t0 (LIVE route, INCREASE(0))", fees, 0);
    }

    function test_R4_operatorNoMsgCollectSanctioned() public {
        sanctions.setSanctioned(lp, true);
        vm.prank(lp);
        pm.approve(address(operatorNoMsg), tokenId);
        (bytes memory actions, bytes[] memory params) = _collectActions(tokenId, lp);
        uint256 before = token0.balanceOf(lp);
        vm.prank(lp);
        operatorNoMsg.modify(pm, abi.encode(actions, params));
        uint256 fees = token0.balanceOf(lp) - before;
        assertGt(fees, 0);
        _logCell("R4", "PASS operator(no msgSender) collect sanctioned fees t0", fees, 0);
    }

    function test_R7_deverifiedCollectPasses() public {
        _unverifyUser(lp);
        (bytes memory actions, bytes[] memory params) = _collectActions(tokenId, lp);
        uint256 before = token0.balanceOf(lp);
        _directPm(lp, actions, params);
        uint256 fees = token0.balanceOf(lp) - before;
        assertGt(fees, 0);
        _logCell("R7", "PASS de-verified clean direct collect (escape hatch)", fees, 0);
    }

    function test_P5P6P7_operatorPrincipalBlocked() public {
        sanctions.setSanctioned(lp, true);
        vm.prank(lp);
        pm.approve(address(operatorC), tokenId);
        (bytes memory dActions, bytes[] memory dParams) = _decreaseActions(tokenId, LIQUIDITY, lp);
        vm.expectRevert();
        this.extOperatorModify(lp, abi.encode(dActions, dParams));
        (bytes memory bActions, bytes[] memory bParams) = _burnActions(tokenId, lp);
        vm.expectRevert();
        this.extOperatorModify(lp, abi.encode(bActions, bParams));
        (bytes memory zActions, bytes[] memory zParams) = _decreaseActions(tokenId, 0, lp);
        vm.expectRevert();
        this.extOperatorModify(lp, abi.encode(zActions, zParams));
        assertEq(pm.getPositionLiquidity(tokenId), uint128(LIQUIDITY));
        _logCell("P5/P6/P7", "REVERT operator decrease/burn/decrease(0) (PM owner-only)", 0, 0);
    }

}
