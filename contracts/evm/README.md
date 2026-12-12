# EVM token contracts

The token contracts on EVM chains for Polkadex transfers over Hyperbridge, built with Foundry.

- `src/PolkadexHyperFungibleToken.sol`: Polytope's `HyperFungibleTokenUpgradeable`. The token is its own
  bridge: it burns on send and mints on arrival.
- `src/PolkadexWrappedHyperFungibleToken.sol`: Polytope's `WrappedHyperFungibleTokenUpgradeable`. It locks an
  existing ERC-20 on send and releases it on arrival.
- `src/BridgeFees.sol`: the fee and size rules both share.
- `src/DailyCap.sol`: the daily cap on payouts both share.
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
- Each destination can have a minimum send, set by the owner (`setMinAmount`, `minAmountOf`, 0 for none). A
  send below it reverts with `BelowMinimum` before anything moves. It applies to the amount delivered, the fee
  stays on top. On Polkadex a delivery below the asset's minimum balance, or below PDEX's existential deposit, to
  a fresh account fails, and with timeout 0 it would never be refunded, so such a send is refused at the source.
  The minimums sit after the allowlist, which keeps its slot.
- What deliveries and timeout refunds pay out or mint together is capped per UTC day by the owner (`setDailyCap`,
  `dailyCap`, `usedToday`, `leftToday`). The day is `block.timestamp / 1 days`, so the count starts again at
  00:00 UTC. A payout that would take the day over the cap reverts with `DailyCapExceeded(amount, left)` before
  anything is minted, released or refunded, on the WETH path too. A cap of 0 pays out nothing. Lowering the cap
  below what was paid out today leaves nothing for the rest of the day, raising it frees the difference at once.
  A new proxy takes its cap in `initialize`, which runs only on a proxy that was never initialized. An existing
  proxy takes it in the upgrade itself, `upgradeAndCall` with `initializeDailyCap`, which only the ProxyAdmin can
  call, once per proxy, and never on a proxy deployed with a cap. After that only the owner's `setDailyCap`
  changes it. The host treats a delivery or a refund the cap refuses as it treats one from a relayer that is not
  allowed, and allows the same request to be delivered again later. Whether it is delivered again is up to the
  relayer, see [Relayer](#relayer). The cap sits after the minimums.
- The owner can set one pauser (`setPauser`, `pauser`, the zero address for none). It can call `pause` and
  nothing else, `unpause` stays with the owner. A pause stops sends, deliveries and timeout refunds, and on the
  token also transfers, see [Pauser](#pauser). A delivery or refund refused while paused is kept by the host as
  above, so the same request can be delivered again after the owner unpauses. The pauser sits after the cap.
- The new state comes after Polytope's storage, so an existing proxy of their contracts can upgrade in place.

Three things follow from a daily cap. Two caps can leave within seconds of each other, one just before 00:00 UTC
and one just after. Anyone with funds can use up the day's cap by sending the same funds back and forth, paying
only the fees. One transfer or refund above the whole cap never pays, on any day, until the Safe raises the cap,
so the app must refuse such sends.

`msg.value` still pays Hyperbridge's own relayer fee. Apart from the relayer check and the daily cap, incoming
transfers and timeout refunds are unchanged.

Sends use timeout 0: a transfer then never expires and arrives whenever the relayer can deliver it, so it never
needs a refund, which is why a `to` the peer cannot credit is refused up front.

## Pauser

A pause reaches further than the bridge. On the token it also stops every `transfer` and `transferFrom` of PDEX on
Ethereum, by any holder, so whoever holds the pauser key can freeze all PDEX there until the Safe unpauses. On the
wrapper it stops sends, deliveries and refunds, and USDT itself moves as usual. The pauser cannot unpause, but a
stolen pauser key can pause again right after the Safe unpauses, as often as it likes.

The way out is one Safe transaction that clears the pauser and unpauses: a Safe batch (MultiSend) of `setPauser(0)`
and then `unpause`, on each contract the key can pause. The old key gets no moment in between to pause again, and
once the batch is through it cannot pause at all. A new pauser, on a new key, can be set later with `setPauser`.
`test_SafeBatchClearsThePauserAndUnpauses` in `test/PaidSends.t.sol` shows the batch on both contracts.

## Relayer

The host keeps a delivery or a refund that the daily cap or a pause refused, so the same request can be delivered
again. Delivering it again is the relayer's job. The relayer at the same hyperbridge commit, tesseract, tries
again only requests addressed to a module listed in its `retry_modules`, and drops any other undelivered request
with no event and no failed transaction, see
[`tesseract/messaging/messaging/src/outbound.rs`](https://github.com/polytope-labs/hyperbridge/blob/5a8f1719bb4c2364ddb09a039d7a72acb5e5b53e/tesseract/messaging/messaging/src/outbound.rs#L638).
A dropped request sent with timeout 0 is never refunded either. Our relayer must list both proxies in its config,
as hex module ids with or without `0x`, matched on each request's `to`, in this entry.

```toml
[relayer]
retry_modules = ["0x<token proxy>", "0x<wrapper proxy>"]
```

This may not be enough. Tesseract sends the consensus update and the requests in one batch, and when the batch
goes through it counts every request in it as delivered, a refused one too, see
[`tesseract/messaging/evm/src/tx.rs`](https://github.com/polytope-labs/hyperbridge/blob/5a8f1719bb4c2364ddb09a039d7a72acb5e5b53e/tesseract/messaging/evm/src/tx.rs#L536).
An allowed relayer can then send the same request again by hand once the day has room. Which way works will be
proven on Sepolia before a cap goes to mainnet.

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
ProxyAdmins, each with its daily cap set in the upgrade, allows the relayer on each right after its upgrade, sets
the fee and the minimum send for sends to Polkadex, the fee collector, the `data` cap and the pauser if one is
given, and checks that the upstream state, the supply and the locked funds are unchanged. A proxy that already has
its daily cap cannot take it in an upgrade again: its owner calls `setDailyCap` instead.
Run it as the ProxyAdmin owner. Without `--broadcast` it only simulates:

```sh
HFT_PROXY=<token proxy> WHFT_PROXY=<wrapper proxy> RELAYER=<relayer> \
  DAILY_CAP_TOKEN=<token cap> DAILY_CAP_WRAPPER=<wrapper cap> \
  forge script script/StageFees.s.sol --rpc-url <rpc> --sender <owner>
```

| Variable | Meaning | Default |
|---|---|---|
| `HFT_PROXY` | the token proxy | required |
| `WHFT_PROXY` | the wrapper proxy | required |
| `RELAYER` | the relayer allowed to deliver and submit timeouts | required |
| `DAILY_CAP_TOKEN` | the most the token mints per UTC day, in its units, not 0 and at least `MIN_SEND_TOKEN` | required |
| `DAILY_CAP_WRAPPER` | the most the wrapper pays out per UTC day, in the wrapped token's units, not 0 and at least `MIN_SEND_WRAPPER` | required |
| `PAUSER` | the account that can pause, besides the owner | none |
| `FEE_COLLECTOR` | the account the fees go to | the ProxyAdmin owner |
| `HFT_FEE` | fee per send to Polkadex, in the token's units | `6e18` |
| `WHFT_FEE` | fee per send to Polkadex, in the wrapped token's units | `1e6` |
| `HFT_UNIT` | the token's amount unit to Polkadex | `1e6` (18 decimals to 12) |
| `WHFT_UNIT` | the wrapped token's amount unit to Polkadex | `1` (same decimals) |
| `MIN_SEND_TOKEN` | the smallest token send to Polkadex, in the token's units | `1e18` (1 PDEX) |
| `MIN_SEND_WRAPPER` | the smallest wrapper send to Polkadex, in the wrapped token's units | `10000` (0.01 USDT) |
| `MAX_DATA_LENGTH` | the longest `data` a send may carry, in bytes | `0` |

## Mainnet deploy script

`script/DeployMainnet.s.sol` deploys the token when `DEPLOY_TOKEN` is true and the USDT wrapper when
`DEPLOY_WRAPPER` is true, each behind a proxy with its own ProxyAdmin. The deployer runs it with their own key
(`--ledger`, or `--interactives 1`), configures what it deployed, then hands it and its ProxyAdmin to the Safe with
`transferOwnership`. Both are single step, so the Safe signs nothing during the deployment. Every input comes from
the environment, listed at the top of the script, and `script/MainnetChecks.sol` checks them all before anything
is sent: addresses EIP-55 checksummed and not zero, the relayer, the collector and the pauser not the Safe
singleton, the pauser a key of its own (not the relayer, the collector or the Safe), the host Ethereum mainnet's
(`EVM-1`), the peer `pall_hft`, the units 1e6 for the token and 1 for USDT, each minimum send a multiple of its
unit, from the minimum on Polkadex (1 PDEX, 0.01 USDT) to 100 times it, as an extra zero would need the Safe to fix,
and each daily cap given twice, in its units (`DAILY_CAP_TOKEN`, `DAILY_CAP_WRAPPER`) and in whole tokens
(`DAILY_CAP_TOKEN_WHOLE`, `DAILY_CAP_WRAPPER_WHOLE`). The two must agree, the whole tokens must be at most the
asset's own ceiling, and the cap at least its minimum send, so a slip in the decimals fails. An extra zero typed in
both still passes while it stays at or below the ceiling, so the script logs each cap in whole tokens to check by
eye. Each proxy takes its daily cap in `initialize`, and `PAUSER` is set before the handover, so the Safe signs
nothing for either. Polkadex's state machine id comes from `StateMachine`, not from the environment.

| Asset | Unit | Minimum send | Daily cap ceiling, in `MainnetChecks.sol` |
|---|---|---|---|
| PDEX, the token | `1e6` | 1 PDEX to 100 PDEX | 100,000 PDEX, `DAILY_CAP_CEILING_TOKEN` |
| USDT, the wrapper | `1` | 0.01 USDT to 1 USDT | 100,000 USDT, `DAILY_CAP_CEILING_WRAPPER` |

The launch has two phases, one run each, against the same Safe. Phase 1 deploys the USDT wrapper alone, with
`DEPLOY_TOKEN=false DEPLOY_WRAPPER=true` and `MIN_SEND_WRAPPER=10000` (0.01 USDT, its minimum balance on
Polkadex). Phase 2 deploys the PDEX token later, with `DEPLOY_TOKEN=true DEPLOY_WRAPPER=false` and
`MIN_SEND_TOKEN=1000000000000000000` (1 PDEX, its existential deposit). Both flags are required and exactly one
must be true, so a flag left over from the other phase cannot deploy a second live copy. Each run checks the Safe
and its inputs, reads only the inputs of what it deploys (the `HFT_` ones, `MIN_SEND_TOKEN` and both
`DAILY_CAP_TOKEN` values for the token, `USDT`, the `WHFT_` ones, `MIN_SEND_WRAPPER` and both `DAILY_CAP_WRAPPER`
values for the wrapper), sets the minimum before the handover, and hands over and checks only what it deployed.
VerifyMainnet takes the same flags.

The Safe must be 3 of 5 with exactly the five `SAFE_OWNERS`, and its nonce must be at least 1. That nonce is the
proof of life: before the deployment the owners sign and execute one transaction of zero value from the Safe to
itself. It is the one Safe signing round, before phase 1, and phase 2 finds the nonce already at 1 or more. A wrong
Safe, or the Safe singleton, would otherwise take the owners for good.

1. The owners execute the proof of life from the Safe, once.
2. Dry run, then send, each gas limit from the chain's own estimate times 1.3:

   ```sh
   forge script script/DeployMainnet.s.sol --rpc-url <ethereum rpc> --sender <deployer>
   forge script script/DeployMainnet.s.sol --rpc-url <ethereum rpc> --ledger --sender <deployer> \
     --broadcast --slow --skip-simulation --gas-estimate-multiplier 130
   ```

   If the run stops part way, for example before its last `transferOwnership`, send the same command again from
   the same directory with `--resume` added. forge then sends only what is left and deploys nothing twice. On a
   fork of mainnet, phase 1 sent 10 transactions using about 3.63 million gas, with limits of about 4.72 million
   at the estimate times 1.3. That was before the daily cap and the pauser, which add the `setPauser` transaction
   and some deployment gas, so take the figures from a new dry run.
3. Gate: `script/VerifyMainnet.s.sol` reads everything back from the chain, read only, with the same environment.
   It checks the Safe again, that the Safe owns what the run deployed and its ProxyAdmins, that each
   implementation's code is this build's, and the relayer, fees, units, minimum send, daily cap, pauser,
   collector, host, dispatcher, peer and data cap, and lists every address it checked and every part it skipped.
   Run it from the commit that was deployed, as it compares the code with its own build. Nothing goes ahead on
   Polkadex until it passes. Phase 1 passes `WRAPPER`, phase 2 `TOKEN`:

   ```sh
   WRAPPER=<wrapper> forge script script/VerifyMainnet.s.sol --rpc-url <ethereum rpc>
   ```

## Fork tests

`test/ForkRelayers.t.sol` runs against deployed proxies on a fork of their chain. It first upgrades them, on the
fork only, to this branch's implementation, as whoever owns their ProxyAdmin. Then the real host delivers a
request and a timeout from a relayer the proxies have not allowed, and from the allowed one. Refused, the delivery
leaves no receipt and the timeout is put back, without reverting, and the allowed relayer then completes both. It
is skipped unless `FORK_RPC_URL` is set:

```sh
FORK_RPC_URL=<rpc> FORK_RELAYER=<allowed relayer> HFT_PROXY=<token proxy> WHFT_PROXY=<wrapper proxy> \
  forge test --match-contract ForkRelayersTest
```

`test/ForkDailyCap.t.sol` upgrades them the same way, with a daily cap of 10 units and a pauser. Deliveries from
Polkadex go through the real handler, each against a state commitment stored for it on the fork, and refunds are
of real sends that time out. Over the cap, or while paused, a delivery leaves no receipt and a refund is put back
with its fee, without reverting. The same request and proof are delivered on the next UTC day, or once the owner
unpauses, and the refund then goes through, its fee back to the sender. The test delivers them again itself, so
it shows the host's part only. The relayer's part is in [Relayer](#relayer). It takes the same environment:

```sh
FORK_RPC_URL=<rpc> FORK_RELAYER=<allowed relayer> HFT_PROXY=<token proxy> WHFT_PROXY=<wrapper proxy> \
  forge test --match-contract ForkDailyCapTest
```

On a chain with no proxies yet, it deploys a fresh proxy on the host in `FORK_HOST` in place of each proxy not
given, with its daily cap in `initialize`, and sets the Polkadex peer, a fee, a collector and the relayer as
DeployMainnet does. A fresh wrapper locks `FORK_UNDERLYING`, or a new 6-decimal test token when that is unset, and a
fresh proxy allows `FORK_RELAYER`, or a relayer of its own. On a fork of Ethereum mainnet, against Hyperbridge's
host and USDT there:

```sh
FORK_RPC_URL=<ethereum rpc> FORK_HOST=0x620128E2B19193d6Bd244a3AC8D3bBa0541B19c3 \
  FORK_UNDERLYING=0xdAC17F958D2ee523a2206206994597C13D831ec7 forge test --match-contract ForkDailyCapTest
```

`test/DeployMainnet.t.sol` runs DeployMainnet on a fork of Ethereum mainnet with a mock Safe, as the launch does:
phase 1 the wrapper alone, then phase 2 the token alone against the same Safe, each followed by VerifyMainnet, with
both flags false and both true refused. Each run refuses a Safe with the wrong threshold, owners or nonce and
inputs it cannot trust, among them a minimum send that is missing, zero, uneven, below the minimum on Polkadex or
over 100 times it, while both bounds pass, a daily cap that is missing, zero, not its whole tokens, over its
asset's ceiling (an extra zero typed in both among them) or below the minimum send, while the ceiling and the
minimum pass, and a pauser that is not checksummed, is the Safe singleton, or is the relayer, the collector or the
Safe, and reads only its own inputs. VerifyMainnet fails on another minimum, another daily cap, another pauser or an
implementation that is not this build, and once a ProxyAdmin is left outside the Safe. It is skipped unless
`MAINNET_RPC_URL` is set, and expects `MIN_SEND_TOKEN`, `MIN_SEND_WRAPPER` and the four `DAILY_CAP_` values unset
in the environment:

```sh
MAINNET_RPC_URL=<ethereum rpc> forge test --match-contract DeployMainnetTest
```
