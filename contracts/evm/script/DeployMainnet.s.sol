// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {PolkadexHyperFungibleToken as HFT} from "../src/PolkadexHyperFungibleToken.sol";
import {PolkadexWrappedHyperFungibleToken as WHFT} from "../src/PolkadexWrappedHyperFungibleToken.sol";
import {MainnetChecks} from "./MainnetChecks.sol";

/// @notice The Ethereum mainnet deployment, run by the deployer with their own key, so no key passes through anyone
/// else. Before it sends anything it checks every input (see MainnetChecks) and the Safe: threshold 3, exactly the
/// five SAFE_OWNERS, and a nonce of at least 1. That nonce is the proof of life. Before the deployment the owners
/// sign and execute one transaction of zero value from the Safe to itself, which shows the Safe works with these
/// owners. It is the one Safe signing round. The deployment itself needs no Safe signature. The launch runs twice
/// against the same Safe: phase 1 the USDT wrapper alone (DEPLOY_TOKEN false, DEPLOY_WRAPPER true), phase 2 later
/// the PDEX token alone (DEPLOY_TOKEN true, DEPLOY_WRAPPER false). Exactly one flag is true, so a flag left over from
/// the other phase cannot deploy a second live copy. Each run checks the Safe and its inputs, reads only the inputs of
/// what it deploys, and hands over and checks only that. Then, in order:
///   1. the token implementation and its proxy if DEPLOY_TOKEN is true, and the wrapper's if DEPLOY_WRAPPER is true,
///      each proxy with its own ProxyAdmin and initialized in its constructor with its daily cap, all owned by the
///      deployer.
///   2. configure (host and dispatcher, and USDT for the wrapper), addChain (the Polkadex peer), setFee,
///      setMinAmount, setFeeCollector, setRelayer and setPauser, as the deployer, so the Safe signs nothing for them
///      either.
///   3. transferOwnership to the Safe on each token and on each ProxyAdmin. Ownership is single step in both,
///      OwnableUpgradeable on the tokens and Ownable on the OpenZeppelin 5 ProxyAdmin: the new owner does not accept,
///      so the Safe signs nothing here. The ProxyAdmin's own renounceOwnership is left as is and is never used. The
///      tokens' renounceOwnership always reverts.
///   4. the checks of VerifyMainnet, on the simulation.
/// Without --broadcast it is a dry run. To send, with gas limits from the chain's own estimate times 1.3 rather than
/// from forge's simulation (on Sepolia, deploying the code cost about 5 times the simulation):
///     forge script script/DeployMainnet.s.sol --rpc-url <ethereum rpc> --ledger --sender <deployer> \
///         --broadcast --slow --skip-simulation --gas-estimate-multiplier 130
/// (`--interactives 1` in place of `--ledger` asks for the key in the terminal). If the run stops part way, for
/// example before its last transferOwnership, send the same command again from the same directory with --resume
/// added: forge sends only what is left and deploys nothing twice. Then run VerifyMainnet with the same flags, and
/// TOKEN, WRAPPER or both. Nothing goes ahead on Polkadex until it passes.
/// Env, all required (the HFT_ inputs, MIN_SEND_TOKEN and the DAILY_CAP_TOKEN inputs only with the token, USDT, the
/// WHFT_ inputs, MIN_SEND_WRAPPER and the DAILY_CAP_WRAPPER inputs only with the wrapper), every address EIP-55
/// checksummed:
///   DEPLOY_TOKEN      true to deploy the PDEX token (phase 2)
///   DEPLOY_WRAPPER    true to deploy the USDT wrapper (phase 1). Exactly one of the two must be true.
///   SAFE              the 3 of 5 Safe that will own what is deployed and its ProxyAdmins
///   SAFE_OWNERS       its five owners, comma separated without spaces
///   RELAYER           the relayer allowed to deliver requests and submit timeouts
///   FEE_COLLECTOR     the account the bridge fees go to
///   PAUSER            the one account besides the Safe that can pause, and do nothing else: unpausing needs the Safe.
///                     A key of its own, not RELAYER, FEE_COLLECTOR or SAFE
///   ISMP_HOST         Hyperbridge's IsmpHost on Ethereum, from its official contract address list (must be EVM-1's)
///   CALL_DISPATCHER   Hyperbridge's CallDispatcher on Ethereum, from the same list
///   POLKADEX_PEER     the module id of the pallet on Polkadex, pall_hft as 0x70616c6c5f686674
///   HFT_NAME, HFT_SYMBOL  the token's name and symbol
///   HFT_FEE, HFT_UNIT     the token's fee for sends to Polkadex and its amount unit, 1e6 (18 decimals here, 12 there)
///   MIN_SEND_TOKEN    the smallest token send to Polkadex, in its own units, a multiple of HFT_UNIT from 1 PDEX,
///                     PDEX's existential deposit there, to 100 PDEX: 1 PDEX is 1000000000000000000
///   DAILY_CAP_TOKEN   the most the token mints per UTC day, deliveries and timeout refunds together, in its own
///                     units, at least MIN_SEND_TOKEN
///   DAILY_CAP_TOKEN_WHOLE   the same cap in whole PDEX, at most 100,000 (DAILY_CAP_CEILING_TOKEN), so a slip in the
///                     decimals fails
///   USDT              the ERC-20 the wrapper locks
///   WHFT_FEE, WHFT_UNIT   the wrapper's fee for sends to Polkadex, in USDT, and its amount unit, 1 for USDT
///   MIN_SEND_WRAPPER  the smallest wrapper send to Polkadex, in USDT units, a multiple of WHFT_UNIT from 0.01 USDT,
///                     its minimum balance there, to 1 USDT: 0.01 USDT is 10000
///   DAILY_CAP_WRAPPER the most the wrapper pays out per UTC day, deliveries and timeout refunds together, in USDT
///                     units, at least MIN_SEND_WRAPPER
///   DAILY_CAP_WRAPPER_WHOLE the same cap in whole USDT, at most 100,000 (DAILY_CAP_CEILING_WRAPPER), so a slip in
///                     the decimals fails
contract DeployMainnet is MainnetChecks {
    function run() external returns (address token, address wrapper) {
        Inputs memory i = inputs();
        checkSafe(i); // before anything is sent
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        // 1. implementations and proxies, owned by the deployer until step 3
        if (i.deployToken) {
            bytes memory init = abi.encodeCall(HFT.initialize, (i.name, i.symbol, deployer, i.hftCap));
            token = proxy(address(new HFT()), deployer, init);
        }
        if (i.deployWrapper) {
            wrapper = proxy(address(new WHFT()), deployer, abi.encodeCall(WHFT.initialize, (deployer, i.whftCap)));
        }
        // 2. host, peer, fee, minimum send, collector, relayer and pauser
        if (i.deployToken) {
            HFT(token).configure(HFT.ConfigOptions({host: i.host, dispatcher: i.dispatcher}));
            settle(token, i, i.hftFee, i.hftUnit, i.hftMin);
        }
        if (i.deployWrapper) {
            WHFT.WrappedConfigOptions memory options =
                WHFT.WrappedConfigOptions({host: i.host, dispatcher: i.dispatcher, underlying: i.usdt, isWeth: false});
            WHFT(payable(wrapper)).configure(options);
            settle(wrapper, i, i.whftFee, i.whftUnit, i.whftMin);
        }
        // 3. the Safe takes each deployed token and its ProxyAdmin
        if (i.deployToken) handOver(token, i.safe);
        if (i.deployWrapper) handOver(wrapper, i.safe);
        vm.stopBroadcast();
        // 4. checks, which list every address checked
        verify(i, token, wrapper);
    }

    /// A proxy of `implementation` with its own ProxyAdmin owned by `owner`, initialized in the same transaction.
    function proxy(address implementation, address owner, bytes memory init) internal returns (address) {
        return address(new TransparentUpgradeableProxy(implementation, owner, init));
    }

    /// The Polkadex peer, the fee and unit, the minimum send, the collector, the relayer and the pauser (same
    /// selectors on both).
    function settle(address token, Inputs memory i, uint256 fee, uint256 unit, uint256 min) internal {
        HFT(token).addChain(i.polkadex, i.peer);
        HFT(token).setFee(i.polkadex, fee, unit);
        HFT(token).setMinAmount(i.polkadex, min);
        HFT(token).setFeeCollector(i.collector);
        HFT(token).setRelayer(i.relayer, true);
        HFT(token).setPauser(i.pauser);
    }

    /// The Safe takes the token and its ProxyAdmin in one step each, with no signature of its own.
    function handOver(address token, address safe) internal {
        HFT(token).transferOwnership(safe);
        admin(token).transferOwnership(safe);
    }
}
