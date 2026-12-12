// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IncomingPostRequest, PostRequestTimeout} from "@hyperbridge/core/interfaces/IApp.sol";
import {Message, PostRequest} from "@hyperbridge/core/libraries/Message.sol";
import {PolkadexHyperFungibleToken as HFT} from "../src/PolkadexHyperFungibleToken.sol";
import {PolkadexWrappedHyperFungibleToken as WHFT} from "../src/PolkadexWrappedHyperFungibleToken.sol";

/// The host's parameters as EvmHost returns them. The fork tests read `feeToken`, `handler`, `challengePeriod` and
/// `stateMachines`.
struct HostParams {
    address feeToken;
    address admin;
    address handler;
    address hostManager;
    address uniswapV2;
    uint256 unStakingPeriod;
    uint256 challengePeriod;
    address consensusClient;
    uint256[] stateMachines;
    bytes hyperbridge;
}

/// What the host keeps for a request sent from here until it is delivered or timed out.
struct FeeMetadata {
    uint256 fee;
    address sender;
}

/// The parts of a deployed EvmHost this test drives, as its handler would.
interface IEvmHost {
    function host() external view returns (bytes memory);
    function hostParams() external view returns (HostParams memory);
    function requestReceipts(bytes32 commitment) external view returns (address);
    function requestCommitments(bytes32 commitment) external view returns (FeeMetadata memory);
    function dispatchIncoming(PostRequest memory request, address relayer) external;
    function dispatchTimeOut(PostRequestTimeout memory timeout, FeeMetadata memory meta, bytes32 commitment) external;
}

/// A fork of a live chain whose deployed proxies run this branch's implementation, upgraded on the fork by whoever owns
/// their ProxyAdmin. Skipped unless FORK_RPC_URL is set.
abstract contract ForkBranch is Test {
    bytes internal constant POLKADEX = "SUBSTRATE-PDEX";
    /// Where OpenZeppelin's Initializable keeps the initialized version, 2 once a proxy has its daily cap.
    bytes32 internal constant INITIALIZABLE_SLOT = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;
    bool internal forked;

    function setUp() public {
        string memory rpc = vm.envOr("FORK_RPC_URL", string(""));
        forked = bytes(rpc).length > 0;
        if (forked) vm.createSelectFork(rpc);
    }

    /// The deployed proxy upgraded to `implementation` as the owner of its ProxyAdmin, with its daily cap set to `cap`:
    /// by initializeDailyCap in the same transaction, or by its owner once it already has a cap.
    function onBranch(address proxy, address implementation, uint256 cap) internal {
        ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
        bool hasCap = (uint256(vm.load(proxy, INITIALIZABLE_SLOT)) & type(uint64).max) >= 2;
        bytes memory data = hasCap ? bytes("") : abi.encodeCall(HFT.initializeDailyCap, (cap));
        vm.prank(admin.owner());
        admin.upgradeAndCall(ITransparentUpgradeableProxy(proxy), implementation, data);
        if (hasCap) {
            vm.prank(HFT(proxy).owner());
            HFT(proxy).setDailyCap(cap);
        }
        assertEq(HFT(proxy).dailyCap(), cap);
    }

    function body(bytes memory from, bytes memory to, uint256 amount) internal pure returns (bytes memory) {
        return abi.encode(HFT.Message({from: from, to: to, amount: amount, data: ""}));
    }
}

/// On a fork of a live chain, the real host drives a delivery and a timeout from a relayer the token has not allowed,
/// and from the allowed one. Refused, the delivery leaves no receipt and the timeout is put back, without reverting,
/// and the allowed relayer then completes both. The daily cap is left out of the way. Skipped unless FORK_RPC_URL is
/// set. Env: FORK_RPC_URL, FORK_RELAYER (allowed on the proxies), HFT_PROXY and WHFT_PROXY (each optional).
contract ForkRelayersTest is ForkBranch {
    address internal stranger = makeAddr("stranger");
    address internal recipient = makeAddr("recipient");

    function test_Fork_TokenRefusesStrangerAndKeepsRequest() public {
        address proxy = vm.envOr("HFT_PROXY", address(0));
        vm.skip(!forked || proxy == address(0));
        onBranch(proxy, address(new HFT()), type(uint256).max);
        refusedThenAccepted(proxy, proxy, 1e18);
    }

    function test_Fork_WrapperRefusesStrangerAndKeepsRequest() public {
        address proxy = vm.envOr("WHFT_PROXY", address(0));
        vm.skip(!forked || proxy == address(0));
        onBranch(proxy, address(new WHFT()), type(uint256).max);
        address underlying = WHFT(payable(proxy)).underlying();
        deal(underlying, proxy, IERC20(underlying).balanceOf(proxy) + 2e6); // what the delivery and the refund pay out
        refusedThenAccepted(proxy, underlying, 1e6);
    }

    /// `amount` of `asset` for `recipient`, once delivered from Polkadex and once refunded by a timeout: each refused
    /// for the stranger, then accepted for the allowed relayer.
    function refusedThenAccepted(address proxy, address asset, uint256 amount) internal {
        HFT token = HFT(proxy); // host, supportedChain and both callbacks have the same selectors on the wrapper
        IEvmHost host = IEvmHost(token.host());
        address relayer = vm.envAddress("FORK_RELAYER");
        address handler = host.hostParams().handler;
        assertTrue(token.isRelayer(relayer), "FORK_RELAYER is not allowed on this proxy");
        assertFalse(token.isRelayer(stranger));
        uint256 held = IERC20(asset).balanceOf(recipient);
        bytes memory refused = abi.encodeWithSelector(HFT.UnauthorizedRelayer.selector, stranger);

        PostRequest memory incoming = PostRequest({
            source: POLKADEX,
            dest: host.host(),
            nonce: type(uint64).max, // far above any real nonce
            from: token.supportedChain(POLKADEX),
            to: abi.encodePacked(proxy),
            timeoutTimestamp: 0,
            body: body(abi.encodePacked(bytes32(uint256(1))), abi.encodePacked(recipient), amount)
        });
        bytes32 commitment = Message.hash(incoming);
        vm.expectRevert(refused);
        vm.prank(address(host));
        token.onAccept(IncomingPostRequest({request: incoming, relayer: stranger}));
        vm.prank(handler);
        host.dispatchIncoming(incoming, stranger); // the host catches the revert
        assertEq(host.requestReceipts(commitment), address(0), "a refused delivery must leave no receipt");
        assertEq(IERC20(asset).balanceOf(recipient), held);
        vm.prank(handler);
        host.dispatchIncoming(incoming, relayer);
        assertEq(host.requestReceipts(commitment), relayer);
        assertEq(IERC20(asset).balanceOf(recipient), held + amount);

        PostRequest memory sent = PostRequest({
            source: host.host(),
            dest: POLKADEX,
            nonce: type(uint64).max,
            from: abi.encodePacked(proxy),
            to: token.supportedChain(POLKADEX),
            timeoutTimestamp: 1,
            body: body(abi.encodePacked(recipient), abi.encodePacked(bytes32(uint256(7))), amount)
        });
        bytes32 sentCommitment = Message.hash(sent);
        FeeMetadata memory meta = FeeMetadata({fee: 0, sender: recipient});
        vm.expectRevert(refused);
        vm.prank(address(host));
        token.onPostRequestTimeout(PostRequestTimeout({request: sent, relayer: stranger}));
        vm.prank(handler);
        host.dispatchTimeOut(PostRequestTimeout({request: sent, relayer: stranger}), meta, sentCommitment);
        assertEq(host.requestCommitments(sentCommitment).sender, recipient, "a refused timeout must be put back");
        assertEq(IERC20(asset).balanceOf(recipient), held + amount);
        vm.prank(handler);
        host.dispatchTimeOut(PostRequestTimeout({request: sent, relayer: relayer}), meta, sentCommitment);
        assertEq(host.requestCommitments(sentCommitment).sender, address(0));
        assertEq(IERC20(asset).balanceOf(recipient), held + 2 * amount);
    }
}
