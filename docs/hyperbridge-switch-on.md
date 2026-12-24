# Hyperbridge to Polkadex: the vote that switched it on

This proposal turned on message delivery from Hyperbridge to Polkadex. It did not change any runtime code. The code came in runtime 394, live since 19 Nov 2026 ([#29](https://github.com/Polkadex-Substrate/polkadex-node/pull/29), [#30](https://github.com/Polkadex-Substrate/polkadex-node/pull/30)). The proposal only set three values in the pallets that runtime 394 added.

## Enacted on 22 Dec 2026

Referendum 41 carried this batch. It passed at block #13,726,139 (`0xf78e6b7d72ca0a454b569e247e87b1309a452c1bb0bacb56bbbf516a8bcbc8ad`, 22 Dec 2026 10:26 UTC) and was dispatched as Root at block #13,726,289 (`0xdabcee2355db30b5850f812649cade3a51c4219a0305062a758313f0bec6f5d4`, 22 Dec 2026 10:57 UTC). The events of the batch and the scheduler in that block are, in order, `IsmpParams.CoprocessorSet` Polkadot(3367), `Utility.ItemCompleted`, `IsmpGrandpa.StateMachineAdded` Polkadot(3367), `Utility.ItemCompleted`, `Ismp.ConsensusClientCreated` GRNP, `Utility.ItemCompleted`, `Utility.BatchCompleted`, and `Scheduler.Dispatched` for referendum 41 with result `Ok`. At block #13,726,288, the block before, `DOT0` had no client state. After the dispatch, the client state stored for `DOT0` is byte for byte the `consensusState` in the preimage (12,859 bytes). Its client id is GRNP and its unbonding period is 2,419,200 s. The challenge period for Polkadot(3367) is 0, its slot duration is 6000, and the coprocessor is Polkadot(3367). The script under [Check it yourself](#check-it-yourself) reads all of this from chain and stops if any of it differs. The enactment record on this PR: [comment](https://github.com/Polkadex-Substrate/polkadex-node/pull/52#issuecomment-7948130501).

Two things this is not:

- Referendum 40. It carried an earlier version of this package, with an older Polkadot starting block. A Council emergency cancel (motion 148) cancelled it before it could take effect.
- The rehearsals in [Tested before the vote](#tested-before-the-vote). They ran on a copy of mainnet, not on mainnet.

## What it sets

One `Utility.batch_all` call, dispatched as Root 150 blocks after the vote passed. The 150 blocks were the delay set by the Technical Committee fast track, not the normal enactment period of 30 days. The batch holds three calls:

1. `IsmpParams.set_coprocessor(Some(Polkadot(3367)))`. Hyperbridge Nexus, parachain 3367 on Polkadot, becomes the coprocessor that Polkadex accepts messages through.
2. `IsmpGrandpa.add_state_machines([{ Polkadot(3367), slot_duration: 6000 }])`. Polkadex starts following Hyperbridge's chain.
3. `Ismp.create_consensus_client(...)`. A Polkadot finality (GRANDPA) light client with client id `GRNP` and state id `DOT0`. It starts from Polkadot block #34,402,610 (`0xd84f59fc9318df12b5230f209c4f51da11d87960f6919804d1e3ae20e0e146c2`), validator set 3759 with 320 validators. Unbonding period 2,419,200 s (28 days). Challenge period 0 for parachain 3367.

## The preimage

- Hash: `0xc8b3e907ca4f5bdb9bdd7c6416f5f88fe0583d3f72906816b09196329af0bf9e`
- Length: 12,921 bytes
- Noted at block #13,724,764
- Requested by the scheduler at block #13,726,139, when referendum 41 passed

## Check it yourself

The script below first checks that the node has the two Polkadex blocks above with the same hashes, so it cannot pass on another chain. At block #13,726,288, the block before the dispatch, it reads the scheduler's task for referendum 41 and checks that the task calls this preimage as Root. It reads the preimage there, checks its length and hash, and decodes it with that block's metadata. It also checks that `DOT0` had no client state there. It then checks the light client's starting point against an independent Polkadot node: the block hash, the full GRANDPA authority list with its order and weights, and the set id. Last, it checks the dispatch block: the eight events listed above, in order and with their values, then each value stored after the dispatch. It stops with `STOP` and the reason at the first value that is missing or differs, with exit code 1. Without both URLs it prints a usage line and exits with code 2.

Both nodes must be archive nodes, because the script reads the state of past blocks. A node that prunes old state refuses those reads with an error. The script then stops with `STOP`, a note to use an archive node and the node's error. Reading at a past block also matters for another reason: after a dispatch the scheduler drops its request for the preimage, so the preimage can later be removed from current storage.

With Node 22 and `@polkadot/api` 17 (`npm i @polkadot/api@17`), save this as `check.mjs` and run `node check.mjs <Polkadex archive wss URL> <Polkadot archive wss URL>`:

```js
// node check.mjs <Polkadex archive wss URL> <Polkadot archive wss URL>
import { ApiPromise, WsProvider } from '@polkadot/api';
import { u8aToHex } from '@polkadot/util';

const [, , PDX, DOT] = process.argv;
if (!PDX || !DOT) {
  console.error('usage: node check.mjs <Polkadex archive wss URL> <Polkadot archive wss URL>');
  process.exit(2);
}
const HASH = '0xc8b3e907ca4f5bdb9bdd7c6416f5f88fe0583d3f72906816b09196329af0bf9e';
const LEN = 12921;
const PASSED = 13726139; // the block where referendum 41 passed
const ENACTED = 13726289; // the block where referendum 41 was dispatched
const BEFORE = 13726288; // the block before the dispatch, when the task and the preimage were stored
const BLOCKS = {
  [PASSED]: '0xf78e6b7d72ca0a454b569e247e87b1309a452c1bb0bacb56bbbf516a8bcbc8ad',
  [ENACTED]: '0xdabcee2355db30b5850f812649cade3a51c4219a0305062a758313f0bec6f5d4',
};
const TASK = '0x64656d6f6372616329'.padEnd(66, '0'); // the scheduler task id of referendum 41: "democrac" and 41
const DOT0 = '0x444f5430';
const NEXUS = { polkadot: 3367 };

const stop = (why) => { console.error('STOP:', why); process.exit(1); };
const text = (v) => (typeof v === 'string' ? v : JSON.stringify(v));
const expect = (what, got, want) => {
  console.log(what, text(got));
  if (JSON.stringify(got) !== JSON.stringify(want)) stop(`${what} is ${text(got)}, expected ${text(want)}`);
};
// A value the dispatch stored. It must be present, so a matching default does not pass.
const value = async (what, query, want) => {
  const v = await query;
  if (v.isNone) stop(`${what} is not set after the dispatch`);
  expect(what, v.unwrap().toJSON(), want);
};
// A node that prunes old state throws on reads at past blocks.
const archive = (where, e) => stop(`no state for ${where} on this node: use an archive node (${e.message})`);
const atBlock = async (api, n) => api.at(await api.rpc.chain.getBlockHash(n)).catch((e) => archive(`block #${n}`, e));

const pdx = await ApiPromise.create({ provider: new WsProvider(PDX), noInitWarn: true });
const fin = await pdx.rpc.chain.getHeader(await pdx.rpc.chain.getFinalizedHead());
if (fin.number.toNumber() < ENACTED) stop('this node has not finalized the dispatch block');
for (const n of [PASSED, ENACTED]) expect(`block #${n}`, (await pdx.rpc.chain.getBlockHash(n)).toHex(), BLOCKS[n]);

// 1. Referendum 41's task and the preimage it calls, read where both were stored.
const before = await atBlock(pdx, BEFORE);
const task = (await before.query.scheduler.agenda(ENACTED)).toJSON().find((t) => t?.maybeId === TASK);
if (!task) stop('the scheduler has no task for referendum 41 at #13,726,289');
expect('referendum 41 calls', task.call, { lookup: { hash: HASH, len: LEN } });
expect('referendum 41 origin', task.origin, { system: { root: null } });
const stored = await before.query.preimage.preimageFor([HASH, LEN]);
if (stored.isNone) stop('no preimage at #13,726,288');
const bytes = stored.unwrap();
if (bytes.length !== LEN) stop(`the preimage is ${bytes.length} bytes, not ${LEN}`);
if (before.registry.hash(bytes).toHex() !== HASH) stop('the preimage hash does not match');
const call = before.registry.createType('Call', bytes);
console.log(JSON.stringify(call.toHuman(), null, 2));
if ((await before.query.ismp.consensusStates(DOT0)).isSome) stop('DOT0 already had a client state before the dispatch');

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
const grandpa = (fn) => dot.rpc.state.call(`GrandpaApi_${fn}`, '0x', dotHash)
  .catch((e) => archive(`Polkadot block #${height}`, e));
if ((await grandpa('grandpa_authorities')).toHex() !== authorities.toHex()) stop('the GRANDPA authority list differs');
if (!dot.createType('u64', (await grandpa('current_set_id')).toU8a(true)).eq(setId)) stop('the GRANDPA set id differs');

// 4. The dispatch: its events in order, then each value stored after it.
const enacted = await atBlock(pdx, ENACTED);
const events = (await enacted.query.system.events())
  .map(({ event }) => event)
  .filter((e) => ['scheduler', 'utility', 'ismp', 'ismpGrandpa', 'ismpParams'].includes(e.section))
  .map((e) => `${e.section}.${e.method} ${JSON.stringify(e.data.toJSON())}`);
const item = 'utility.ItemCompleted []';
const record = [
  'ismpParams.CoprocessorSet [{"polkadot":3367}]', item,
  'ismpGrandpa.StateMachineAdded [[{"polkadot":3367}]]', item,
  'ismp.ConsensusClientCreated ["0x47524e50"]', item,
  'utility.BatchCompleted []',
  `scheduler.Dispatched [[${ENACTED},0],"${TASK}",{"ok":null}]`,
];
for (let i = 0; i < Math.max(events.length, record.length); i++) {
  expect(`event ${i + 1}`, events[i] ?? 'none', record[i] ?? 'none');
}
const state = await enacted.query.ismp.consensusStates(DOT0);
if (state.isNone || u8aToHex(state.unwrap()) !== u8aToHex(cs)) stop('the client state stored for DOT0 differs from the preimage');
await value('client', enacted.query.ismp.consensusStateClient(DOT0), '0x47524e50');
await value('unbonding', enacted.query.ismp.unbondingPeriod(DOT0), 2419200);
await value('challenge', enacted.query.ismp.challengePeriod({ stateId: NEXUS, consensusStateId: DOT0 }), 0);
await value('slot duration', enacted.query.ismpGrandpa.supportedStateMachines(NEXUS), 6000);
await value('coprocessor', enacted.query.ismpParams.coprocessor(), NEXUS);
console.log('OK: the blocks, the task, the preimage, the starting authority set, the events and the stored values all match');
await Promise.all([pdx.disconnect(), dot.disconnect()]);
```

It prints the two block hashes, the task's call and origin, and the three calls. Then it prints `starts at Polkadot block 34402610 0xd84f…46c2 set 3759 with 320 authorities, slot 6000 {"Polkadot":"3,367"}`, the eight events from `event 1 ismpParams.CoprocessorSet [{"polkadot":3367}]` to `event 8 scheduler.Dispatched` with `{"ok":null}`, the stored values `client 0x47524e50`, `unbonding 2419200`, `challenge 0`, `slot duration 6000` and `coprocessor {"polkadot":3367}`, and last `OK: the blocks, the task, the preimage, the starting authority set, the events and the stored values all match`. Tested on 24 Dec 2026 against `wss://rpc.polkadex.ee` and `wss://rpc.polkadot.io`. Against a Polkadot node that prunes old state it stops with `STOP: no state for Polkadot block #34402610 on this node: use an archive node` and the node's error.

## Tested before the vote

The same three calls went through a full rehearsal on a copy of mainnet: the Council motion, the Technical Committee fast track, the vote, and the dispatch as Root. All three calls applied, and the first finality update from Polkadot was then accepted. The batch was checked again against the live chain before it was submitted. This exact batch, with its Polkadot starting block, passed the same rehearsal on 21 Dec 2026.

## Switching it off

Root can switch it off again with two calls, `IsmpParams.set_coprocessor(None)` and `IsmpGrandpa.remove_state_machines([Polkadot(3367)])`. Both are in runtime 394 and accept only Root. After them, Polkadot finality updates no longer bring Hyperbridge's chain state to Polkadex, so no new messages from Hyperbridge can be proven here.
