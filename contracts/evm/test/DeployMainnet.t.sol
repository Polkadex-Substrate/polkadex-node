// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {Test} from "forge-std/Test.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {StateMachine} from "@hyperbridge/core/libraries/StateMachine.sol";
import {PolkadexHyperFungibleToken} from "../src/PolkadexHyperFungibleToken.sol";
import {DeployMainnet} from "../script/DeployMainnet.s.sol";
import {MainnetChecks} from "../script/MainnetChecks.sol";
import {VerifyMainnet} from "../script/VerifyMainnet.s.sol";

/// Code for a mock Safe's singleton to point at.
contract MockSingleton {}

/// Reads and checks the deployment's inputs only, so an input can be shown to pass without deploying anything.
contract InputsCheck is MainnetChecks {
    function run() external view {
        inputs();
    }
}

/// A stand in for the council Safe: like a Safe proxy it keeps its singleton in its first slot, then its owners,
/// threshold and nonce.
contract MockSafe {
    address internal singleton;
    address[] internal owners;
    uint256 internal threshold;
    uint256 public nonce;

    constructor(address singleton_, address[] memory owners_, uint256 threshold_, uint256 nonce_) {
        singleton = singleton_;
        owners = owners_;
        threshold = threshold_;
        nonce = nonce_;
    }

    function getThreshold() external view returns (uint256) {
        return threshold;
    }

    function getOwners() external view returns (address[] memory) {
        return owners;
    }
}

/// DeployMainnet on a fork of Ethereum mainnet, against Hyperbridge's published IsmpHost and CallDispatcher and USDT,
/// run as the launch runs it: phase 1 the wrapper alone, phase 2 the token alone against the same Safe, each followed
/// by VerifyMainnet. Each run refuses a Safe that is not 3 of 5 with the expected owners and a proof of life and
/// inputs it cannot trust, among them a minimum send that is missing, zero, uneven, below the minimum on Polkadex or
/// over 100 times it, a daily cap that is missing, zero or below the minimum send, and a pauser that is not
/// checksummed or is the Safe singleton, and reads only its own inputs. Both flags false, or both true, are refused.
/// VerifyMainnet fails on another minimum, daily cap or pauser and once a ProxyAdmin is left outside the Safe. The
/// daily caps here are synthetic. Skipped unless MAINNET_RPC_URL is set, and expects MIN_SEND_TOKEN, MIN_SEND_WRAPPER,
/// DAILY_CAP_TOKEN and DAILY_CAP_WRAPPER unset in the environment. One test only, as the scripts read the process
/// environment.
contract DeployMainnetTest is Test {
    address internal constant ISMP_HOST = 0x620128E2B19193d6Bd244a3AC8D3bBa0541B19c3;
    address internal constant CALL_DISPATCHER = 0xE2C7e576E26E0bE7aC97c6fE925bcDAbD87c4bEd;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    bool internal forked;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        forked = bytes(rpc).length > 0;
        if (forked) vm.createSelectFork(rpc);
    }

    function test_Fork_DeployPhasesCheckSafeAndInputsThenVerify() public {
        vm.skip(!forked);
        address singleton = address(new MockSingleton());
        address[] memory owners = new address[](5);
        address[] memory others = new address[](5);
        for (uint256 k = 0; k < owners.length; k++) {
            owners[k] = makeAddr(string.concat("owner ", vm.toString(k)));
            others[k] = k == 4 ? makeAddr("someone else") : owners[k];
        }
        setInputs(owners);
        DeployMainnet deployment = new DeployMainnet();
        VerifyMainnet verifier = new VerifyMainnet();
        InputsCheck check = new InputsCheck();
        MockSafe safe = new MockSafe(singleton, owners, 3, 1);

        // both flags false, or both true: refused by the deployment and by VerifyMainnet
        string memory oneFlag = "set exactly one of DEPLOY_TOKEN and DEPLOY_WRAPPER to true";
        flags(false, false);
        refused(deployment, safe, oneFlag);
        vm.expectRevert(bytes(oneFlag));
        verifier.run();
        flags(true, true);
        refused(deployment, safe, oneFlag);
        vm.expectRevert(bytes(oneFlag));
        verifier.run();

        // phase 1, the wrapper alone: the Safe and the inputs are checked, the token's inputs are not read
        flags(false, true);
        refused(deployment, safe, "MIN_SEND_WRAPPER is missing or zero"); // not set yet
        vm.expectRevert(bytes("MIN_SEND_WRAPPER is missing or zero"));
        verifier.run();
        vm.setEnv("MIN_SEND_WRAPPER", "10000"); // 0.01 USDT
        refused(deployment, safe, "DAILY_CAP_WRAPPER is missing or zero"); // not set yet
        vm.setEnv("DAILY_CAP_WRAPPER", "123456000"); // 123.456 USDT
        refusedInput(deployment, safe, "DAILY_CAP_WRAPPER", "0", "DAILY_CAP_WRAPPER is missing or zero");
        refusedInput(deployment, safe, "DAILY_CAP_WRAPPER", "9999", "DAILY_CAP_WRAPPER is below the minimum send");
        refusedInput(deployment, safe, "MIN_SEND_WRAPPER", "0", "MIN_SEND_WRAPPER is missing or zero");
        refusedInput(deployment, safe, "MIN_SEND_WRAPPER", "1", "MIN_SEND_WRAPPER is below the minimum on Polkadex");
        refusedInput(deployment, safe, "MIN_SEND_WRAPPER", "9999", "MIN_SEND_WRAPPER is below the minimum on Polkadex");
        string memory wrapperOver = "MIN_SEND_WRAPPER is over 100 times the minimum on Polkadex";
        refusedInput(deployment, safe, "MIN_SEND_WRAPPER", "1000001", wrapperOver);
        passes(check, "MIN_SEND_WRAPPER", "1000000"); // 100 times the minimum, the upper bound
        passes(check, "MIN_SEND_WRAPPER", "10000"); // the minimum itself, the lower bound
        refused(deployment, new MockSafe(singleton, owners, 2, 1), "the Safe's threshold is not 3");
        refused(deployment, new MockSafe(singleton, others, 3, 1), "a Safe owner is not in SAFE_OWNERS");
        refused(deployment, new MockSafe(singleton, owners, 3, 0), "the Safe has not executed its proof of life yet");
        refused(deployment, new MockSafe(address(0), owners, 3, 1), "SAFE is not a Safe proxy");
        refusedInput(
            deployment, safe, "RELAYER", vm.toLowercase(vm.toString(makeAddr("relayer"))), "RELAYER is not checksummed"
        );
        refusedInput(
            deployment, safe, "FEE_COLLECTOR", vm.toString(singleton), "RELAYER or FEE_COLLECTOR is the Safe singleton"
        );
        refusedInput(
            deployment, safe, "PAUSER", vm.toLowercase(vm.toString(makeAddr("pauser"))), "PAUSER is not checksummed"
        );
        refusedInput(deployment, safe, "PAUSER", vm.toString(singleton), "PAUSER is the Safe singleton");
        refusedInput(deployment, safe, "POLKADEX_PEER", "0x70616c6c5f686675", "POLKADEX_PEER is not pall_hft");
        refusedInput(deployment, safe, "WHFT_UNIT", "1000000", "WHFT_UNIT does not match USDT's decimals");
        unused(["HFT_NAME", "HFT_SYMBOL", "HFT_FEE", "HFT_UNIT", "MIN_SEND_TOKEN", "DAILY_CAP_TOKEN"]);
        (address token, address wrapper) = deployment.run();
        assertEq(token, address(0));
        assertEq(minAmountOf(wrapper), 10000);
        assertEq(PolkadexHyperFungibleToken(wrapper).dailyCap(), 123456000);
        assertEq(PolkadexHyperFungibleToken(wrapper).pauser(), makeAddr("pauser"));
        vm.setEnv("WRAPPER", vm.toString(wrapper));
        verifier.run();
        vm.setEnv("MIN_SEND_WRAPPER", "20000"); // VerifyMainnet holds the chain to the expected minimum
        vm.expectRevert(bytes("minimum send not set"));
        verifier.run();
        vm.setEnv("MIN_SEND_WRAPPER", "10000");
        refusedByVerify(verifier, "DAILY_CAP_WRAPPER", "123456001", "daily cap not set");
        refusedByVerify(verifier, "PAUSER", vm.toString(makeAddr("another pauser")), "pauser not set");

        // phase 2 later, the token alone, against the same Safe with its proof of life already done
        setInputs(owners);
        vm.setEnv("MIN_SEND_TOKEN", "1000000000000000000"); // 1 PDEX
        vm.setEnv("DAILY_CAP_TOKEN", "12345000000000000000000"); // 12,345 PDEX
        flags(true, false);
        refused(deployment, new MockSafe(singleton, owners, 3, 0), "the Safe has not executed its proof of life yet");
        refusedInput(deployment, safe, "HFT_UNIT", "1", "HFT_UNIT is not 1e6");
        refusedInput(deployment, safe, "MIN_SEND_TOKEN", "0", "MIN_SEND_TOKEN is missing or zero");
        refusedInput(
            deployment, safe, "MIN_SEND_TOKEN", "1000000000000000001", "MIN_SEND_TOKEN is not a multiple of the unit"
        );
        string memory below = "MIN_SEND_TOKEN is below the minimum on Polkadex";
        refusedInput(deployment, safe, "MIN_SEND_TOKEN", "1000000000000", below); // 1 PDEX in 12 decimals, a slip
        refusedInput(deployment, safe, "MIN_SEND_TOKEN", "999999999999000000", below); // 1 PDEX less one unit
        string memory over = "MIN_SEND_TOKEN is over 100 times the minimum on Polkadex";
        refusedInput(deployment, safe, "MIN_SEND_TOKEN", "100000000000001000000", over); // 100 PDEX and one unit
        passes(check, "MIN_SEND_TOKEN", "100000000000000000000"); // 100 PDEX, the upper bound
        passes(check, "MIN_SEND_TOKEN", "1000000000000000000"); // 1 PDEX, the lower bound
        refusedInput(deployment, safe, "DAILY_CAP_TOKEN", "0", "DAILY_CAP_TOKEN is missing or zero");
        string memory capBelow = "DAILY_CAP_TOKEN is below the minimum send";
        refusedInput(deployment, safe, "DAILY_CAP_TOKEN", "999999999999000000", capBelow); // 1 PDEX less one unit
        passes(check, "DAILY_CAP_TOKEN", "1000000000000000000"); // the minimum send, the lower bound
        vm.setEnv("DAILY_CAP_TOKEN", "12345000000000000000000");
        unused(["USDT", "WHFT_FEE", "WHFT_UNIT", "WRAPPER", "MIN_SEND_WRAPPER", "DAILY_CAP_WRAPPER"]);
        (token, wrapper) = deployment.run();
        assertEq(wrapper, address(0));
        assertEq(minAmountOf(token), 1e18);
        assertEq(PolkadexHyperFungibleToken(token).dailyCap(), 12345e18);
        assertEq(PolkadexHyperFungibleToken(token).pauser(), makeAddr("pauser"));
        vm.setEnv("TOKEN", vm.toString(token));
        verifier.run();
        refusedByVerify(verifier, "DAILY_CAP_TOKEN", "12345000000000000000001", "daily cap not set");

        // a run that stopped before its last transferOwnership leaves a ProxyAdmin outside the Safe
        ProxyAdmin tokenAdmin = ProxyAdmin(address(uint160(uint256(vm.load(token, ERC1967Utils.ADMIN_SLOT)))));
        address elsewhere = makeAddr("deployer");
        vm.prank(address(safe));
        tokenAdmin.transferOwnership(elsewhere);
        vm.expectRevert(bytes("the Safe does not own a ProxyAdmin"));
        verifier.run();
    }

    /// `value` for the input `name` passes every input check, and stays set.
    function passes(InputsCheck check, string memory name, string memory value) internal {
        vm.setEnv(name, value);
        check.run();
    }

    /// The deployment refuses `safe` with `reason`, before it sends anything.
    function refused(DeployMainnet deployment, MockSafe safe, string memory reason) internal {
        vm.setEnv("SAFE", vm.toString(address(safe)));
        vm.expectRevert(bytes(reason));
        deployment.run();
    }

    /// VerifyMainnet fails with `reason` while the input `name` is `value`, then the input is put back.
    function refusedByVerify(VerifyMainnet verifier, string memory name, string memory value, string memory reason)
        internal
    {
        string memory kept = vm.envString(name);
        vm.setEnv(name, value);
        vm.expectRevert(bytes(reason));
        verifier.run();
        vm.setEnv(name, kept);
    }

    /// With the right Safe, the deployment refuses `value` for the input `name` with `reason`, then the input is put back.
    function refusedInput(
        DeployMainnet deployment,
        MockSafe safe,
        string memory name,
        string memory value,
        string memory reason
    ) internal {
        string memory kept = vm.envString(name);
        vm.setEnv(name, value);
        refused(deployment, safe, reason);
        vm.setEnv(name, kept);
    }

    function flags(bool token, bool wrapper) internal {
        vm.setEnv("DEPLOY_TOKEN", token ? "true" : "false");
        vm.setEnv("DEPLOY_WRAPPER", wrapper ? "true" : "false");
    }

    /// Inputs this run must not read: reading one would revert.
    function unused(string[6] memory names) internal {
        for (uint256 k = 0; k < names.length; k++) {
            vm.setEnv(names[k], "unused");
        }
    }

    /// The minimum send to Polkadex a deployed token or wrapper holds.
    function minAmountOf(address token) internal view returns (uint256) {
        return PolkadexHyperFungibleToken(token).minAmountOf(StateMachine.substrate(bytes4("PDEX")));
    }

    /// The deployment's environment apart from the two flags, with synthetic owners, relayer, collector and fees.
    function setInputs(address[] memory owners) internal {
        string memory list = vm.toString(owners[0]);
        for (uint256 k = 1; k < owners.length; k++) {
            list = string.concat(list, ",", vm.toString(owners[k]));
        }
        vm.setEnv("SAFE_OWNERS", list);
        vm.setEnv("RELAYER", vm.toString(makeAddr("relayer")));
        vm.setEnv("FEE_COLLECTOR", vm.toString(makeAddr("collector")));
        vm.setEnv("PAUSER", vm.toString(makeAddr("pauser")));
        vm.setEnv("ISMP_HOST", vm.toString(ISMP_HOST));
        vm.setEnv("CALL_DISPATCHER", vm.toString(CALL_DISPATCHER));
        vm.setEnv("POLKADEX_PEER", "0x70616c6c5f686674");
        vm.setEnv("HFT_NAME", "Polkadex");
        vm.setEnv("HFT_SYMBOL", "PDEX");
        vm.setEnv("HFT_FEE", "6000000000000000000");
        vm.setEnv("HFT_UNIT", "1000000");
        vm.setEnv("USDT", vm.toString(USDT));
        vm.setEnv("WHFT_FEE", "1000000");
        vm.setEnv("WHFT_UNIT", "1");
    }
}
