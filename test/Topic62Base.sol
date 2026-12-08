// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {IWETH9} from "v4-periphery/src/interfaces/external/IWETH9.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {IV4Router} from "v4-periphery/src/interfaces/IV4Router.sol";
import {IV4Quoter} from "v4-periphery/src/interfaces/IV4Quoter.sol";
import {V4Quoter} from "v4-periphery/src/lens/V4Quoter.sol";
import {PositionManager as CanonicalPM} from "v4-periphery/src/PositionManager.sol";
import {Permit2} from "permit2/src/Permit2.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {UniversalRouter} from "universal-router/contracts/UniversalRouter.sol";
import {RouterParameters} from "universal-router/contracts/types/RouterParameters.sol";
import {Commands} from "universal-router/contracts/libraries/Commands.sol";
import {Attestation} from "eas-contracts/IEAS.sol";

import {VerifiedPoolsBasicHook} from "../src/verified/VerifiedPoolsBasicHook.sol";
import {VerifiedPoolsPositionManager} from "../src/verified/routers/VerifiedPoolsPositionManager.sol";
import {VerifiedPoolsPositionDescriptor} from "../src/verified/routers/VerifiedPoolsPositionDescriptor.sol";
import {BasicPolicy} from "../src/verified/policies/BasicPolicy.sol";
import {RemoveLiquidityPolicy} from "../src/verified/policies/RemoveLiquidityPolicy.sol";
import {IHookPolicy} from "../src/verified/interfaces/IHookPolicy.sol";
import {MockERC20, MockWETH9, MockSanctionsList, MockIndexer, MockEAS, HookDeployer} from "../src/mocks/Mocks.sol";
import {
    OperatorContract,
    NoMsgSenderOperator,
    Aggregator,
    NoMsgSenderAggregator,
    DonateRouter,
    AttackerRouter,
    SmartWallet
} from "../src/mocks/Intermediaries.sol";

/// @title Topic 62 base: live topology (UR -> canonical PM) + Coinbase-PM router for the VP-1 cell.
abstract contract Topic62Base is Test {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    address constant EAS_PREDEPLOY = 0x4200000000000000000000000000000000000021;

    PoolManager public poolManager;
    Permit2 public permit2;
    VerifiedPoolsPositionManager public pm;
    CanonicalPM public canonicalPm;
    UniversalRouter public routerLive; // V4_POSITION_MANAGER = canonical PM (live topology)
    UniversalRouter public routerCB; // V4_POSITION_MANAGER = Coinbase PM (Pass-2 harness topology)
    VerifiedPoolsBasicHook public hook;
    V4Quoter public quoter;
    BasicPolicy public basicPolicy;
    RemoveLiquidityPolicy public removePolicy;
    MockSanctionsList public sanctions;
    MockIndexer public indexer;
    MockEAS public eas;
    MockERC20 public token0;
    MockERC20 public token1;
    MockWETH9 public weth;
    PoolKey public key;
    PoolKey public plainKey;

    OperatorContract public operatorC;
    NoMsgSenderOperator public operatorNoMsg;
    Aggregator public aggregator;
    NoMsgSenderAggregator public aggregatorNoMsg;
    Aggregator public attestedAgg;
    NoMsgSenderAggregator public attestedAggNoMsg;
    DonateRouter public donateRouter;
    AttackerRouter public attackerRouter;
    SmartWallet public wallet;

    address public admin = makeAddr("admin");
    address public attester = makeAddr("coinbaseAttester");
    address public lp = makeAddr("lp");
    address public swapper = makeAddr("swapper");
    address public accomplice = makeAddr("accomplice");
    address public unverified = makeAddr("unverified");
    address public stranger = makeAddr("stranger");

    bytes32 VA = keccak256("VA_SCHEMA");
    bytes32 VBA = keccak256("VBA_SCHEMA");
    bytes32 VC = keccak256("VC_SCHEMA");
    bytes32 VBC = keccak256("VBC_SCHEMA");

    uint256 public tokenId;
    uint256 public canonicalTokenId;
    int24 constant TICK_LOWER = -600;
    int24 constant TICK_UPPER = 600;
    uint256 constant LIQUIDITY = 1e22;

    function _hookInitCode() internal view virtual returns (bytes memory) {
        return abi.encodePacked(
            type(VerifiedPoolsBasicHook).creationCode,
            abi.encode(
                IPoolManager(address(poolManager)),
                admin,
                admin,
                admin,
                IHookPolicy(address(basicPolicy)),
                IHookPolicy(address(removePolicy)),
                IHookPolicy(address(basicPolicy)),
                IHookPolicy(address(basicPolicy)),
                address(pm),
                address(routerLive),
                address(routerLive),
                address(quoter)
            )
        );
    }

    function setUp() public virtual {
        poolManager = new PoolManager(address(this));
        permit2 = new Permit2();
        weth = new MockWETH9();
        sanctions = new MockSanctionsList();
        indexer = new MockIndexer();

        MockEAS easImpl = new MockEAS();
        vm.etch(EAS_PREDEPLOY, address(easImpl).code);
        eas = MockEAS(EAS_PREDEPLOY);

        basicPolicy = new BasicPolicy(admin, admin, VA, VBA, VC, VBC, sanctions, indexer);
        removePolicy = new RemoveLiquidityPolicy(admin, admin, sanctions);
        vm.prank(admin);
        basicPolicy.addCountry("US");

        VerifiedPoolsPositionDescriptor descriptor = new VerifiedPoolsPositionDescriptor(poolManager);
        pm = new VerifiedPoolsPositionManager(
            poolManager,
            IAllowanceTransfer(address(permit2)),
            IHookPolicy(address(removePolicy)),
            100_000,
            descriptor,
            IWETH9(address(weth))
        );
        canonicalPm = new CanonicalPM(poolManager, IAllowanceTransfer(address(permit2)), 100_000, descriptor, IWETH9(address(weth)));

        routerLive = _newRouter(address(canonicalPm));
        routerCB = _newRouter(address(pm));
        quoter = new V4Quoter(poolManager);
        hook = VerifiedPoolsBasicHook(_deployHook());
        vm.prank(admin);
        hook.setSwapRouter(address(routerCB), true);

        operatorC = new OperatorContract();
        operatorNoMsg = new NoMsgSenderOperator();
        aggregator = new Aggregator();
        aggregatorNoMsg = new NoMsgSenderAggregator();
        attestedAgg = new Aggregator();
        attestedAggNoMsg = new NoMsgSenderAggregator();
        donateRouter = new DonateRouter(poolManager);
        attackerRouter = new AttackerRouter(poolManager);
        wallet = new SmartWallet();

        MockERC20 tA = new MockERC20("Token A", "TKA");
        MockERC20 tB = new MockERC20("Token B", "TKB");
        (token0, token1) = address(tA) < address(tB) ? (tA, tB) : (tB, tA);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        plainKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });

        vm.prank(admin);
        poolManager.initialize(key, SQRT_PRICE_1_1);
        poolManager.initialize(plainKey, SQRT_PRICE_1_1);

        _verifyUser(lp);
        _verifyUser(swapper);
        _verifyUser(accomplice);
        _verifyUser(address(attestedAgg));
        _verifyUser(address(attestedAggNoMsg));
        _verifyUser(address(wallet));
        _verifyUser(address(operatorC));

        address[5] memory funded = [lp, swapper, accomplice, unverified, stranger];
        for (uint256 i = 0; i < funded.length; i++) {
            token0.mint(funded[i], 1_000_000e18);
            token1.mint(funded[i], 1_000_000e18);
        }
        token0.mint(address(aggregator), 1_000_000e18);
        token1.mint(address(aggregator), 1_000_000e18);
        token0.mint(address(aggregatorNoMsg), 1_000_000e18);
        token1.mint(address(aggregatorNoMsg), 1_000_000e18);
        token0.mint(address(attestedAgg), 1_000_000e18);
        token1.mint(address(attestedAgg), 1_000_000e18);
        token0.mint(address(attestedAggNoMsg), 1_000_000e18);
        token1.mint(address(attestedAggNoMsg), 1_000_000e18);
        token0.mint(address(wallet), 1_000_000e18);
        token1.mint(address(wallet), 1_000_000e18);
        token0.mint(address(operatorC), 1_000_000e18);
        token1.mint(address(operatorC), 1_000_000e18);

        _approvePermit2(lp, address(pm));
        _approvePermit2(swapper, address(routerLive));
        _approvePermit2(swapper, address(routerCB));
        _approvePermit2(accomplice, address(pm));
        _approvePermit2(accomplice, address(canonicalPm));
        _approvePermit2(accomplice, address(routerLive));
        _approvePermit2(unverified, address(routerLive));
        _approvePermit2(unverified, address(pm));
        _approvePermit2(stranger, address(routerLive));
        aggregator.approvePermit2(token0, IAllowanceTransfer(address(permit2)), address(routerLive));
        aggregator.approvePermit2(token1, IAllowanceTransfer(address(permit2)), address(routerLive));
        aggregator.approvePermit2(token0, IAllowanceTransfer(address(permit2)), address(routerCB));
        aggregator.approvePermit2(token1, IAllowanceTransfer(address(permit2)), address(routerCB));
        aggregatorNoMsg.approvePermit2(token0, IAllowanceTransfer(address(permit2)), address(routerLive));
        aggregatorNoMsg.approvePermit2(token1, IAllowanceTransfer(address(permit2)), address(routerLive));
        attestedAgg.approvePermit2(token0, IAllowanceTransfer(address(permit2)), address(routerLive));
        attestedAgg.approvePermit2(token1, IAllowanceTransfer(address(permit2)), address(routerLive));
        attestedAggNoMsg.approvePermit2(token0, IAllowanceTransfer(address(permit2)), address(routerLive));
        attestedAggNoMsg.approvePermit2(token1, IAllowanceTransfer(address(permit2)), address(routerLive));
        wallet.approvePermit2(token0, IAllowanceTransfer(address(permit2)), address(pm));
        wallet.approvePermit2(token1, IAllowanceTransfer(address(permit2)), address(pm));
        operatorC.approveToken(token0, address(permit2));
        operatorC.approveToken(token1, address(permit2));
        vm.startPrank(address(operatorC));
        permit2.approve(address(token0), address(pm), type(uint160).max, type(uint48).max);
        permit2.approve(address(token1), address(pm), type(uint160).max, type(uint48).max);
        vm.stopPrank();

        _mintPosition();
        _mintCanonicalPosition();
        _swap(100e18); // accrue fees: 0.3e18 token0 to lp position
        _swapPlain(100e18); // accrue fees to canonical position
    }

    function _newRouter(address v4pm) internal returns (UniversalRouter) {
        return new UniversalRouter(
            RouterParameters({
                permit2: address(permit2),
                weth9: address(weth),
                v2Factory: address(0xBEEF),
                v3Factory: address(0xBEEF),
                pairInitCodeHash: bytes32(0),
                poolInitCodeHash: bytes32(0),
                v4PoolManager: address(poolManager),
                v3NFTPositionManager: address(0xBEEF),
                v4PositionManager: v4pm
            })
        );
    }

    function _deployHook() internal returns (address) {
        HookDeployer deployer = new HookDeployer();
        bytes memory initCode = _hookInitCode();
        uint160 required = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        bytes32 initHash = keccak256(initCode);
        for (uint256 i = 0; i < 200_000; i++) {
            bytes32 salt = bytes32(i);
            address predicted = deployer.compute(salt, initHash);
            if (uint160(predicted) & Hooks.ALL_HOOK_MASK == required) {
                return deployer.deploy(salt, initCode);
            }
        }
        revert("salt not found");
    }

    function _verifyUser(address user) internal {
        bytes32 vaUid = keccak256(abi.encode("va", user));
        bytes32 vcUid = keccak256(abi.encode("vc", user));
        eas.setAttestation(
            Attestation({
                uid: vaUid,
                schema: VA,
                time: uint64(block.timestamp),
                expirationTime: 0,
                revocationTime: 0,
                refUID: bytes32(0),
                recipient: user,
                attester: attester,
                revocable: true,
                data: ""
            })
        );
        eas.setAttestation(
            Attestation({
                uid: vcUid,
                schema: VC,
                time: uint64(block.timestamp),
                expirationTime: 0,
                revocationTime: 0,
                refUID: bytes32(0),
                recipient: user,
                attester: attester,
                revocable: true,
                data: abi.encode("US")
            })
        );
        indexer.setUid(user, VA, vaUid);
        indexer.setUid(user, VC, vcUid);
    }

    function _unverifyUser(address user) internal {
        indexer.setUid(user, VA, bytes32(0));
        indexer.setUid(user, VC, bytes32(0));
    }

    function _approvePermit2(address user, address spender) internal {
        vm.startPrank(user);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token0), spender, type(uint160).max, type(uint48).max);
        permit2.approve(address(token1), spender, type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function _amounts(uint256 liquidity) internal pure returns (uint256 amount0, uint256 amount1) {
        amount0 = SqrtPriceMath.getAmount0Delta(SQRT_PRICE_1_1, TickMath.getSqrtPriceAtTick(TICK_UPPER), uint128(liquidity), true);
        amount1 = SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(TICK_LOWER), SQRT_PRICE_1_1, uint128(liquidity), true);
    }

    function _mintPosition() internal {
        (uint256 amount0, uint256 amount1) = _amounts(LIQUIDITY);
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(key, TICK_LOWER, TICK_UPPER, LIQUIDITY, amount0 + 1, amount1 + 1, lp, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1);
        vm.prank(lp);
        pm.modifyLiquidities(abi.encode(actions, params), block.timestamp + 1 days);
        tokenId = pm.nextTokenId() - 1;
    }

    function _mintCanonicalPosition() internal {
        (uint256 amount0, uint256 amount1) = _amounts(LIQUIDITY);
        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(plainKey, TICK_LOWER, TICK_UPPER, LIQUIDITY, amount0 + 1, amount1 + 1, accomplice, bytes(""));
        params[1] = abi.encode(plainKey.currency0, plainKey.currency1);
        vm.prank(accomplice);
        canonicalPm.modifyLiquidities(abi.encode(actions, params), block.timestamp + 1 days);
        canonicalTokenId = canonicalPm.nextTokenId() - 1;
    }

    function _swapParams(uint128 amountIn) internal view returns (bytes memory, bytes[] memory) {
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key, zeroForOne: true, amountIn: amountIn, amountOutMinimum: 0, minHopPriceX36: 0, hookData: bytes("")
            })
        );
        params[1] = abi.encode(key.currency0, amountIn);
        params[2] = abi.encode(key.currency1, uint256(0));
        return (actions, params);
    }

    function _swap(uint128 amountIn) internal {
        _swapAs(swapper, routerLive, amountIn);
    }

    function _swapPlain(uint128 amountIn) internal {
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: plainKey, zeroForOne: true, amountIn: amountIn, amountOutMinimum: 0, minHopPriceX36: 0, hookData: bytes("")
            })
        );
        params[1] = abi.encode(plainKey.currency0, amountIn);
        params[2] = abi.encode(plainKey.currency1, uint256(0));
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        vm.prank(accomplice);
        routerLive.execute(commands, inputs, block.timestamp + 1 days);
    }

    function _swapAs(address user, UniversalRouter router, uint128 amountIn) internal {
        (bytes memory actions, bytes[] memory params) = _swapParams(amountIn);
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        vm.prank(user);
        router.execute(commands, inputs, block.timestamp + 1 days);
    }

    // ---- PM action builders ----

    function _collectActions(uint256 tid, address recipient) internal view returns (bytes memory, bytes[] memory) {
        bytes memory actions = abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tid, uint256(0), type(uint256).max, type(uint256).max, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, recipient);
        return (actions, params);
    }

    function _collectFromDeltasActions(uint256 tid, address recipient) internal view returns (bytes memory, bytes[] memory) {
        bytes memory actions = abi.encodePacked(uint8(Actions.INCREASE_LIQUIDITY_FROM_DELTAS), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tid, type(uint256).max, type(uint256).max, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, recipient);
        return (actions, params);
    }

    function _decreaseActions(uint256 tid, uint256 liquidity, address recipient)
        internal
        view
        returns (bytes memory, bytes[] memory)
    {
        bytes memory actions = abi.encodePacked(uint8(Actions.DECREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tid, liquidity, uint256(0), uint256(0), bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, recipient);
        return (actions, params);
    }

    function _burnActions(uint256 tid, address recipient) internal view returns (bytes memory, bytes[] memory) {
        bytes memory actions = abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tid, uint256(0), uint256(0), bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, recipient);
        return (actions, params);
    }

    function _pmCallData(bytes memory actions, bytes[] memory params) internal view returns (bytes memory) {
        return abi.encodeWithSelector(pm.modifyLiquidities.selector, abi.encode(actions, params), block.timestamp + 1 days);
    }

    function _urPmCall(address caller, UniversalRouter router, bytes memory actions, bytes[] memory params) internal {
        bytes memory commands = abi.encodePacked(uint8(Commands.V4_POSITION_MANAGER_CALL));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _pmCallData(actions, params);
        vm.prank(caller);
        router.execute(commands, inputs, block.timestamp + 1 days);
    }

    function _directPm(address caller, bytes memory actions, bytes[] memory params) internal {
        vm.prank(caller);
        pm.modifyLiquidities(abi.encode(actions, params), block.timestamp + 1 days);
    }

    function _bal(address user) internal view returns (uint256, uint256) {
        return (token0.balanceOf(user), token1.balanceOf(user));
    }

    function _logCell(string memory cell, string memory outcome, uint256 v0, uint256 v1) internal {
        console2.log(string.concat("CELL ", cell, " ", outcome), v0, v1);
    }
}
