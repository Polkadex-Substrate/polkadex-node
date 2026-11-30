// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IncomingPostRequest, PostRequestTimeout} from "@hyperbridge/core/interfaces/IApp.sol";
import {Message, PostRequest} from "@hyperbridge/core/libraries/Message.sol";
import {PolkadexHyperFungibleToken as HFT} from "../src/PolkadexHyperFungibleToken.sol";
import {PolkadexWrappedHyperFungibleToken as WHFT} from "../src/PolkadexWrappedHyperFungibleToken.sol";

/// The host's parameters as EvmHost returns them. Only `handler` is read here.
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

/// The parts of a deployed EvmHost this test drives.
interface IEvmHost {
    function host() external view returns (bytes memory);
    function hostParams() external view returns (HostParams memory);
    function requestReceipts(bytes32 commitment) external view returns (address);
    function dispatchIncoming(PostRequest memory request, address relayer) external;
}

/// On a fork of a live chain, against the deployed host and token proxies: a relayer the token has not allowed is
/// refused on both callbacks, and through the host its delivery leaves no receipt and does not revert, so the
/// allowed relayer then delivers the same request. Skipped unless FORK_RPC_URL is set.
/// Env: FORK_RPC_URL, RELAYER (allowed on the proxies), HFT_PROXY and WHFT_PROXY (each optional).
contract ForkRelayersTest is Test {
    bytes internal constant POLKADEX = "SUBSTRATE-PDEX";
    address internal stranger = makeAddr("stranger");
    address internal recipient = makeAddr("recipient");
    bool internal forked;

    function setUp() public {
        string memory rpc = vm.envOr("FORK_RPC_URL", string(""));
        forked = bytes(rpc).length > 0;
        if (forked) vm.createSelectFork(rpc);
    }

    function test_Fork_TokenRefusesStrangerAndKeepsRequest() public {
        address proxy = vm.envOr("HFT_PROXY", address(0));
        vm.skip(!forked || proxy == address(0));
        refusedThenDelivered(proxy, proxy, 1e18);
    }

    function test_Fork_WrapperRefusesStrangerAndKeepsRequest() public {
        address proxy = vm.envOr("WHFT_PROXY", address(0));
        vm.skip(!forked || proxy == address(0));
        address underlying = WHFT(payable(proxy)).underlying();
        deal(underlying, proxy, IERC20(underlying).balanceOf(proxy) + 1e6); // what the release pays out
        refusedThenDelivered(proxy, underlying, 1e6);
    }

    /// `amount` of `asset` to `recipient` from Polkadex: refused for the stranger, then delivered by the relayer.
    function refusedThenDelivered(address proxy, address asset, uint256 amount) internal {
        HFT token = HFT(proxy); // host, supportedChain and both callbacks have the same selectors on the wrapper
        IEvmHost host = IEvmHost(token.host());
        address relayer = vm.envAddress("RELAYER");
        assertTrue(token.isRelayer(relayer), "RELAYER is not allowed on this proxy");
        assertFalse(token.isRelayer(stranger));
        bytes memory body = abi.encode(
            HFT.Message({
                from: abi.encodePacked(bytes32(uint256(1))), to: abi.encodePacked(recipient), amount: amount, data: ""
            })
        );
        PostRequest memory request = PostRequest({
            source: POLKADEX,
            dest: host.host(),
            nonce: type(uint64).max, // far above any real nonce
            from: token.supportedChain(POLKADEX),
            to: abi.encodePacked(proxy),
            timeoutTimestamp: 0,
            body: body
        });
        bytes32 commitment = Message.hash(request);
        address handler = host.hostParams().handler;
        uint256 held = IERC20(asset).balanceOf(recipient);

        bytes memory refused = abi.encodeWithSelector(HFT.UnauthorizedRelayer.selector, stranger);
        vm.expectRevert(refused);
        vm.prank(address(host));
        token.onAccept(IncomingPostRequest({request: request, relayer: stranger}));
        vm.expectRevert(refused);
        vm.prank(address(host));
        token.onPostRequestTimeout(PostRequestTimeout({request: request, relayer: stranger}));

        vm.prank(handler);
        host.dispatchIncoming(request, stranger); // the host catches the revert
        assertEq(host.requestReceipts(commitment), address(0), "a refused delivery must leave no receipt");
        assertEq(IERC20(asset).balanceOf(recipient), held);

        vm.prank(handler);
        host.dispatchIncoming(request, relayer);
        assertEq(host.requestReceipts(commitment), relayer);
        assertEq(IERC20(asset).balanceOf(recipient), held + amount);
    }
}
