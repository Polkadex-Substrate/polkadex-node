// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {IncomingPostRequest, PostRequestTimeout} from "@hyperbridge/core/interfaces/IApp.sol";
import {StateCommitment, StateMachineHeight} from "@hyperbridge/core/interfaces/IConsensusV2.sol";
import {
    Message,
    PostRequest,
    PostRequestLeaf,
    PostRequestMessage,
    Proof
} from "@hyperbridge/core/libraries/Message.sol";
import {DailyCap} from "../src/DailyCap.sol";
import {PolkadexHyperFungibleToken as HFT} from "../src/PolkadexHyperFungibleToken.sol";
import {PolkadexWrappedHyperFungibleToken as WHFT} from "../src/PolkadexWrappedHyperFungibleToken.sol";
import {TestUSDT} from "../src/TestUSDT.sol";
import {FeeMetadata, ForkBranch, HostParams, IEvmHost} from "./ForkRelayers.t.sol";

/// The host's handler: it checks requests against a state commitment, then has the host deliver them.
interface IHandler {
    function handlePostRequests(address host, PostRequestMessage calldata request) external;
}

/// The host's next request nonce, and how the handler stores a state commitment once a consensus proof checks out.
interface IHostState {
    function nonce() external view returns (uint256);
    function storeStateMachineCommitment(StateMachineHeight memory height, StateCommitment memory commitment) external;
}

/// On a fork of a live chain, with the deployed proxies upgraded to this branch, a daily cap of 10 units and a pauser:
/// what the real host and its handler do when the cap or a pause refuses a delivery or a timeout refund. Deliveries go
/// through the handler, each against a state commitment stored for it alone on the fork. Refunds are of real sends,
/// through the host as the handler hands them over once their proof checks out. Refused, a delivery leaves no receipt
/// and a refund is put back with its fee, and neither reverts. The same request with the same proof is delivered on
/// the next UTC day, or once the owner unpauses, and the refund goes through then, its fee back to the sender.
/// Skipped unless FORK_RPC_URL is set. Env as ForkRelayersTest: FORK_RPC_URL, FORK_RELAYER (allowed on the proxies),
/// HFT_PROXY and WHFT_PROXY (each optional). On a chain with no proxies yet, Ethereum mainnet among them, FORK_HOST
/// names the host to deploy a fresh proxy on in place of each one not given, with its daily cap in initialize, and
/// FORK_UNDERLYING the ERC-20 a fresh wrapper locks (a new 6-decimal test token if unset). A fresh proxy allows
/// FORK_RELAYER, or a relayer of its own if that is unset.
contract ForkDailyCapTest is ForkBranch {
    using SafeERC20 for IERC20;

    /// The relayer fee each send pays in the host's fee token, which the host refunds with its timeout.
    uint256 internal constant RELAYER_FEE = 1e17;
    address internal recipient = makeAddr("recipient");
    address internal sender = makeAddr("sender");
    address internal pauser = makeAddr("pauser");
    address internal relayer = vm.envOr("FORK_RELAYER", makeAddr("relayer"));
    address internal freshHost = vm.envOr("FORK_HOST", address(0));
    HFT internal token;
    IEvmHost internal host;
    address internal handler;
    address internal feeToken;
    uint256 internal hyperbridge;

    function test_Fork_TokenCapAndPauseKeepRequests() public {
        address proxy = vm.envOr("HFT_PROXY", address(0));
        vm.skip(!forked || (proxy == address(0) && freshHost == address(0)));
        if (proxy == address(0)) {
            proxy = freshToken(10e18);
        } else {
            uint256 supply = IERC20(proxy).totalSupply();
            onBranch(proxy, address(new HFT()), 10e18);
            assertEq(IERC20(proxy).totalSupply(), supply);
        }
        cappedAndPaused(proxy, proxy, 1e18);
    }

    function test_Fork_WrapperCapAndPauseKeepRequests() public {
        address proxy = vm.envOr("WHFT_PROXY", address(0));
        vm.skip(!forked || (proxy == address(0) && freshHost == address(0)));
        if (proxy == address(0)) {
            proxy = freshWrapper(10e6);
        } else {
            address held = WHFT(payable(proxy)).underlying();
            uint256 locked = IERC20(held).balanceOf(proxy);
            onBranch(proxy, address(new WHFT()), 10e6);
            assertEq(IERC20(held).balanceOf(proxy), locked);
        }
        address underlying = WHFT(payable(proxy)).underlying();
        deal(underlying, proxy, IERC20(underlying).balanceOf(proxy) + 12e6); // what the three deliveries pay out
        cappedAndPaused(proxy, underlying, 1e6);
    }

    /// A fresh proxy of this branch's token on the host at FORK_HOST, owned by this test, initialized with the daily
    /// cap `cap` and set up by settle.
    function freshToken(uint256 cap) internal returns (address proxy) {
        bytes memory init = abi.encodeCall(HFT.initialize, ("Polkadex", "PDEX", address(this), cap));
        proxy = address(new TransparentUpgradeableProxy(address(new HFT()), address(this), init));
        HFT(proxy).configure(HFT.ConfigOptions({host: freshHost, dispatcher: address(0)}));
        settle(proxy, 1e6); // 18 decimals here, 12 on Polkadex
    }

    /// A fresh proxy of this branch's wrapper on the host at FORK_HOST, owned by this test, locking FORK_UNDERLYING or
    /// a new test token, initialized with the daily cap `cap` and set up by settle.
    function freshWrapper(uint256 cap) internal returns (address proxy) {
        address underlying = vm.envOr("FORK_UNDERLYING", address(0));
        if (underlying == address(0)) underlying = address(new TestUSDT(address(this)));
        bytes memory init = abi.encodeCall(WHFT.initialize, (address(this), cap));
        proxy = address(new TransparentUpgradeableProxy(address(new WHFT()), address(this), init));
        WHFT.WrappedConfigOptions memory options =
            WHFT.WrappedConfigOptions({host: freshHost, dispatcher: address(0), underlying: underlying, isWeth: false});
        WHFT(payable(proxy)).configure(options);
        settle(proxy, 1); // 6 decimals on both sides
    }

    /// The Polkadex peer, a fee of one `unit` with that unit, a collector and the relayer allowed, as DeployMainnet
    /// sets them (the same selectors on the wrapper). cappedAndPaused sets the pauser. No minimum send, and no
    /// dispatcher, as the transfers here carry no data.
    function settle(address proxy, uint256 unit) internal {
        HFT(proxy).addChain(POLKADEX, "pall_hft");
        HFT(proxy).setFee(POLKADEX, unit, unit);
        HFT(proxy).setFeeCollector(makeAddr("collector"));
        HFT(proxy).setRelayer(relayer, true);
    }

    /// Day 1: 6 units arrive, then 5 more and a refund of 5 are refused by the cap. Day 2: both go through. Day 3:
    /// while paused, a delivery of 1 and a refund of 1 are refused, then both go through once the owner unpauses.
    function cappedAndPaused(address proxy, address asset, uint256 one) internal {
        token = HFT(proxy);
        host = IEvmHost(token.host());
        HostParams memory hostParams = host.hostParams();
        handler = hostParams.handler;
        feeToken = hostParams.feeToken;
        hyperbridge = hostParams.stateMachines[0];
        assertTrue(token.isRelayer(relayer), "FORK_RELAYER is not allowed on this proxy");
        vm.prank(token.owner());
        token.setPauser(pauser);

        PostRequest memory refund = sendOut(asset, 5 * one);
        PostRequest memory pausedRefund = sendOut(asset, one);
        PostRequest memory first = incoming(6 * one, 1);
        PostRequest memory capped = incoming(5 * one, 2);
        PostRequest memory paused = incoming(one, 3);
        // 00:00 UTC of a day after both sends have timed out and the challenge period is over
        vm.warp(((vm.getBlockTimestamp() + 1 hours + hostParams.challengePeriod) / 1 days + 1) * 1 days);
        uint256 received = IERC20(asset).balanceOf(recipient);
        uint256 refunded = IERC20(asset).balanceOf(sender);
        uint256 fees = IERC20(feeToken).balanceOf(sender);

        handle(first, 1);
        assertEq(host.requestReceipts(Message.hash(first)), relayer);
        assertEq(token.leftToday(), 4 * one);
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 5 * one, 4 * one));
        vm.prank(address(host));
        token.onAccept(IncomingPostRequest({request: capped, relayer: relayer}));
        handle(capped, 2); // the host catches the revert
        assertEq(host.requestReceipts(Message.hash(capped)), address(0), "a capped delivery must leave no receipt");
        timeOut(refund);
        assertPutBack(refund);
        assertEq(token.usedToday(), 6 * one);
        assertEq(IERC20(asset).balanceOf(recipient), received + 6 * one);
        assertEq(IERC20(asset).balanceOf(sender), refunded);
        assertEq(IERC20(feeToken).balanceOf(sender), fees);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        handle(capped, 2); // the same request and proof
        assertEq(host.requestReceipts(Message.hash(capped)), relayer);
        timeOut(refund);
        assertEq(host.requestCommitments(Message.hash(refund)).sender, address(0));
        assertEq(token.leftToday(), 0);
        assertEq(IERC20(asset).balanceOf(recipient), received + 11 * one);
        assertEq(IERC20(asset).balanceOf(sender), refunded + 5 * one);
        assertEq(IERC20(feeToken).balanceOf(sender), fees + RELAYER_FEE);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(pauser);
        token.pause();
        handle(paused, 3);
        assertEq(host.requestReceipts(Message.hash(paused)), address(0), "a paused delivery must leave no receipt");
        timeOut(pausedRefund);
        assertPutBack(pausedRefund);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, pauser));
        vm.prank(pauser);
        token.unpause();
        vm.prank(token.owner());
        token.unpause();
        handle(paused, 3);
        assertEq(host.requestReceipts(Message.hash(paused)), relayer);
        timeOut(pausedRefund);
        assertEq(host.requestCommitments(Message.hash(pausedRefund)).sender, address(0));
        assertEq(token.usedToday(), 2 * one);
        assertEq(IERC20(asset).balanceOf(recipient), received + 12 * one);
        assertEq(IERC20(asset).balanceOf(sender), refunded + 6 * one);
        assertEq(IERC20(feeToken).balanceOf(sender), fees + 2 * RELAYER_FEE);
    }

    /// A real send of `amount` from `sender` to Polkadex that times out after an hour, paying the bridge fee and
    /// RELAYER_FEE, and the request the host committed to, rebuilt from what the send put in it.
    function sendOut(address asset, uint256 amount) internal returns (PostRequest memory request) {
        (, uint256 fee,) = token.feeOf(POLKADEX);
        deal(asset, sender, IERC20(asset).balanceOf(sender) + amount + fee, asset == address(token));
        deal(feeToken, sender, IERC20(feeToken).balanceOf(sender) + RELAYER_FEE);
        bytes memory to = abi.encodePacked(bytes32(uint256(7)));
        uint64 nonce = uint64(IHostState(address(host)).nonce());
        vm.startPrank(sender);
        // forceApprove, as USDT on Ethereum returns nothing from approve
        IERC20(feeToken).forceApprove(address(token), RELAYER_FEE);
        if (asset != address(token)) IERC20(asset).forceApprove(address(token), amount + fee);
        token.send(
            HFT.SendParams({
                dest: POLKADEX, to: to, amount: amount, timeout: 1 hours, relayerFee: RELAYER_FEE, data: ""
            })
        );
        vm.stopPrank();
        request = PostRequest({
            source: host.host(),
            dest: POLKADEX,
            nonce: nonce,
            from: abi.encodePacked(address(token)),
            to: token.supportedChain(POLKADEX),
            timeoutTimestamp: uint64(vm.getBlockTimestamp() + 1 hours),
            body: body(abi.encodePacked(sender), to, amount)
        });
        FeeMetadata memory meta = host.requestCommitments(Message.hash(request));
        assertEq(meta.sender, sender, "the host did not commit to the rebuilt request");
        assertEq(meta.fee, RELAYER_FEE);
    }

    /// A transfer of `amount` from Polkadex for `recipient` with timeout 0, so it never times out, and a state
    /// commitment of its own at `index`.
    function incoming(uint256 amount, uint64 index) internal returns (PostRequest memory request) {
        request = PostRequest({
            source: POLKADEX,
            dest: host.host(),
            nonce: type(uint64).max - index, // far above any real nonce
            from: token.supportedChain(POLKADEX),
            to: abi.encodePacked(address(token)),
            timeoutTimestamp: 0,
            body: body(abi.encodePacked(bytes32(uint256(1))), abi.encodePacked(recipient), amount)
        });
        // stored as the handler stores a verified one: in a one-leaf tree the root is the leaf, so the proof is empty
        StateCommitment memory commitment = StateCommitment({
            timestamp: vm.getBlockTimestamp(), overlayRoot: Message.hash(request), stateRoot: bytes32(0)
        });
        vm.prank(handler);
        IHostState(address(host)).storeStateMachineCommitment(heightOf(index), commitment);
    }

    /// `request` through the real handler, submitted by the relayer, with its one-leaf proof at `index`.
    function handle(PostRequest memory request, uint64 index) internal {
        PostRequestLeaf[] memory leaves = new PostRequestLeaf[](1);
        leaves[0] = PostRequestLeaf({request: request, index: 0});
        Proof memory proof = Proof({height: heightOf(index), multiproof: new bytes32[](0), leafCount: 1});
        vm.prank(relayer);
        IHandler(handler).handlePostRequests(address(host), PostRequestMessage({proof: proof, requests: leaves}));
    }

    /// The timeout of `request`, as the handler hands it to the host once the proof checks out: with the fee metadata
    /// the host holds for it, which the handler requires.
    function timeOut(PostRequest memory request) internal {
        bytes32 commitment = Message.hash(request);
        FeeMetadata memory meta = host.requestCommitments(commitment);
        assertEq(meta.sender, sender, "the host no longer holds the request");
        vm.prank(handler);
        host.dispatchTimeOut(PostRequestTimeout({request: request, relayer: relayer}), meta, commitment);
    }

    /// A refused refund is back with the host as it was, sender and fee, so the handler takes its timeout again.
    function assertPutBack(PostRequest memory request) internal view {
        FeeMetadata memory meta = host.requestCommitments(Message.hash(request));
        assertEq(meta.sender, sender, "a refused refund must be put back");
        assertEq(meta.fee, RELAYER_FEE);
    }

    /// A Hyperbridge height far above any real one, for the commitment of incoming request `index`.
    function heightOf(uint64 index) internal view returns (StateMachineHeight memory) {
        return StateMachineHeight({stateMachineId: hyperbridge, height: type(uint64).max - index});
    }
}
