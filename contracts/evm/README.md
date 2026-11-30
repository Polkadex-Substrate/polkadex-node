# EVM token contracts

The token contracts on EVM chains for Polkadex transfers over Hyperbridge, built with Foundry.

- `src/PolkadexHyperFungibleToken.sol`: Polytope's `HyperFungibleTokenUpgradeable`. The token is its own
  bridge: it burns on send and mints on arrival.
- `src/PolkadexWrappedHyperFungibleToken.sol`: Polytope's `WrappedHyperFungibleTokenUpgradeable`. It locks an
  existing ERC-20 on send and releases it on arrival.
- `src/BridgeFees.sol`: the fee and size rules both share.
- `src/TestUSDT.sol`: a 6-decimal token the tests wrap.

## Changes from Polytope's contracts

The two copies keep Polytope's Apache-2.0 notice and add one line saying they were modified.

- A send pays the owner-set fee for its destination chain to the fee collector, in the token sent and on top
  of the amount, before the burn or lock. It reverts while that fee or the collector is unset; a zero fee is
  allowed.
- Each destination has an amount unit, 10^(decimals here - decimals there), for example 10^6 from 18 to 12
  decimals: a send whose amount is not a multiple of it reverts, since it could not arrive exactly. A unit
  of 0 refuses every send.
- `to` is capped at 32 bytes and `data` at an owner-set length, which is 0 until set.
- `send` reverts with `InvalidAddress` unless `to` is an account the peer can credit: 32 bytes for the
  Polkadex pallet (an 8-byte module id), 20 bytes for an EVM contract peer (a 20-byte module id).
- The owner can switch the host contract with `setHost`; `onlyHost` reads it on every call.
- The wrapper pulls the amount plus the fee through the allowance and does not support WETH: `configure`
  refuses it.
- Deliveries (`onAccept`) and timeouts (`onPostRequestTimeout`) revert with `UnauthorizedRelayer` unless the
  relayer that submitted them is on the owner's allowlist (`setRelayer`, `isRelayer`), checked before anything is
  minted, released or refunded. The list starts empty, also after an upgrade, so whoever deploys or upgrades
  allows the relayer in the same run. When `onAccept` reverts, the host's `dispatchIncoming` deletes the
  request's receipt and returns, and the delivery transaction itself goes through. The request so stays
  undelivered and an allowed relayer can deliver it later. A refused timeout is put back the same way
  (`dispatchTimeOut` restores the request commitment). The host is not vendored here: see
  [`evm/src/core/EvmHost.sol`](https://github.com/polytope-labs/hyperbridge/blob/5a8f1719bb4c2364ddb09a039d7a72acb5e5b53e/evm/src/core/EvmHost.sol)
  in polytope-labs/hyperbridge at 5a8f1719bb4c2364ddb09a039d7a72acb5e5b53e, the commit in
  `lib/hyperbridge-core/COMMIT`. `test/ForkRelayers.t.sol` checks both against a deployed host.
- `renounceOwnership` always reverts with `RenounceDisabled`. The ProxyAdmin's own `renounceOwnership` is left
  as is and is never used.
- The new state comes after Polytope's storage, so an existing proxy of their contracts can upgrade in place.

`msg.value` still pays Hyperbridge's own relayer fee. Apart from the relayer check, incoming transfers and timeout
refunds are unchanged.

Sends use timeout 0: a transfer then never expires and arrives whenever the relayer can deliver it, so it never
needs a refund, which is why a `to` the peer cannot credit is refused up front.

## Build and test

```sh
git submodule update --init contracts/evm/lib/openzeppelin-contracts \
  contracts/evm/lib/openzeppelin-contracts-upgradeable contracts/evm/lib/forge-std
cd contracts/evm
forge test
```

The submodules are pinned to OpenZeppelin Contracts 5.6.1, OpenZeppelin Contracts Upgradeable 5.6.1 and
forge-std 1.16.1. `lib/hyperbridge-core` and `lib/solidity-merkle-trees` hold the Polytope files these
contracts import, unmodified, with their Apache-2.0 licences: hyperbridge `sdk/packages/core` at the commit in
`lib/hyperbridge-core/COMMIT`, and `@polytope-labs/solidity-merkle-trees` 1.0.0.

## Staging script

`script/StageFees.s.sol` upgrades an existing token proxy and wrapper proxy to these contracts through their
ProxyAdmins, allows the relayer on each right after its upgrade, sets the fee for sends to Polkadex, the fee
collector and the `data` cap, and checks that the upstream state, the supply and the locked funds are unchanged.
Run it as the ProxyAdmin owner. Without `--broadcast` it only simulates:

```sh
HFT_PROXY=<token proxy> WHFT_PROXY=<wrapper proxy> RELAYER=<relayer> \
  forge script script/StageFees.s.sol --rpc-url <rpc> --sender <owner>
```

| Variable | Meaning | Default |
|---|---|---|
| `HFT_PROXY` | the token proxy | required |
| `WHFT_PROXY` | the wrapper proxy | required |
| `RELAYER` | the relayer allowed to deliver and submit timeouts | required |
| `FEE_COLLECTOR` | the account the fees go to | the ProxyAdmin owner |
| `HFT_FEE` | fee per send to Polkadex, in the token's units | `6e18` |
| `WHFT_FEE` | fee per send to Polkadex, in the wrapped token's units | `1e6` |
| `HFT_UNIT` | the token's amount unit to Polkadex | `1e6` (18 decimals to 12) |
| `WHFT_UNIT` | the wrapped token's amount unit to Polkadex | `1` (same decimals) |
| `MAX_DATA_LENGTH` | the longest `data` a send may carry, in bytes | `0` |

## Mainnet deploy script

`script/DeployMainnet.s.sol` deploys the token, and the USDT wrapper when `DEPLOY_WRAPPER` is true, each behind a
proxy with its own ProxyAdmin. The deployer runs it with their own key (`--ledger`, or `--interactives 1`),
configures everything, then hands each token and each ProxyAdmin to the Safe with `transferOwnership`. Both are
single step, so the Safe signs nothing during the deployment. The script then checks that the Safe owns all four,
the relayer is allowed, and the fee, collector, host, dispatcher and Polkadex peer are set, with `maxDataLength` 0.
Every input comes from the environment, listed at the top of the script. Without `--broadcast` it only simulates.
To send, with each gas limit taken from the chain's own estimate times 1.3:

```sh
forge script script/DeployMainnet.s.sol --rpc-url <ethereum rpc> --ledger --sender <deployer> \
  --broadcast --slow --skip-simulation --gas-estimate-multiplier 130
forge script script/DeployMainnet.s.sol --sig "check(address,address)" <token> <wrapper> --rpc-url <ethereum rpc>
```

The second command reads every check back from the chain after the deployment.

## Fork test

`test/ForkRelayers.t.sol` runs against deployed proxies on a fork of their chain. It first upgrades them, on the
fork only, to this branch's implementation, as whoever owns their ProxyAdmin. Then the real host delivers a
request and a timeout from a relayer the proxies have not allowed, and from the allowed one. Refused, the delivery
leaves no receipt and the timeout is put back, without reverting, and the allowed relayer then completes both. It
is skipped unless `FORK_RPC_URL` is set:

```sh
FORK_RPC_URL=<rpc> FORK_RELAYER=<allowed relayer> HFT_PROXY=<token proxy> WHFT_PROXY=<wrapper proxy> \
  forge test --match-contract ForkRelayersTest
```
