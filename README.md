# PoC: sanctioned LP collects swap fees through an approved operator contract

Coinbase Verified Pools (Base). `VerifiedPoolsBasicHook._ensureSenderVerified`
checks the remove-liquidity policy against the position manager's `msgSender()`
and returns as soon as that identity passes. The remove policy is sanctions-only,
so any non-sanctioned contract identity passes and the position owner is never
checked. A liquidity provider who is sanctioned after opening a position approves
a contract it controls as ERC721 operator (approve carries no policy check); the
operator calls `PositionManager.modifyLiquidities` with
`INCREASE_LIQUIDITY(0) + TAKE_PAIR` and the accrued fees pay out to the
sanctioned LP. Principal cannot be withdrawn; the fee stream leaks after every
swap, without limit.

This is the live route. The UniversalRouter route does not reach the Coinbase
position manager on the live deployment: the live router's
`V4_POSITION_MANAGER` is the canonical v4 PositionManager
(`0x7C5f5A4bBd8fD63184577525326123B519429bDc`), so a nested collect through the
live router acts on the canonical PM's own position space and reverts
`NotApproved` for a Coinbase position (test R2LIVE).

## What is real, what is mocked

Real: Uniswap v4 PoolManager, deployed `VerifiedPoolsBasicHook`,
`VerifiedPoolsPositionManager`, `VerifiedPoolsPositionDescriptor`, `BasicPolicy`,
`RemoveLiquidityPolicy` (Sourcify deployed sources), canonical v4
PositionManager, Uniswap UniversalRouter (deployed source bundle), Permit2.

Mocked (test doubles only): EAS predeploy (etched at 0x4200...0021), attestation
indexer, sanctions list, two ERC20 tokens, WETH9, and the intermediary contracts
(operator / aggregator shapes). Mocks implement the same interfaces and semantics
the policies consume in production.

Compile-compatibility patches (no behaviour change): the installed Uniswap v4-core
moved `ModifyLiquidityParams`/`SwapParams` out of `IPoolManager` into
`types/PoolOperation.sol`; the hook and BaseHook copies here import the structs
from the new location. Struct fields and function selectors are identical.
Permit2 pragmas relaxed from `0.8.17` to `^0.8.17` for a single-compiler build.

## Run

```bash
forge test --match-contract OperatorCollectTest -vv
```

## Tests

- `test_PolicyProbes` — policy asymmetry: BasicPolicy rejects every contract
  identity probed; RemoveLiquidityPolicy accepts every contract probed
  (matches live `eth_call` probes on Base).
- `test_R1_directCollectSanctionedReverts` — control: direct collection by the
  sanctioned LP reverts.
- `test_R2LIVE_routerLiveCollectMissesCoinbasePosition` — topology note: the
  live UniversalRouter targets the canonical PM; its nested collect reverts for
  the Coinbase position and only ever collects canonical-PM positions.
- `test_R3_operatorCollectSanctioned` — the defect: sanctioned LP approves an
  operator contract; the operator collects 299,999,999,999,999,999 wei of fees
  (0.3 tokens on a 100-token swap at the 0.3% tier), principal liquidity
  unchanged.
- `test_R4_operatorNoMsgCollectSanctioned` — same with an operator that does
  not implement `msgSender()`.
- `test_R7_deverifiedCollectPasses` — control: a de-verified (not sanctioned)
  owner still collects directly; the escape hatch works.
- `test_P5P6P7_operatorPrincipalBlocked` — control: the operator cannot
  decrease or burn principal (owner-only checks hold); only fees leak.
