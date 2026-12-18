# Hyperbridge to Polkadex: the vote to switch it on

This proposal turns on message delivery from Hyperbridge to Polkadex. It does not change any runtime code. The code came in runtime 394, live since 19 Nov 2026 ([#29](https://github.com/Polkadex-Substrate/polkadex-node/pull/29), [#30](https://github.com/Polkadex-Substrate/polkadex-node/pull/30)). The proposal only sets three values in the pallets that runtime 394 added.

## What it sets

One `Utility.batch_all` call, dispatched as Root 150 blocks after the vote passes:

1. `IsmpParams.set_coprocessor(Some(Polkadot(3367)))`. Hyperbridge Nexus, parachain 3367 on Polkadot, becomes the coprocessor that Polkadex accepts messages through.
2. `IsmpGrandpa.add_state_machines([{ Polkadot(3367), slot_duration: 6000 }])`. Polkadex starts following Hyperbridge's chain.
3. `Ismp.create_consensus_client(...)`. A Polkadot finality (GRANDPA) light client with client id `GRNP` and state id `DOT0`. It starts from Polkadot block #34,360,687 (`0x072e452b8a5395e6af8d7fee0fd28ac2ccd00a7fc437006be67e226b3717fd7e`), validator set 3755 with 320 validators. Unbonding period 2,419,200 s (28 days). Challenge period 0 for parachain 3367.

## The preimage

- Hash: `0x79fdd7e3caa7eb5a8e7dae795cb122545e8bc4bc04efb1b391f90a8ed81b1d10`
- Length: 12,921 bytes
- Noted at block #13,697,456

## Check it yourself

Read the preimage from chain storage and decode it. With Node 22 and `@polkadot/api`:

```js
import { ApiPromise, WsProvider } from '@polkadot/api';

const HASH = '0x79fdd7e3caa7eb5a8e7dae795cb122545e8bc4bc04efb1b391f90a8ed81b1d10';
const api = await ApiPromise.create({ provider: new WsProvider('wss://YOUR_POLKADEX_RPC') });
const bytes = (await api.query.preimage.preimageFor([HASH, 12921])).unwrap();
console.log('hash matches:', api.registry.hash(bytes).toHex() === HASH);
console.log(JSON.stringify(api.createType('Call', bytes).toHuman(), null, 2));
await api.disconnect();
```

The output shows the three calls above. The Polkadot block hash at #34,360,687 can be compared on any Polkadot node.

## Tested before the vote

The same three calls went through a full rehearsal on a copy of mainnet: the Council motion, the Technical Committee fast track, the vote, and the dispatch as Root. All three calls applied, and the first finality update from Polkadot was then accepted. The final batch was checked again against the live chain before it was submitted. This exact batch, with its Polkadot starting block, passed the same rehearsal on 18 Dec 2026.
