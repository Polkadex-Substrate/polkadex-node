// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {StateMachine} from "@hyperbridge/core/libraries/StateMachine.sol";
import {PolkadexHyperFungibleToken as HFT} from "../src/PolkadexHyperFungibleToken.sol";
import {PolkadexWrappedHyperFungibleToken as WHFT} from "../src/PolkadexWrappedHyperFungibleToken.sol";

/// @notice Paid sends on existing token proxies: each proxy upgrades in place to our implementation through its
/// ProxyAdmin, with its daily cap set in the same transaction (upgradeAndCall with initializeDailyCap), and allows the
/// relayer right after, since the allowlist starts empty. Then each gets its fee and minimum send for sends to
/// Polkadex, the fee collector, the `data` cap and the pauser if one is given. It checks that the upstream slots,
/// owner, host, Polkadex peer, token supply and locked funds survive. A proxy that already has its daily cap cannot
/// take it this way again: its owner calls setDailyCap instead. Run as the ProxyAdmin owner. Without --broadcast it is
/// a dry run:
///     HFT_PROXY=0x... WHFT_PROXY=0x... RELAYER=0x... DAILY_CAP_TOKEN=... DAILY_CAP_WRAPPER=... \
///         forge script script/StageFees.s.sol --rpc-url <rpc> --sender <owner>
/// Env: HFT_PROXY, WHFT_PROXY and RELAYER (required), DAILY_CAP_TOKEN and DAILY_CAP_WRAPPER (required, the most each
/// pays out or mints per UTC day, in its own units, at least its minimum send), PAUSER (default none), FEE_COLLECTOR
/// (default the owner), HFT_FEE (default 6e18), WHFT_FEE (default 1e6), HFT_UNIT (default 1e6, 18 decimals here to
/// 12), WHFT_UNIT (default 1), MIN_SEND_TOKEN (default 1e18, 1 PDEX), MIN_SEND_WRAPPER (default 10000, 0.01 USDT),
/// MAX_DATA_LENGTH (default 0).
contract StageFees is Script {
    function run() external {
        address hft = vm.envAddress("HFT_PROXY");
        address payable whft = payable(vm.envAddress("WHFT_PROXY"));
        address relayer = vm.envAddress("RELAYER");
        uint256 hftCap = vm.envUint("DAILY_CAP_TOKEN");
        uint256 whftCap = vm.envUint("DAILY_CAP_WRAPPER");
        require(hftCap != 0 && whftCap != 0, "a daily cap of 0 pays out nothing");
        address pauser = vm.envOr("PAUSER", address(0));
        bytes memory polkadex = StateMachine.substrate(bytes4("PDEX"));
        address owner = admin(hft).owner();
        require(owner == msg.sender && admin(whft).owner() == owner, "run as the ProxyAdmin owner");
        address collector = vm.envOr("FEE_COLLECTOR", owner);
        uint256 hftFee = vm.envOr("HFT_FEE", uint256(6e18));
        uint256 whftFee = vm.envOr("WHFT_FEE", uint256(1e6));
        uint256 hftUnit = vm.envOr("HFT_UNIT", uint256(1e6));
        uint256 whftUnit = vm.envOr("WHFT_UNIT", uint256(1));
        uint256 hftMin = vm.envOr("MIN_SEND_TOKEN", uint256(1e18));
        uint256 whftMin = vm.envOr("MIN_SEND_WRAPPER", uint256(10000));
        require(hftCap >= hftMin && whftCap >= whftMin, "a daily cap is below its minimum send");
        uint256 maxDataLength = vm.envOr("MAX_DATA_LENGTH", uint256(0));
        IERC20 wrapped = IERC20(WHFT(whft).underlying());
        bytes32 hftKept = kept(hft, polkadex, IERC20(hft).totalSupply());
        bytes32 whftKept = kept(whft, polkadex, wrapped.balanceOf(whft));

        vm.startBroadcast();
        upgrade(hft, address(new HFT()), abi.encodeCall(HFT.initializeDailyCap, (hftCap)));
        HFT(hft).setRelayer(relayer, true); // the allowlist starts empty after the upgrade
        upgrade(whft, address(new WHFT()), abi.encodeCall(WHFT.initializeDailyCap, (whftCap)));
        WHFT(whft).setRelayer(relayer, true);
        HFT(hft).setFee(polkadex, hftFee, hftUnit);
        HFT(hft).setMinAmount(polkadex, hftMin);
        HFT(hft).setFeeCollector(collector);
        HFT(hft).setMaxDataLength(maxDataLength);
        WHFT(whft).setFee(polkadex, whftFee, whftUnit);
        WHFT(whft).setMinAmount(polkadex, whftMin);
        WHFT(whft).setFeeCollector(collector);
        WHFT(whft).setMaxDataLength(maxDataLength);
        if (pauser != address(0)) {
            HFT(hft).setPauser(pauser);
            WHFT(whft).setPauser(pauser);
        }
        vm.stopBroadcast();

        require(kept(hft, polkadex, IERC20(hft).totalSupply()) == hftKept, "token state changed");
        require(kept(whft, polkadex, wrapped.balanceOf(whft)) == whftKept, "wrapper state changed");
        require(HFT(hft).isRelayer(relayer) && WHFT(whft).isRelayer(relayer), "relayer not allowed");
        require(HFT(hft).minAmountOf(polkadex) == hftMin && WHFT(whft).minAmountOf(polkadex) == whftMin, "no minimum");
        require(HFT(hft).dailyCap() == hftCap && WHFT(whft).dailyCap() == whftCap, "daily cap not set");
        require(HFT(hft).pauser() == pauser && WHFT(whft).pauser() == pauser, "pauser not set");
        console.log("relayer allowed on both", relayer);
        report("token", hft, polkadex, IERC20(hft).totalSupply());
        report("wrapper", whft, polkadex, wrapped.balanceOf(whft));
    }

    function admin(address proxy) internal view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
    }

    function upgrade(address proxy, address implementation, bytes memory data) internal {
        admin(proxy).upgradeAndCall(ITransparentUpgradeableProxy(proxy), implementation, data);
    }

    /// What the upgrade must keep: the upstream slots 0-3, owner, host, Polkadex peer, and the supply or locked funds.
    function kept(address proxy, bytes memory polkadex, uint256 held) internal view returns (bytes32) {
        bytes32[4] memory upstream;
        for (uint256 i = 0; i < 4; i++) {
            upstream[i] = vm.load(proxy, bytes32(i));
        }
        HFT token = HFT(proxy); // owner, host and supportedChain have the same selectors on both contracts
        return keccak256(abi.encode(upstream, token.owner(), token.host(), token.supportedChain(polkadex), held));
    }

    function report(string memory name, address proxy, bytes memory polkadex, uint256 held) internal view {
        (bool set, uint256 fee, uint256 unit) = HFT(proxy).feeOf(polkadex);
        address implementation = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
        console.log(name, proxy);
        console.log("  implementation", implementation);
        console.log("  fee to Polkadex set", set, fee);
        console.log("  amount unit", unit);
        console.log("  minimum send", HFT(proxy).minAmountOf(polkadex));
        console.log("  daily cap", HFT(proxy).dailyCap());
        console.log("  pauser", HFT(proxy).pauser());
        console.log("  collector", HFT(proxy).feeCollector());
        console.log("  max data length", HFT(proxy).maxDataLength());
        console.log("  supply or locked, unchanged", held);
    }
}
