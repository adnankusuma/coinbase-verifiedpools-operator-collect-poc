// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {UniversalRouter} from "universal-router/contracts/UniversalRouter.sol";
import {VerifiedPoolsPositionManager} from "../verified/routers/VerifiedPoolsPositionManager.sol";

/// @dev Approved-operator contract with a locker-style msgSender (returns its caller).
contract OperatorContract {
    address internal _locker;

    function msgSender() external view returns (address) {
        return _locker;
    }

    function modify(VerifiedPoolsPositionManager pm, bytes calldata unlockData) external payable {
        _locker = msg.sender;
        pm.modifyLiquidities{value: msg.value}(unlockData, block.timestamp + 1 days);
        _locker = address(0);
    }

    function modifyWithoutUnlock(
        VerifiedPoolsPositionManager pm,
        bytes calldata actions,
        bytes[] calldata params
    ) external payable {
        _locker = msg.sender;
        pm.modifyLiquiditiesWithoutUnlock{value: msg.value}(actions, params);
        _locker = address(0);
    }

    function approveToken(IERC20 token, address spender) external {
        token.approve(spender, type(uint256).max);
    }

    function multicallModify(VerifiedPoolsPositionManager pm, bytes calldata unlockData) external payable {
        _locker = msg.sender;
        bytes[] memory data = new bytes[](1);
        data[0] = abi.encodeWithSelector(pm.modifyLiquidities.selector, unlockData, block.timestamp + 1 days);
        pm.multicall{value: msg.value}(data);
        _locker = address(0);
    }
}

/// @dev Approved-operator contract WITHOUT a msgSender function.
contract NoMsgSenderOperator {
    function modify(VerifiedPoolsPositionManager pm, bytes calldata unlockData) external payable {
        pm.modifyLiquidities{value: msg.value}(unlockData, block.timestamp + 1 days);
    }
}

/// @dev Aggregator wrapping UniversalRouter, locker-style msgSender.
contract Aggregator {
    address internal _locker;

    function msgSender() external view returns (address) {
        return _locker;
    }

    function executeUR(UniversalRouter ur, bytes calldata commands, bytes[] calldata inputs) external payable {
        _locker = msg.sender;
        ur.execute{value: msg.value}(commands, inputs, block.timestamp + 1 days);
        _locker = address(0);
    }

    /// @dev Executes a UR swap funded by this contract and forwards tokenOut proceeds to the caller.
    function executeURSwapForward(
        UniversalRouter ur,
        bytes calldata commands,
        bytes[] calldata inputs,
        IERC20 tokenOut
    ) external payable {
        uint256 before = tokenOut.balanceOf(address(this));
        _locker = msg.sender;
        ur.execute{value: msg.value}(commands, inputs, block.timestamp + 1 days);
        _locker = address(0);
        uint256 gained = tokenOut.balanceOf(address(this)) - before;
        if (gained > 0) tokenOut.transfer(msg.sender, gained);
    }

    function approvePermit2(IERC20 token, IAllowanceTransfer permit2, address spender) external {
        token.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token), spender, type(uint160).max, type(uint48).max);
    }

    function approveToken(IERC20 token, address spender) external {
        token.approve(spender, type(uint256).max);
    }

    function executeDonate(DonateRouter dr, PoolKey calldata key, uint256 amount0, uint256 amount1) external {
        _locker = msg.sender;
        dr.donate(key, amount0, amount1);
        _locker = address(0);
    }
}

/// @dev Aggregator WITHOUT a msgSender function.
contract NoMsgSenderAggregator {
    function executeUR(UniversalRouter ur, bytes calldata commands, bytes[] calldata inputs) external payable {
        ur.execute{value: msg.value}(commands, inputs, block.timestamp + 1 days);
    }

    function executeURSwapForward(
        UniversalRouter ur,
        bytes calldata commands,
        bytes[] calldata inputs,
        IERC20 tokenOut
    ) external payable {
        uint256 before = tokenOut.balanceOf(address(this));
        ur.execute{value: msg.value}(commands, inputs, block.timestamp + 1 days);
        uint256 gained = tokenOut.balanceOf(address(this)) - before;
        if (gained > 0) tokenOut.transfer(msg.sender, gained);
    }

    function approvePermit2(IERC20 token, IAllowanceTransfer permit2, address spender) external {
        token.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token), spender, type(uint160).max, type(uint48).max);
    }
}

/// @dev Donate router: calls PoolManager.donate inside its own unlock, settles from the donor.
contract DonateRouter is IUnlockCallback {
    using CurrencyLibrary for Currency;

    IPoolManager public immutable poolManager;
    address internal _locker;

    constructor(IPoolManager pm_) {
        poolManager = pm_;
    }

    function msgSender() external view returns (address) {
        return _locker;
    }

    function donate(PoolKey calldata key, uint256 amount0, uint256 amount1) external {
        _locker = msg.sender;
        poolManager.unlock(abi.encode(key, amount0, amount1, msg.sender));
        _locker = address(0);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "only pm");
        (PoolKey memory key, uint256 amount0, uint256 amount1, address donor) =
            abi.decode(data, (PoolKey, uint256, uint256, address));
        poolManager.donate(key, amount0, amount1, bytes(""));
        _settle(key.currency0, donor, amount0);
        _settle(key.currency1, donor, amount1);
        return bytes("");
    }

    function _settle(Currency currency, address donor, uint256 amount) internal {
        if (amount == 0) return;
        poolManager.sync(currency);
        IERC20(Currency.unwrap(currency)).transferFrom(donor, address(poolManager), amount);
        poolManager.settle();
    }
}

/// @dev Attacker router calling PoolManager directly with a spoofed msgSender.
contract AttackerRouter is IUnlockCallback {
    IPoolManager public immutable poolManager;
    address public spoofed;

    constructor(IPoolManager pm_) {
        poolManager = pm_;
    }

    function setSpoofed(address s) external {
        spoofed = s;
    }

    function msgSender() external view returns (address) {
        return spoofed;
    }

    function swap(PoolKey calldata key, bool zeroForOne, int256 amountSpecified) external {
        poolManager.unlock(abi.encode(uint8(0), key, zeroForOne, amountSpecified, msg.sender));
    }

    function modify(
        PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        int256 liquidityDelta,
        bytes32 salt
    ) external {
        poolManager.unlock(abi.encode(uint8(1), key, tickLower, tickUpper, liquidityDelta, salt, msg.sender));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "only pm");
        uint8 kind = abi.decode(data, (uint8));
        if (kind == 0) {
            (, PoolKey memory key, bool zeroForOne, int256 amountSpecified, address caller) =
                abi.decode(data, (uint8, PoolKey, bool, int256, address));
            BalanceDelta delta = poolManager.swap(
                key,
                SwapParams({
                    zeroForOne: zeroForOne,
                    amountSpecified: amountSpecified,
                    sqrtPriceLimitX96: zeroForOne ? 4295128740 : 1461446703485210103287273052203988822378723970341
                }),
                bytes("")
            );
            _settleTake(key.currency0, delta.amount0(), caller);
            _settleTake(key.currency1, delta.amount1(), caller);
        } else {
            (, PoolKey memory key, int24 tickLower, int24 tickUpper, int256 liquidityDelta, bytes32 salt, address caller) =
                abi.decode(data, (uint8, PoolKey, int24, int24, int256, bytes32, address));
            (BalanceDelta delta,) = poolManager.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: liquidityDelta,
                    salt: salt
                }),
                bytes("")
            );
            _settleTake(key.currency0, delta.amount0(), caller);
            _settleTake(key.currency1, delta.amount1(), caller);
        }
        return bytes("");
    }

    function _settleTake(Currency currency, int128 amount, address caller) internal {
        if (amount < 0) {
            poolManager.sync(currency);
            IERC20(Currency.unwrap(currency)).transferFrom(caller, address(poolManager), uint256(uint128(-amount)));
            poolManager.settle();
        } else if (amount > 0) {
            poolManager.take(currency, caller, uint256(uint128(amount)));
        }
    }
}

/// @dev Smart wallet that owns positions directly (contract LP).
contract SmartWallet {
    function modify(VerifiedPoolsPositionManager pm, bytes calldata unlockData) external payable {
        pm.modifyLiquidities{value: msg.value}(unlockData, block.timestamp + 1 days);
    }

    function approvePermit2(IERC20 token, IAllowanceTransfer permit2, address spender) external {
        token.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token), spender, type(uint160).max, type(uint48).max);
    }

    function approvePM(VerifiedPoolsPositionManager pm, address spender, uint256 tokenId) external {
        pm.approve(spender, tokenId);
    }
}
