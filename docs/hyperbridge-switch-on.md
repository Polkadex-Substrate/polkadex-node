# Hyperbridge to Polkadex: the vote to switch it on

This proposal turns on message delivery from Hyperbridge to Polkadex. It does not change any runtime code. The code came in runtime 394, live since 19 Nov 2026 ([#29](https://github.com/Polkadex-Substrate/polkadex-node/pull/29), [#30](https://github.com/Polkadex-Substrate/polkadex-node/pull/30)). The proposal only sets three values in the pallets that runtime 394 added.

## What it sets

One `Utility.batch_all` call, dispatched as Root 150 blocks after the vote passes:

1. `IsmpParams.set_coprocessor(Some(Polkadot(3367)))`. Hyperbridge Nexus, parachain 3367 on Polkadot, becomes the coprocessor that Polkadex accepts messages through.
2. `IsmpGrandpa.add_state_machines([{ Polkadot(3367), slot_duration: 6000 }])`. Polkadex starts following Hyperbridge's chain.
3. `Ismp.create_consensus_client(...)`. A Polkadot finality (GRANDPA) light client with client id `GRNP` and state id `DOT0`. It starts from Polkadot block #34,402,610 (`0xd84f59fc9318df12b5230f209c4f51da11d87960f6919804d1e3ae20e0e146c2`), validator set 3759 with 320 validators. Unbonding period 2,419,200 s (28 days). Challenge period 0 for parachain 3367.

## The preimage

- Hash: `0xc8b3e907ca4f5bdb9bdd7c6416f5f88fe0583d3f72906816b09196329af0bf9e`
- Length: 12,921 bytes
- Noted at block #13,724,764

## Check it yourself

Read the preimage from chain storage and decode it. With Node 22 and `@polkadot/api`:

```js
import { ApiPromise, WsProvider } from '@polkadot/api';

const HASH = '0xc8b3e907ca4f5bdb9bdd7c6416f5f88fe0583d3f72906816b09196329af0bf9e';
const api = await ApiPromise.create({ provider: new WsProvider('wss://YOUR_POLKADEX_RPC') });
const bytes = (await api.query.preimage.preimageFor([HASH, 12921])).unwrap();
console.log('hash matches:', api.registry.hash(bytes).toHex() === HASH);
console.log(JSON.stringify(api.createType('Call', bytes).toHuman(), null, 2));
await api.disconnect();
```

The output shows the three calls above. The Polkadot block hash at #34,402,610 can be compared on any Polkadot node.

## Tested before the vote

The same three calls went through a full rehearsal on a copy of mainnet: the Council motion, the Technical Committee fast track, the vote, and the dispatch as Root. All three calls applied, and the first finality update from Polkadot was then accepted. The final batch was checked again against the live chain before it was submitted. This exact batch, with its Polkadot starting block, passed the same rehearsal on 21 Dec 2026.
