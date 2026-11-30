// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {Script, console} from "forge-std/Script.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {PolkadexHyperFungibleToken as HFT} from "../src/PolkadexHyperFungibleToken.sol";
import {PolkadexWrappedHyperFungibleToken as WHFT} from "../src/PolkadexWrappedHyperFungibleToken.sol";

/// @notice The Ethereum mainnet deployment, run by the deployer with their own key, so no key passes through anyone
/// else. In order:
///   1. the token implementation and its proxy, and the wrapper's if DEPLOY_WRAPPER is true, each proxy with its own
///      ProxyAdmin and initialized in its constructor, all owned by the deployer.
///   2. configure (host and dispatcher, and USDT for the wrapper), addChain (the Polkadex peer), setFee,
///      setFeeCollector and setRelayer, as the deployer.
///   3. transferOwnership to the Safe on each token and on each ProxyAdmin. Ownership is single step in both,
///      OwnableUpgradeable on the tokens and Ownable on the OpenZeppelin 5 ProxyAdmin: the new owner does not accept,
///      so the Safe signs nothing during the deployment. The ProxyAdmin's own renounceOwnership is left as is and is
///      never used. The tokens' renounceOwnership always reverts.
///   4. checks: the Safe owns the tokens and the ProxyAdmins, the relayer is allowed, and the fee, collector, host,
///      dispatcher, peer and USDT are set, with maxDataLength 0. Before --broadcast they run on the simulation.
/// Without --broadcast it is a dry run. To send, with gas limits from the chain's own estimate times 1.3 rather than
/// from forge's simulation (on Sepolia, deploying the code cost about 5 times the simulation):
///     forge script script/DeployMainnet.s.sol --rpc-url <ethereum rpc> --ledger --sender <deployer> \
///         --broadcast --slow --skip-simulation --gas-estimate-multiplier 130
/// (`--interactives 1` in place of `--ledger` asks for the key in the terminal). Afterwards the checks read back
/// from the chain, with the same environment:
///     forge script script/DeployMainnet.s.sol --sig "check(address,address)" <token> <wrapper or 0x0> --rpc-url <rpc>
/// Env, all required (USDT, WHFT_FEE and WHFT_UNIT only with the wrapper):
///   SAFE              the Safe that will own both tokens and both ProxyAdmins
///   RELAYER           the relayer allowed to deliver requests and submit timeouts
///   FEE_COLLECTOR     the account the bridge fees go to
///   ISMP_HOST         Hyperbridge's IsmpHost on this chain, from its official contract address list
///   CALL_DISPATCHER   Hyperbridge's CallDispatcher on this chain, from the same list
///   POLKADEX_CHAIN    Polkadex's state machine id, SUBSTRATE-PDEX
///   POLKADEX_PEER     the module id of the pallet on Polkadex, pall_hft as 0x70616c6c5f686674
///   HFT_NAME, HFT_SYMBOL  the token's name and symbol
///   HFT_FEE, HFT_UNIT     the token's fee for sends to Polkadex and its amount unit (1e6 from 18 decimals to 12)
///   DEPLOY_WRAPPER    true to deploy the USDT wrapper too
///   USDT              the ERC-20 the wrapper locks
///   WHFT_FEE, WHFT_UNIT   the wrapper's fee for sends to Polkadex, in USDT, and its amount unit
contract DeployMainnet is Script {
    struct Inputs {
        address safe;
        address relayer;
        address collector;
        address host;
        address dispatcher;
        bytes polkadex;
        bytes peer;
        string name;
        string symbol;
        uint256 hftFee;
        uint256 hftUnit;
        bool deployWrapper;
        address usdt;
        uint256 whftFee;
        uint256 whftUnit;
    }

    function run() external returns (address token, address wrapper) {
        Inputs memory i = inputs();
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        // 1. implementations and proxies, owned by the deployer until step 3
        token = proxy(address(new HFT()), deployer, abi.encodeCall(HFT.initialize, (i.name, i.symbol, deployer)));
        if (i.deployWrapper) {
            wrapper = proxy(address(new WHFT()), deployer, abi.encodeCall(WHFT.initialize, (deployer)));
        }
        // 2. host, peer, fee, collector and relayer
        HFT(token).configure(HFT.ConfigOptions({host: i.host, dispatcher: i.dispatcher}));
        settle(token, i, i.hftFee, i.hftUnit);
        if (i.deployWrapper) {
            WHFT.WrappedConfigOptions memory options =
                WHFT.WrappedConfigOptions({host: i.host, dispatcher: i.dispatcher, underlying: i.usdt, isWeth: false});
            WHFT(payable(wrapper)).configure(options);
            settle(wrapper, i, i.whftFee, i.whftUnit);
        }
        // 3. the Safe takes each token and its ProxyAdmin
        handOver(token, i.safe);
        if (i.deployWrapper) handOver(wrapper, i.safe);
        vm.stopBroadcast();
        // 4. checks
        check(token, wrapper);
        console.log("token", token, "ProxyAdmin", address(admin(token)));
        if (i.deployWrapper) console.log("wrapper", wrapper, "ProxyAdmin", address(admin(wrapper)));
    }

    /// Reads every check back, on the simulation or, after the broadcast, on the chain. `wrapper` is 0 without one.
    function check(address token, address wrapper) public view {
        Inputs memory i = inputs();
        checked(token, i, i.hftFee, i.hftUnit);
        require((wrapper != address(0)) == i.deployWrapper, "DEPLOY_WRAPPER and the wrapper address disagree");
        if (i.deployWrapper) {
            checked(wrapper, i, i.whftFee, i.whftUnit);
            require(WHFT(payable(wrapper)).underlying() == i.usdt, "wrapper underlying is not USDT");
            require(!WHFT(payable(wrapper)).isWeth(), "wrapper is set for WETH");
        }
        console.log("checks passed: the Safe owns everything, relayer, fees, collector, host, peer set, no data");
    }

    function inputs() internal view returns (Inputs memory i) {
        i.safe = contractAt("SAFE");
        i.relayer = vm.envAddress("RELAYER");
        i.collector = vm.envAddress("FEE_COLLECTOR");
        i.host = contractAt("ISMP_HOST");
        i.dispatcher = contractAt("CALL_DISPATCHER");
        i.polkadex = bytes(vm.envString("POLKADEX_CHAIN"));
        i.peer = vm.envBytes("POLKADEX_PEER");
        i.name = vm.envString("HFT_NAME");
        i.symbol = vm.envString("HFT_SYMBOL");
        i.hftFee = vm.envUint("HFT_FEE");
        i.hftUnit = vm.envUint("HFT_UNIT");
        i.deployWrapper = vm.envBool("DEPLOY_WRAPPER");
        if (i.deployWrapper) {
            i.usdt = contractAt("USDT");
            i.whftFee = vm.envUint("WHFT_FEE");
            i.whftUnit = vm.envUint("WHFT_UNIT");
        }
        require(i.relayer != address(0) && i.collector != address(0), "RELAYER and FEE_COLLECTOR must be set");
        require(i.polkadex.length > 0 && i.peer.length > 0, "POLKADEX_CHAIN and POLKADEX_PEER must be set");
    }

    /// The address in `name`, which must hold code on this chain: a typo or an account on another chain fails here.
    function contractAt(string memory name) internal view returns (address account) {
        account = vm.envAddress(name);
        require(account.code.length > 0, string.concat(name, " has no code on this chain"));
    }

    /// A proxy of `implementation` with its own ProxyAdmin owned by `owner`, initialized in the same transaction.
    function proxy(address implementation, address owner, bytes memory init) internal returns (address) {
        return address(new TransparentUpgradeableProxy(implementation, owner, init));
    }

    /// The Polkadex peer, the fee and unit, the collector and the relayer (same selectors on both contracts).
    function settle(address token, Inputs memory i, uint256 fee, uint256 unit) internal {
        HFT(token).addChain(i.polkadex, i.peer);
        HFT(token).setFee(i.polkadex, fee, unit);
        HFT(token).setFeeCollector(i.collector);
        HFT(token).setRelayer(i.relayer, true);
    }

    /// The Safe takes the token and its ProxyAdmin in one step each, with no signature of its own.
    function handOver(address token, address safe) internal {
        HFT(token).transferOwnership(safe);
        admin(token).transferOwnership(safe);
    }

    function admin(address token) internal view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(token, ERC1967Utils.ADMIN_SLOT)))));
    }

    /// The checks one token must pass (same selectors on both contracts).
    function checked(address token, Inputs memory i, uint256 fee, uint256 unit) internal view {
        HFT t = HFT(token);
        (bool set, uint256 setFee, uint256 setUnit) = t.feeOf(i.polkadex);
        require(t.owner() == i.safe && admin(token).owner() == i.safe, "the Safe does not own the token and its admin");
        require(t.isRelayer(i.relayer), "relayer not allowed");
        require(set && setFee == fee && setUnit == unit, "fee or unit not set");
        require(t.feeCollector() == i.collector, "fee collector not set");
        require(t.host() == i.host && t.dispatcher() == i.dispatcher, "host or dispatcher not set");
        require(keccak256(t.supportedChain(i.polkadex)) == keccak256(i.peer), "Polkadex peer not set");
        require(t.maxDataLength() == 0, "maxDataLength is not 0");
    }
}
