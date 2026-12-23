# Hyperbridge to Polkadex: the vote to switch it on

This proposal turns on message delivery from Hyperbridge to Polkadex. It does not change any runtime code. The code came in runtime 394, live since 19 Nov 2026 ([#29](https://github.com/Polkadex-Substrate/polkadex-node/pull/29), [#30](https://github.com/Polkadex-Substrate/polkadex-node/pull/30)). The proposal only sets three values in the pallets that runtime 394 added.

## Enacted on 22 Dec 2026

Referendum 41 carried this batch. It passed at block #13,726,139 (`0xf78e6b7d72ca0a454b569e247e87b1309a452c1bb0bacb56bbbf516a8bcbc8ad`, 22 Dec 2026 10:26 UTC) and was dispatched as Root at block #13,726,289 (`0xdabcee2355db30b5850f812649cade3a51c4219a0305062a758313f0bec6f5d4`, 22 Dec 2026 10:57 UTC). That block has, in order, `IsmpParams.CoprocessorSet` Polkadot(3367), `IsmpGrandpa.StateMachineAdded`, `Ismp.ConsensusClientCreated` GRNP, `Utility.BatchCompleted`, and `Scheduler.Dispatched` for referendum 41 with result `Ok`. In the state after that block, the client state stored for `DOT0` is byte for byte the `consensusState` in the preimage (12,859 bytes), the unbonding period is 2,419,200 s and the challenge period for Polkadot(3367) is 0. The script under [Check it yourself](#check-it-yourself) reads all of this from chain. The enactment record on this PR: [comment](https://github.com/Polkadex-Substrate/polkadex-node/pull/52#issuecomment-7948130501).

Two things this is not:

- Referendum 40. It carried an earlier version of this package, with an older Polkadot starting block. A Council emergency cancel (motion 148) cancelled it before it could take effect.
- The rehearsals in [Tested before the vote](#tested-before-the-vote). They ran on a copy of mainnet, not on mainnet.

## What it sets

One `Utility.batch_all` call, dispatched as Root 150 blocks after the vote passes:

1. `IsmpParams.set_coprocessor(Some(Polkadot(3367)))`. Hyperbridge Nexus, parachain 3367 on Polkadot, becomes the coprocessor that Polkadex accepts messages through.
2. `IsmpGrandpa.add_state_machines([{ Polkadot(3367), slot_duration: 6000 }])`. Polkadex starts following Hyperbridge's chain.
3. `Ismp.create_consensus_client(...)`. A Polkadot finality (GRANDPA) light client with client id `GRNP` and state id `DOT0`. It starts from Polkadot block #34,402,610 (`0xd84f59fc9318df12b5230f209c4f51da11d87960f6919804d1e3ae20e0e146c2`), validator set 3759 with 320 validators. Unbonding period 2,419,200 s (28 days). Challenge period 0 for parachain 3367.

## The preimage

- Hash: `0xc8b3e907ca4f5bdb9bdd7c6416f5f88fe0583d3f72906816b09196329af0bf9e`
- Length: 12,921 bytes
- Noted at block #13,724,764
- Requested by the scheduler at block #13,726,139, when referendum 41 passed

## Check it yourself

The script below reads the preimage at block #13,726,288, the block before the dispatch, and decodes it with that block's metadata. It then checks the light client's starting point against an independent Polkadot node: the block hash, the full GRANDPA authority list with its order and weights, and the set id. Last, it reads the dispatch events and the client state stored after the dispatch. It stops with `STOP` and the reason on a missing preimage, a wrong length or hash, or any mismatch.

Both nodes must be archive nodes, because the script reads the state of past blocks. On a node that prunes old state the preimage read returns nothing, and the script stops there. Reading at a past block also matters for another reason: after a dispatch the scheduler drops its request for the preimage, so the preimage can later be removed from current storage.

With Node 22 and `@polkadot/api` 17 (`npm i @polkadot/api@17`), save this as `check.mjs` and run `node check.mjs <Polkadex archive wss URL> <Polkadot archive wss URL>`:

```js
// node check.mjs <Polkadex archive wss URL> <Polkadot archive wss URL>
import { ApiPromise, WsProvider } from '@polkadot/api';
import { u8aToHex } from '@polkadot/util';

const [, , PDX, DOT] = process.argv;
const HASH = '0xc8b3e907ca4f5bdb9bdd7c6416f5f88fe0583d3f72906816b09196329af0bf9e';
const LEN = 12921;
const BEFORE = 13726288; // the block before the dispatch, when the preimage was stored
const ENACTED = 13726289; // the block where referendum 41 was dispatched
const DOT0 = '0x444f5430';
const NEXUS = { polkadot: 3367 };
const stop = (why) => { console.error('STOP:', why); process.exit(1); };
const atBlock = async (api, n) => api.at(await api.rpc.chain.getBlockHash(n));

const pdx = await ApiPromise.create({ provider: new WsProvider(PDX), noInitWarn: true });
const fin = await pdx.rpc.chain.getHeader(await pdx.rpc.chain.getFinalizedHead());
if (fin.number.toNumber() < ENACTED) stop('this node has not finalized the dispatch block');

// 1. The preimage, read where it was stored and decoded with that block's metadata.
const before = await atBlock(pdx, BEFORE);
const stored = await before.query.preimage.preimageFor([HASH, LEN]);
if (stored.isNone) stop('no preimage at #13,726,288: use an archive node');
const bytes = stored.unwrap();
if (bytes.length !== LEN) stop(`the preimage is ${bytes.length} bytes, not ${LEN}`);
if (before.registry.hash(bytes).toHex() !== HASH) stop('the preimage hash does not match');
const call = before.registry.createType('Call', bytes);
console.log(JSON.stringify(call.toHuman(), null, 2));

// 2. The starting state the light client trusts, inside the third call.
const cs = call.args[0][2].args[0].consensusState.toU8a(true);
const [authorities, setId, height, hash, slot, chain] = before.registry.createType(
  '(Vec<([u8;32],u64)>,u64,u32,H256,u64,IsmpHostStateMachine)', cs);
console.log('starts at Polkadot block', height.toNumber(), hash.toHex(), 'set', setId.toString(),
  'with', authorities.length, 'authorities, slot', slot.toString(), JSON.stringify(chain.toHuman()));

// 3. The same block on an independent Polkadot archive node.
const dot = await ApiPromise.create({ provider: new WsProvider(DOT), noInitWarn: true });
const dotHash = await dot.rpc.chain.getBlockHash(height.toNumber());
if (dotHash.toHex() !== hash.toHex()) stop('the Polkadot block hash differs');
const auths = await dot.rpc.state.call('GrandpaApi_grandpa_authorities', '0x', dotHash);
if (auths.toHex() !== authorities.toHex()) stop('the GRANDPA authority list differs');
const sid = await dot.rpc.state.call('GrandpaApi_current_set_id', '0x', dotHash);
if (!dot.createType('u64', sid.toU8a(true)).eq(setId)) stop('the GRANDPA set id differs');

// 4. What the dispatch did: its events, and the client state stored after it.
const enacted = await atBlock(pdx, ENACTED);
for (const { event } of await enacted.query.system.events()) {
  if (['scheduler', 'utility', 'ismp', 'ismpGrandpa', 'ismpParams'].includes(event.section))
    console.log(`${event.section}.${event.method}`, JSON.stringify(event.data.toHuman()));
}
const state = (await enacted.query.ismp.consensusStates(DOT0)).toU8a(true);
if (u8aToHex(state) !== u8aToHex(cs)) stop('the stored client state differs from the preimage');
console.log('client', (await enacted.query.ismp.consensusStateClient(DOT0)).toHex(),
  'unbonding', (await enacted.query.ismp.unbondingPeriod(DOT0)).toString(),
  'challenge', (await enacted.query.ismp.challengePeriod({ stateId: NEXUS, consensusStateId: DOT0 })).toString(),
  'coprocessor', JSON.stringify((await enacted.query.ismpParams.coprocessor()).toHuman()));
console.log('OK: the preimage, the starting authority set and the enacted state all match');
await Promise.all([pdx.disconnect(), dot.disconnect()]);
```

It prints the three calls, then `starts at Polkadot block 34402610 0xd84f…46c2 set 3759 with 320 authorities, slot 6000 {"Polkadot":"3,367"}`, the dispatch events with `scheduler.Dispatched` and `"result":"Ok"`, then `client 0x47524e50 unbonding 2419200 challenge 0 coprocessor {"Polkadot":"3,367"}`, and last `OK: the preimage, the starting authority set and the enacted state all match`. Tested on 23 Dec 2026 against `wss://rpc.polkadex.ee` and `wss://rpc.polkadot.io`.

## Tested before the vote

The same three calls went through a full rehearsal on a copy of mainnet: the Council motion, the Technical Committee fast track, the vote, and the dispatch as Root. All three calls applied, and the first finality update from Polkadot was then accepted. The batch was checked again against the live chain before it was submitted. This exact batch, with its Polkadot starting block, passed the same rehearsal on 21 Dec 2026.
