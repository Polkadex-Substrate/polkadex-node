// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {HyperFungibleTokenUpgradeable as UpstreamHFT} from "@hyperbridge/core/apps/HyperFungibleTokenUpgradeable.sol";
import {
    WrappedHyperFungibleTokenUpgradeable as UpstreamWHFT
} from "@hyperbridge/core/apps/WrappedHyperFungibleTokenUpgradeable.sol";
import {HyperApp} from "@hyperbridge/core/apps/HyperApp.sol";
import {DispatchPost} from "@hyperbridge/core/interfaces/IDispatcher.sol";
import {IncomingPostRequest, PostRequestTimeout} from "@hyperbridge/core/interfaces/IApp.sol";
import {PostRequest} from "@hyperbridge/core/libraries/Message.sol";
import {StateMachine} from "@hyperbridge/core/libraries/StateMachine.sol";
import {BridgeFees} from "../src/BridgeFees.sol";
import {DailyCap} from "../src/DailyCap.sol";
import {PolkadexHyperFungibleToken as HFT} from "../src/PolkadexHyperFungibleToken.sol";
import {PolkadexWrappedHyperFungibleToken as WHFT} from "../src/PolkadexWrappedHyperFungibleToken.sol";
import {TestUSDT} from "../src/TestUSDT.sol";
import {PolkadexHyperFungibleTokenV1 as HFTv1} from "./v1/PolkadexHyperFungibleTokenV1.sol";
import {PolkadexWrappedHyperFungibleTokenV1 as WHFTv1} from "./v1/PolkadexWrappedHyperFungibleTokenV1.sol";

/// The host side of a send: records each dispatch and the native value paid with it.
contract MockHost {
    address public immutable feeToken;
    uint256 public dispatched;
    uint256 public lastValue;
    bytes public lastBody;

    constructor(address feeToken_) {
        feeToken = feeToken_;
    }

    function dispatch(DispatchPost memory request) external payable returns (bytes32) {
        dispatched += 1;
        lastValue = msg.value;
        lastBody = request.body;
        return keccak256(abi.encode(request.body, dispatched));
    }
}

contract MockFeeToken is ERC20 {
    constructor() ERC20("Fee token", "FEE") {}
}

/// WETH for an upstream wrapper configured for it: deposit wraps ETH, withdraw unwraps and sends the ETH back.
contract MockWETH is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool sent,) = msg.sender.call{value: amount}("");
        require(sent, "ETH transfer failed");
    }
}

/// A recipient that cannot take ETH, so a WETH payout to it falls back to WETH itself.
contract RefusesEth {}

/// Stands in for the Safe as owner: makes its calls one after the other in one transaction, as a Safe batch
/// (MultiSend) does, and reverts them all if one fails.
contract MockSafeBatch {
    function execute(address target, bytes[] calldata calls) external {
        for (uint256 k = 0; k < calls.length; k++) {
            (bool ok,) = target.call(calls[k]);
            require(ok, "a batch call failed");
        }
    }
}

/// What both Polkadex token contracts share.
interface IPaidSends {
    function send(HFT.SendParams calldata params) external payable;
    function setFee(bytes calldata dest, uint256 amount, uint256 unit) external;
    function removeFee(bytes calldata dest) external;
    function setFeeCollector(address collector) external;
    function setMaxDataLength(uint256 maxDataLength) external;
    function setHost(address newHost) external;
    function feeOf(bytes calldata dest) external view returns (bool set, uint256 amount, uint256 unit);
    function feeCollector() external view returns (address);
    function maxDataLength() external view returns (uint256);
    function host() external view returns (address);
    function addChain(bytes calldata chainId, bytes calldata moduleId) external;
    function onAccept(IncomingPostRequest calldata incoming) external;
    function onPostRequestTimeout(PostRequestTimeout calldata incoming) external;
    function setRelayer(address relayer, bool allowed) external;
    function isRelayer(address relayer) external view returns (bool);
    function renounceOwnership() external;
    function owner() external view returns (address);
    function setMinAmount(bytes calldata dest, uint256 amount) external;
    function minAmountOf(bytes calldata dest) external view returns (uint256);
    function removeChain(bytes calldata chainId) external;
    function supportedChain(bytes calldata chainId) external view returns (bytes memory);
    function transferOwnership(address newOwner) external;
    function setDailyCap(uint256 newDailyCap) external;
    function dailyCap() external view returns (uint256);
    function usedToday() external view returns (uint256);
    function leftToday() external view returns (uint256);
    function initializeDailyCap(uint256 initialDailyCap) external;
    function setPauser(address newPauser) external;
    function pauser() external view returns (address);
    function pause() external;
    function unpause() external;
    function paused() external view returns (bool);
}

/// The fee, size, minimum, setter, host, relayer, refund, daily cap and pauser cases, run against each contract behind
/// a proxy.
abstract contract PaidSendsTest is Test {
    event HostSet(address newHost);

    uint256 internal constant FEE = 3e6;
    /// The daily cap every proxy here starts with, far above anything a test pays out.
    uint256 internal constant OPEN_CAP = 1e30;
    /// The daily cap the cap tests set.
    uint256 internal constant CAP = 100e6;
    bytes internal polkadex = StateMachine.substrate(bytes4("PDEX"));
    bytes internal pallet = abi.encodePacked(bytes8("pall_hft"));
    address internal owner = makeAddr("owner");
    address internal user = makeAddr("user");
    address internal collector = makeAddr("collector");
    address internal relayer = makeAddr("relayer");
    address internal pauser = makeAddr("pauser");
    MockFeeToken internal feeToken = new MockFeeToken();
    MockHost internal host = new MockHost(address(feeToken));
    IPaidSends internal token;

    /// The contract under test behind a TransparentUpgradeableProxy owned by `owner`, on `host`.
    function deploy() internal virtual returns (IPaidSends);

    /// The token a send moves: the token itself, or the wrapped one.
    function sent() internal view virtual returns (IERC20);

    /// Gives `who` `amount` of the sent token, approved to the contract under test.
    function fund(address who, uint256 amount) internal virtual;

    /// What a send takes the amount into: the token supply (burnt) or the wrapper's balance (locked).
    function custody() internal view virtual returns (uint256);

    /// The amount taken into custody since `before`.
    function custodyDelta(uint256 before) internal view virtual returns (uint256);

    /// Lets the contract under test pay out `amount` on an incoming transfer.
    function stock(uint256 amount) internal virtual;

    /// The revert of a send that runs short: the balance (burn) or the allowance (lock).
    function shortError(uint256 have, uint256 need) internal view virtual returns (bytes memory);

    /// A new implementation of the contract under test.
    function implementation() internal virtual returns (address);

    /// The first slot after the state the contract had before the daily cap, where the cap starts.
    function capSlot() internal pure virtual returns (uint256);

    /// A proxy on the implementation from before the daily cap (test/v1), configured as a live one is by
    /// configureV1, after `user` was paid 500e6 and sent 100e6 of it.
    function deployV1() internal virtual returns (address);

    /// `by` calls initialize on the proxy under test, naming itself the owner.
    function initializeAgain(address by) internal virtual;

    function setUp() public {
        token = deploy();
        vm.startPrank(owner);
        token.addChain(polkadex, pallet);
        token.setRelayer(relayer, true);
        vm.stopPrank();
    }

    function params(uint256 amount) internal view returns (HFT.SendParams memory) {
        bytes memory to = abi.encodePacked(bytes32(uint256(7)));
        return HFT.SendParams({dest: polkadex, to: to, amount: amount, timeout: 0, relayerFee: 0, data: ""});
    }

    function setFees() internal {
        vm.startPrank(owner);
        token.setFee(polkadex, FEE, 1);
        token.setFeeCollector(collector);
        vm.stopPrank();
    }

    /// A transfer in from Polkadex for `to`.
    function incoming(address to, uint256 amount) internal view returns (IncomingPostRequest memory) {
        bytes memory from = abi.encodePacked(bytes32(uint256(1)));
        bytes memory body = abi.encode(HFT.Message({from: from, to: abi.encodePacked(to), amount: amount, data: ""}));
        PostRequest memory request = PostRequest({
            source: polkadex,
            dest: StateMachine.evm(block.chainid),
            nonce: 0,
            from: pallet,
            to: abi.encodePacked(address(token)),
            timeoutTimestamp: 0,
            body: body
        });
        return IncomingPostRequest({request: request, relayer: relayer});
    }

    /// The timeout of a send that carried `body`, submitted by `by`.
    function timedOut(bytes memory body, address by) internal view returns (PostRequestTimeout memory) {
        PostRequest memory request = PostRequest({
            source: StateMachine.evm(block.chainid),
            dest: polkadex,
            nonce: 0,
            from: abi.encodePacked(address(token)),
            to: pallet,
            timeoutTimestamp: 1,
            body: body
        });
        return PostRequestTimeout({request: request, relayer: by});
    }

    function send(address from, HFT.SendParams memory p) internal {
        vm.prank(from);
        token.send(p);
    }

    function expectRevertedSend(bytes4 selector, HFT.SendParams memory p) internal {
        vm.expectRevert(selector);
        send(user, p);
    }

    // The fee goes to the collector on top of the amount, in the token sent, and the message carries the amount.
    function test_SendPaysTheFeeOnTop() public {
        setFees();
        fund(user, 100e6 + FEE);
        uint256 before = custody();
        bytes memory dest = polkadex;
        vm.expectEmit(address(token));
        emit BridgeFees.FeePaid(user, collector, string(dest), FEE);
        send(user, params(100e6));
        assertEq(sent().balanceOf(user), 0);
        assertEq(sent().balanceOf(collector), FEE);
        assertEq(custodyDelta(before), 100e6);
        HFT.Message memory message = abi.decode(host.lastBody(), (HFT.Message));
        assertEq(message.amount, 100e6);
    }

    // Fail closed: no fee for the destination, or no collector, and the send reverts. A zero fee is a set fee.
    function test_RevertWhen_FeeOrCollectorUnset() public {
        fund(user, 10e6);
        (bool set,,) = token.feeOf(polkadex);
        assertFalse(set);
        expectRevertedSend(BridgeFees.FeeNotSet.selector, params(1e6));
        vm.prank(owner);
        token.setFee(polkadex, FEE, 1);
        expectRevertedSend(BridgeFees.FeeNotSet.selector, params(1e6));
        vm.startPrank(owner);
        token.setFeeCollector(collector);
        token.removeFee(polkadex);
        vm.stopPrank();
        expectRevertedSend(BridgeFees.FeeNotSet.selector, params(1e6));
        vm.prank(owner);
        token.setFee(polkadex, 0, 1);
        send(user, params(1e6));
        assertEq(sent().balanceOf(user), 9e6);
        assertEq(sent().balanceOf(collector), 0);
    }

    // `to` is capped at 32 bytes and `data` at the owner-set length, 0 until set.
    function test_SizeCaps() public {
        setFees();
        fund(user, 3 * (1e6 + FEE));
        HFT.SendParams memory p = params(1e6);
        p.to = new bytes(33);
        expectRevertedSend(BridgeFees.RecipientTooLong.selector, p);
        p.to = abi.encodePacked(bytes32(uint256(7)));
        send(user, p);
        p.data = hex"01";
        expectRevertedSend(BridgeFees.DataTooLong.selector, p);
        vm.prank(owner);
        token.setMaxDataLength(64);
        p.data = new bytes(65);
        expectRevertedSend(BridgeFees.DataTooLong.selector, p);
        p.data = new bytes(64);
        send(user, p);
        assertEq(sent().balanceOf(collector), 2 * FEE);
    }

    // To the Polkadex pallet `to` must be a 32-byte account: 20 bytes reverts, 33 hits the cap first.
    function test_RevertWhen_RecipientIsNotAPolkadexAccount() public {
        setFees();
        fund(user, 1e6 + FEE);
        HFT.SendParams memory p = params(1e6);
        p.to = new bytes(20);
        vm.expectRevert(abi.encodeWithSelector(HFT.InvalidAddress.selector, 20));
        send(user, p);
        p.to = new bytes(33);
        expectRevertedSend(BridgeFees.RecipientTooLong.selector, p);
        p.to = abi.encodePacked(bytes32(uint256(7)));
        send(user, p);
        assertEq(sent().balanceOf(user), 0);
        assertEq(sent().balanceOf(collector), FEE);
    }

    // To an EVM peer (a 20-byte module id) `to` must be a 20-byte address: 32 bytes reverts.
    function test_RevertWhen_RecipientIsNotAnEvmAddress() public {
        bytes memory bsc = StateMachine.evm(56);
        vm.startPrank(owner);
        token.addChain(bsc, abi.encodePacked(makeAddr("peer")));
        token.setFee(bsc, FEE, 1);
        token.setFeeCollector(collector);
        vm.stopPrank();
        fund(user, 1e6 + FEE);
        HFT.SendParams memory p = params(1e6);
        p.dest = bsc;
        vm.expectRevert(abi.encodeWithSelector(HFT.InvalidAddress.selector, 32));
        send(user, p);
        p.to = abi.encodePacked(makeAddr("recipient"));
        send(user, p);
        assertEq(sent().balanceOf(user), 0);
        assertEq(sent().balanceOf(collector), FEE);
    }

    // The all-zero `to` can never be credited (nobody's account on Polkadex, no mint to address(0) on EVM): it
    // reverts for both peers before any token moves.
    function test_RevertWhen_RecipientIsAllZero() public {
        setFees();
        fund(user, 1e6 + FEE);
        HFT.SendParams memory p = params(1e6);
        p.to = new bytes(32);
        vm.expectRevert(abi.encodeWithSelector(HFT.InvalidAddress.selector, 32));
        send(user, p);
        bytes memory bsc = StateMachine.evm(56);
        vm.startPrank(owner);
        token.addChain(bsc, abi.encodePacked(makeAddr("peer")));
        token.setFee(bsc, FEE, 1);
        vm.stopPrank();
        p.dest = bsc;
        p.to = new bytes(20);
        vm.expectRevert(abi.encodeWithSelector(HFT.InvalidAddress.selector, 20));
        send(user, p);
        assertEq(sent().balanceOf(user), 1e6 + FEE);
        assertEq(sent().balanceOf(collector), 0);
    }

    // An amount that is not a multiple of the destination's unit cannot arrive exactly, so the send reverts; a
    // unit of 0 refuses every amount.
    function test_RevertWhen_AmountIsNotAMultipleOfTheUnit() public {
        setFees();
        vm.prank(owner);
        token.setFee(polkadex, FEE, 1e6); // for example 18 decimals here and 12 on Polkadex
        fund(user, 3e6 + FEE);
        expectRevertedSend(BridgeFees.AmountNotRepresentable.selector, params(1e6 + 1));
        send(user, params(3e6));
        assertEq(sent().balanceOf(user), 0);
        vm.prank(owner);
        token.setFee(polkadex, FEE, 0);
        fund(user, 1e6 + FEE);
        expectRevertedSend(BridgeFees.AmountNotRepresentable.selector, params(1e6));
    }

    // A zero fee moves nothing and, matching the pallet, emits no FeePaid.
    function test_ZeroFeeEmitsNoFeePaid() public {
        vm.startPrank(owner);
        token.setFeeCollector(collector);
        token.setFee(polkadex, 0, 1);
        vm.stopPrank();
        fund(user, 1e6);
        vm.recordLogs();
        send(user, params(1e6));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 feePaid = keccak256("FeePaid(address,address,string,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != feePaid, "a zero fee must not emit FeePaid");
        }
        assertEq(sent().balanceOf(collector), 0);
        assertEq(sent().balanceOf(user), 0);
    }

    // Every new setter is owner-only and emits its event; zero addresses are refused.
    function test_SettersAreOwnerOnly() public {
        bytes memory notOwner = abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, user);
        vm.startPrank(user);
        vm.expectRevert(notOwner);
        token.setFee(polkadex, FEE, 1);
        vm.expectRevert(notOwner);
        token.removeFee(polkadex);
        vm.expectRevert(notOwner);
        token.setFeeCollector(collector);
        vm.expectRevert(notOwner);
        token.setMaxDataLength(64);
        vm.expectRevert(notOwner);
        token.setHost(address(1));
        vm.stopPrank();

        bytes memory dest = polkadex;
        vm.startPrank(owner);
        vm.expectEmit(address(token));
        emit BridgeFees.FeeSet(string(dest), FEE, 1);
        token.setFee(polkadex, FEE, 1);
        vm.expectEmit(address(token));
        emit BridgeFees.FeeRemoved(string(dest));
        token.removeFee(polkadex);
        vm.expectEmit(address(token));
        emit BridgeFees.FeeCollectorSet(collector);
        token.setFeeCollector(collector);
        vm.expectEmit(address(token));
        emit BridgeFees.MaxDataLengthSet(64);
        token.setMaxDataLength(64);
        vm.expectRevert(BridgeFees.ZeroAddress.selector);
        token.setFeeCollector(address(0));
        vm.expectRevert(BridgeFees.ZeroAddress.selector);
        token.setHost(address(0));
        vm.stopPrank();
        assertEq(token.feeCollector(), collector);
        assertEq(token.maxDataLength(), 64);
    }

    // setHost moves onAccept to the new host: the old one is refused, the new one delivers.
    function test_SetHostMovesOnAccept() public {
        MockHost next = new MockHost(address(feeToken));
        stock(5e6);
        IncomingPostRequest memory transfer = incoming(user, 5e6);
        vm.expectEmit(address(token));
        emit HostSet(address(next));
        vm.prank(owner);
        token.setHost(address(next));
        assertEq(token.host(), address(next));
        vm.expectRevert(HyperApp.UnauthorizedCall.selector);
        vm.prank(address(host));
        token.onAccept(transfer);
        vm.prank(address(next));
        token.onAccept(transfer);
        assertEq(sent().balanceOf(user), 5e6);
    }

    // One unit short of the amount plus the fee and nothing moves, the fee included.
    function test_RevertWhen_AmountPlusFeeShort() public {
        setFees();
        fund(user, 100e6 + FEE - 1);
        vm.expectRevert(shortError(100e6 - 1, 100e6));
        send(user, params(100e6));
        assertEq(sent().balanceOf(user), 100e6 + FEE - 1);
        assertEq(sent().balanceOf(collector), 0);
    }

    // A timed-out send refunds the amount alone; the fee stays with the collector.
    function test_TimeoutRefundsTheAmountOnly() public {
        setFees();
        fund(user, 100e6 + FEE);
        send(user, params(100e6));
        PostRequestTimeout memory timeout = timedOut(host.lastBody(), relayer);
        vm.prank(address(host));
        token.onPostRequestTimeout(timeout);
        assertEq(sent().balanceOf(user), 100e6);
        assertEq(sent().balanceOf(collector), FEE);
    }

    /// A send of 100e6 that can time out and an incoming 5e6 for `user`, both submitted by `by`.
    function owed(address by) internal returns (IncomingPostRequest memory transfer, PostRequestTimeout memory refund) {
        setFees();
        fund(user, 100e6 + FEE);
        send(user, params(100e6));
        stock(5e6);
        transfer = incoming(user, 5e6);
        transfer.relayer = by;
        refund = timedOut(host.lastBody(), by);
    }

    /// Both callbacks refuse `by` with UnauthorizedRelayer, and nothing reaches the user.
    function assertRefused(IncomingPostRequest memory transfer, PostRequestTimeout memory refund, address by) internal {
        bytes memory refused = abi.encodeWithSelector(HFT.UnauthorizedRelayer.selector, by);
        vm.expectRevert(refused);
        vm.prank(address(host));
        token.onAccept(transfer);
        vm.expectRevert(refused);
        vm.prank(address(host));
        token.onPostRequestTimeout(refund);
        assertEq(sent().balanceOf(user), 0);
    }

    // A relayer the owner has not allowed can neither deliver nor time out a request, and nothing moves.
    function test_RevertWhen_RelayerIsNotAllowed() public {
        address stranger = makeAddr("stranger");
        (IncomingPostRequest memory transfer, PostRequestTimeout memory refund) = owed(stranger);
        uint256 held = custody();
        assertFalse(token.isRelayer(stranger));
        assertRefused(transfer, refund, stranger);
        assertEq(custody(), held);
    }

    // An allowed relayer delivers requests and submits timeouts.
    function test_AllowedRelayerDeliversAndTimesOut() public {
        (IncomingPostRequest memory transfer, PostRequestTimeout memory refund) = owed(relayer);
        vm.startPrank(address(host));
        token.onAccept(transfer);
        token.onPostRequestTimeout(refund);
        vm.stopPrank();
        assertEq(sent().balanceOf(user), 105e6);
    }

    // A relayer the owner removes is refused again, on both callbacks.
    function test_RevertWhen_RelayerIsRemoved() public {
        (IncomingPostRequest memory transfer, PostRequestTimeout memory refund) = owed(relayer);
        vm.prank(owner);
        token.setRelayer(relayer, false);
        assertFalse(token.isRelayer(relayer));
        assertRefused(transfer, refund, relayer);
    }

    // setRelayer is owner only, refuses the zero address and emits RelayerSet when it allows or removes a relayer.
    function test_SetRelayerIsOwnerOnly() public {
        address next = makeAddr("next relayer");
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, user));
        vm.prank(user);
        token.setRelayer(next, true);
        vm.startPrank(owner);
        vm.expectRevert(BridgeFees.ZeroAddress.selector);
        token.setRelayer(address(0), true);
        vm.expectEmit(address(token));
        emit HFT.RelayerSet(next, true);
        token.setRelayer(next, true);
        assertTrue(token.isRelayer(next));
        vm.expectEmit(address(token));
        emit HFT.RelayerSet(next, false);
        token.setRelayer(next, false);
        vm.stopPrank();
        assertFalse(token.isRelayer(next));
        assertTrue(token.isRelayer(relayer));
    }

    // A send below its destination's minimum reverts before anything moves, one at the minimum goes, the fee on top.
    function test_RevertWhen_BelowMinimum() public {
        setFees();
        vm.prank(owner);
        token.setMinAmount(polkadex, 10e6);
        fund(user, 10e6 + FEE);
        vm.expectRevert(abi.encodeWithSelector(HFT.BelowMinimum.selector, 10e6 - 1, 10e6));
        send(user, params(10e6 - 1));
        assertEq(sent().balanceOf(user), 10e6 + FEE);
        assertEq(sent().balanceOf(collector), 0);
        send(user, params(10e6));
        assertEq(sent().balanceOf(user), 0);
        assertEq(sent().balanceOf(collector), FEE);
        assertEq(abi.decode(host.lastBody(), (HFT.Message)).amount, 10e6);
    }

    // setMinAmount is owner only and emits MinAmountSet, and zero turns the minimum off.
    function test_SetMinAmountIsOwnerOnly() public {
        bytes memory dest = polkadex;
        setFees();
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, user));
        vm.prank(user);
        token.setMinAmount(polkadex, 10e6);
        vm.expectEmit(address(token));
        emit HFT.MinAmountSet(dest, 10e6);
        vm.prank(owner);
        token.setMinAmount(polkadex, 10e6);
        assertEq(token.minAmountOf(polkadex), 10e6);
        vm.expectEmit(address(token));
        emit HFT.MinAmountSet(dest, 0);
        vm.prank(owner);
        token.setMinAmount(polkadex, 0);
        assertEq(token.minAmountOf(polkadex), 0);
        fund(user, 1 + FEE);
        send(user, params(1)); // with no minimum, any amount the unit allows goes
        assertEq(sent().balanceOf(collector), FEE);
    }

    // Each destination has its own minimum.
    function test_MinAmountIsPerDestination() public {
        bytes memory bsc = StateMachine.evm(56);
        address peer = makeAddr("peer");
        setFees();
        vm.startPrank(owner);
        token.addChain(bsc, abi.encodePacked(peer));
        token.setFee(bsc, FEE, 1);
        token.setMinAmount(polkadex, 10e6);
        vm.stopPrank();
        assertEq(token.minAmountOf(bsc), 0);
        fund(user, 1e6 + FEE);
        HFT.SendParams memory p = params(1e6);
        vm.expectRevert(abi.encodeWithSelector(HFT.BelowMinimum.selector, 1e6, 10e6));
        send(user, p);
        p.dest = bsc;
        p.to = abi.encodePacked(makeAddr("recipient"));
        send(user, p);
        assertEq(sent().balanceOf(user), 0);
        vm.prank(owner);
        token.setMinAmount(bsc, 5e6);
        assertEq(token.minAmountOf(bsc), 5e6);
        assertEq(token.minAmountOf(polkadex), 10e6);
        vm.expectRevert(abi.encodeWithSelector(HFT.BelowMinimum.selector, 1e6, 5e6));
        send(user, p);
    }

    // renounceOwnership always reverts, for the owner too, so the owner stays.
    function test_RevertWhen_RenouncingOwnership() public {
        vm.expectRevert(HFT.RenounceDisabled.selector);
        vm.prank(owner);
        token.renounceOwnership();
        vm.expectRevert(HFT.RenounceDisabled.selector);
        vm.prank(user);
        token.renounceOwnership();
        assertEq(token.owner(), owner);
    }

    // msg.value still pays Hyperbridge in native tokens; the bridge fee is paid in the token as well.
    function test_NativeValuePaysHyperbridgeOnly() public {
        setFees();
        fund(user, 100e6 + FEE);
        vm.deal(user, 1 ether);
        vm.prank(user);
        token.send{value: 0.01 ether}(params(100e6));
        assertEq(host.lastValue(), 0.01 ether);
        assertEq(sent().balanceOf(collector), FEE);
        assertEq(sent().balanceOf(user), 0);
    }

    /// Caps payouts at `cap` from the start of the next UTC day, so what funding paid out today does not count.
    function capped(uint256 cap) internal {
        vm.prank(owner);
        token.setDailyCap(cap);
        vm.warp((vm.getBlockTimestamp() / 1 days + 1) * 1 days);
    }

    /// A delivery of `amount` for `user`, from the allowed relayer.
    function deliver(uint256 amount) internal {
        stock(amount);
        vm.prank(address(host));
        token.onAccept(incoming(user, amount));
    }

    /// A delivery of `amount` for `user` that the cap refuses, with `left` of today's cap.
    function expectCapped(uint256 amount, uint256 left) internal {
        stock(amount);
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, amount, left));
        vm.prank(address(host));
        token.onAccept(incoming(user, amount));
    }

    // A fresh proxy takes its daily cap in initialize, and the views show it before anything is paid out.
    function test_InitializeSetsTheDailyCap() public view {
        assertEq(token.dailyCap(), OPEN_CAP);
        assertEq(token.usedToday(), 0);
        assertEq(token.leftToday(), OPEN_CAP);
    }

    // Deliveries pass up to the cap, the one that would go over reverts with what is left today, and the views follow.
    function test_PayoutsUpToTheCapThenOneOverReverts() public {
        capped(CAP);
        deliver(60e6);
        assertEq(token.usedToday(), 60e6);
        assertEq(token.leftToday(), 40e6);
        expectCapped(50e6, 40e6);
        deliver(40e6);
        assertEq(token.usedToday(), CAP);
        assertEq(token.leftToday(), 0);
        expectCapped(1, 0);
        assertEq(sent().balanceOf(user), CAP);
    }

    // The count starts again at 00:00 UTC: the cap is used up at 23:59:59 and all of it is free a second later.
    function test_CapResetsAtUtcMidnight() public {
        uint256 midnight = 20_000 days; // 00:00:00 UTC on 4 October 2024
        vm.prank(owner);
        token.setDailyCap(CAP);
        vm.warp(midnight - 1 days);
        deliver(30e6);
        vm.warp(midnight - 1); // 23:59:59 UTC, the same day
        assertEq(token.usedToday(), 30e6);
        deliver(70e6);
        expectCapped(1, 0);
        vm.warp(midnight);
        assertEq(token.usedToday(), 0);
        assertEq(token.leftToday(), CAP);
        deliver(CAP);
        expectCapped(1, 0);
        assertEq(sent().balanceOf(user), 2 * CAP);
    }

    // A timeout refund counts against the same cap as deliveries, so it can be refused, and it goes through on a
    // later day.
    function test_RefundsCountAgainstTheCap() public {
        setFees();
        fund(user, 100e6 + FEE);
        send(user, params(100e6));
        PostRequestTimeout memory refund = timedOut(host.lastBody(), relayer);
        capped(CAP);
        deliver(30e6);
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 100e6, 70e6));
        vm.prank(address(host));
        token.onPostRequestTimeout(refund);
        assertEq(sent().balanceOf(user), 30e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(address(host));
        token.onPostRequestTimeout(refund);
        assertEq(token.usedToday(), 100e6);
        assertEq(sent().balanceOf(user), 130e6);
        expectCapped(1, 0); // the refund used up the new day's cap
    }

    // Raising the cap mid-day frees the difference at once. Lowering it below today's use leaves nothing until
    // 00:00 UTC, when the lower cap applies in full.
    function test_RaisingAndLoweringTheCapMidDay() public {
        capped(CAP);
        deliver(60e6);
        vm.expectEmit(address(token));
        emit DailyCap.DailyCapSet(50e6);
        vm.prank(owner);
        token.setDailyCap(50e6);
        assertEq(token.usedToday(), 60e6);
        assertEq(token.leftToday(), 0);
        expectCapped(1, 0);
        vm.prank(owner);
        token.setDailyCap(150e6);
        assertEq(token.leftToday(), 90e6);
        expectCapped(90e6 + 1, 90e6);
        deliver(90e6);
        assertEq(token.leftToday(), 0);
        vm.prank(owner);
        token.setDailyCap(50e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(token.leftToday(), 50e6);
        expectCapped(50e6 + 1, 50e6);
        deliver(50e6);
    }

    // A cap of 0 pays out nothing: deliveries and refunds alike revert, with nothing left.
    function test_ZeroCapPaysOutNothing() public {
        (IncomingPostRequest memory transfer, PostRequestTimeout memory refund) = owed(relayer);
        capped(0);
        assertEq(token.leftToday(), 0);
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 5e6, 0));
        vm.prank(address(host));
        token.onAccept(transfer);
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 100e6, 0));
        vm.prank(address(host));
        token.onPostRequestTimeout(refund);
        assertEq(sent().balanceOf(user), 0);
    }

    // One transfer or refund above the whole cap is refused on every day, fresh ones too, until the owner raises the
    // cap. So the app must refuse such sends.
    function test_OneTransferAboveTheWholeCapNeverPays() public {
        setFees();
        fund(user, 150e6 + FEE);
        send(user, params(150e6));
        PostRequestTimeout memory refund = timedOut(host.lastBody(), relayer);
        capped(CAP);
        for (uint256 day = 0; day < 3; day++) {
            assertEq(token.leftToday(), CAP); // nothing paid out yet today
            expectCapped(CAP + 1, CAP);
            vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 150e6, CAP));
            vm.prank(address(host));
            token.onPostRequestTimeout(refund);
            vm.warp(vm.getBlockTimestamp() + 1 days);
        }
        vm.prank(owner);
        token.setDailyCap(CAP + 1 + 150e6);
        deliver(CAP + 1);
        vm.prank(address(host));
        token.onPostRequestTimeout(refund);
        assertEq(sent().balanceOf(user), CAP + 1 + 150e6);
    }

    // Twice the cap can leave within a second: the whole cap at 23:59:59 UTC and the whole cap again at 00:00:00.
    function test_TwoFullCapsEitherSideOfMidnight() public {
        uint256 midnight = 20_000 days; // 00:00:00 UTC on 4 October 2024
        vm.prank(owner);
        token.setDailyCap(CAP);
        vm.warp(midnight - 1);
        deliver(CAP);
        expectCapped(1, 0);
        vm.warp(midnight);
        deliver(CAP);
        expectCapped(1, 0);
        assertEq(sent().balanceOf(user), 2 * CAP);
    }

    // On a day of deliveries and refunds mixed, each takes its share of the same cap in the order it arrives, and once
    // the cap is used up the next one is refused, delivery or refund, until the next day.
    function test_MixedDayOfDeliveriesAndRefunds() public {
        setFees();
        fund(user, 55e6 + 3 * FEE);
        send(user, params(40e6));
        PostRequestTimeout memory first = timedOut(host.lastBody(), relayer);
        send(user, params(10e6));
        PostRequestTimeout memory second = timedOut(host.lastBody(), relayer);
        send(user, params(5e6));
        PostRequestTimeout memory third = timedOut(host.lastBody(), relayer);
        capped(CAP);
        deliver(30e6);
        vm.prank(address(host));
        token.onPostRequestTimeout(first);
        deliver(20e6);
        vm.prank(address(host));
        token.onPostRequestTimeout(second);
        assertEq(token.usedToday(), CAP);
        expectCapped(1, 0);
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 5e6, 0));
        vm.prank(address(host));
        token.onPostRequestTimeout(third);
        assertEq(sent().balanceOf(user), CAP);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(address(host));
        token.onPostRequestTimeout(third);
        assertEq(token.usedToday(), 5e6);
        assertEq(sent().balanceOf(user), CAP + 5e6);
    }

    // Only the owner sets the daily cap and the pauser, each with its event.
    function test_OnlyTheOwnerSetsTheCapAndThePauser() public {
        bytes memory notOwner = abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, user);
        vm.startPrank(user);
        vm.expectRevert(notOwner);
        token.setDailyCap(CAP);
        vm.expectRevert(notOwner);
        token.setPauser(user);
        vm.stopPrank();
        assertEq(token.dailyCap(), OPEN_CAP);
        assertEq(token.pauser(), address(0));
        vm.startPrank(owner);
        vm.expectEmit(address(token));
        emit DailyCap.DailyCapSet(CAP);
        token.setDailyCap(CAP);
        vm.expectEmit(address(token));
        emit HFT.PauserSet(pauser);
        token.setPauser(pauser);
        vm.stopPrank();
        assertEq(token.dailyCap(), CAP);
        assertEq(token.pauser(), pauser);
    }

    // The pauser pauses, which stops deliveries and refunds, but cannot unpause. The owner unpauses and both go.
    function test_PauserPausesAndOnlyTheOwnerUnpauses() public {
        (IncomingPostRequest memory transfer, PostRequestTimeout memory refund) = owed(relayer);
        vm.prank(owner);
        token.setPauser(pauser);
        vm.prank(pauser);
        token.pause();
        assertTrue(token.paused());
        bytes memory isPaused = abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector);
        vm.expectRevert(isPaused);
        vm.prank(address(host));
        token.onAccept(transfer);
        vm.expectRevert(isPaused);
        vm.prank(address(host));
        token.onPostRequestTimeout(refund);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, pauser));
        vm.prank(pauser);
        token.unpause();
        assertTrue(token.paused());
        vm.prank(owner);
        token.unpause();
        assertFalse(token.paused());
        vm.startPrank(address(host));
        token.onAccept(transfer);
        token.onPostRequestTimeout(refund);
        vm.stopPrank();
        assertEq(sent().balanceOf(user), 105e6);
    }

    // The pauser can do nothing but pause: every owner call reverts for it, and it is not the host.
    function test_PauserCanDoNothingElse() public {
        vm.prank(owner);
        token.setPauser(pauser);
        bytes memory notOwner = abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, pauser);
        vm.startPrank(pauser);
        vm.expectRevert(notOwner);
        token.unpause();
        vm.expectRevert(notOwner);
        token.setDailyCap(OPEN_CAP + 1);
        vm.expectRevert(notOwner);
        token.setPauser(user);
        vm.expectRevert(notOwner);
        token.setRelayer(pauser, true);
        vm.expectRevert(notOwner);
        token.setFee(polkadex, 0, 1);
        vm.expectRevert(notOwner);
        token.removeFee(polkadex);
        vm.expectRevert(notOwner);
        token.setFeeCollector(pauser);
        vm.expectRevert(notOwner);
        token.setMaxDataLength(64);
        vm.expectRevert(notOwner);
        token.setMinAmount(polkadex, 1);
        vm.expectRevert(notOwner);
        token.setHost(pauser);
        vm.expectRevert(notOwner);
        token.addChain(polkadex, abi.encodePacked(pauser));
        vm.expectRevert(notOwner);
        token.removeChain(polkadex);
        vm.expectRevert(notOwner);
        token.transferOwnership(pauser);
        vm.expectRevert(HyperApp.UnauthorizedCall.selector);
        token.onAccept(incoming(pauser, 1));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        token.initializeDailyCap(OPEN_CAP + 1);
        token.pause();
        vm.stopPrank();
        assertTrue(token.paused());
        assertEq(token.owner(), owner);
        assertEq(token.dailyCap(), OPEN_CAP);
        assertEq(token.pauser(), pauser);
        assertFalse(token.isRelayer(pauser));
    }

    // Neither someone else nor a cleared pauser can pause. Clearing emits PauserSet with the zero address.
    function test_RevertWhen_PauseByOtherThanOwnerOrPauser() public {
        vm.expectRevert(abi.encodeWithSelector(HFT.UnauthorizedPauser.selector, user));
        vm.prank(user);
        token.pause();
        vm.startPrank(owner);
        token.setPauser(pauser);
        vm.expectEmit(address(token));
        emit HFT.PauserSet(address(0));
        token.setPauser(address(0));
        vm.stopPrank();
        assertEq(token.pauser(), address(0));
        vm.expectRevert(abi.encodeWithSelector(HFT.UnauthorizedPauser.selector, pauser));
        vm.prank(pauser);
        token.pause();
        assertFalse(token.paused());
        vm.prank(owner);
        token.pause(); // the owner always can
        assertTrue(token.paused());
    }

    // A stolen pauser key can pause again right after the owner unpauses. One Safe batch that clears the pauser and
    // unpauses in the same transaction leaves the contract unpaused with no pauser, and the old key cannot pause again.
    function test_SafeBatchClearsThePauserAndUnpauses() public {
        MockSafeBatch safe = new MockSafeBatch();
        vm.startPrank(owner);
        token.setPauser(pauser);
        token.transferOwnership(address(safe));
        vm.stopPrank();
        vm.prank(pauser);
        token.pause();
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeCall(IPaidSends.unpause, ());
        safe.execute(address(token), calls);
        assertFalse(token.paused());
        vm.prank(pauser);
        token.pause(); // unpausing alone leaves the key free to pause again at once
        assertTrue(token.paused());
        calls = new bytes[](2);
        calls[0] = abi.encodeCall(IPaidSends.setPauser, (address(0)));
        calls[1] = abi.encodeCall(IPaidSends.unpause, ());
        safe.execute(address(token), calls);
        assertFalse(token.paused());
        assertEq(token.pauser(), address(0));
        vm.expectRevert(abi.encodeWithSelector(HFT.UnauthorizedPauser.selector, pauser));
        vm.prank(pauser);
        token.pause();
        assertFalse(token.paused());
    }

    // A proxy deployed with its cap is already at version 2, so initializeDailyCap never runs on it: not for a user,
    // not for the owner, and not for the ProxyAdmin inside an upgrade. Only setDailyCap changes the cap.
    function test_RevertWhen_InitializeDailyCapOnAFreshProxy() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(user);
        token.initializeDailyCap(1);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(owner);
        token.initializeDailyCap(1);
        address next = implementation();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        upgrade(address(token), next, abi.encodeCall(IPaidSends.initializeDailyCap, (1)));
        assertEq(token.dailyCap(), OPEN_CAP);
    }

    // initialize runs only on a proxy that was never initialized: not again on a fresh one, and not on a proxy
    // upgraded from the implementation before the cap, where it would hand the token to someone else.
    function test_RevertWhen_InitializeOnAnInitializedProxy() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        initializeAgain(user);
        address proxy = deployV1();
        upgrade(proxy, implementation(), "");
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        initializeAgain(user);
        upgrade(proxy, implementation(), abi.encodeCall(IPaidSends.initializeDailyCap, (CAP)));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        initializeAgain(user);
        assertEq(token.owner(), owner);
        assertEq(token.dailyCap(), CAP);
    }

    /// What a live proxy on the implementation before the daily cap has set: the Polkadex peer, the relayer, the
    /// minimum send, the fee and the collector.
    function configureV1(address proxy) internal {
        token = IPaidSends(proxy);
        vm.startPrank(owner);
        token.addChain(polkadex, pallet);
        token.setRelayer(relayer, true);
        token.setMinAmount(polkadex, 10e6);
        vm.stopPrank();
        setFees();
    }

    // A proxy on the implementation before the daily cap upgrades in place through upgradeAndCall, which sets the cap
    // in the same transaction: funds, fee, collector, relayer, minimum and every older slot stay, and the cap applies
    // at once. The cap can be set this way only once.
    function test_UpgradeFromV1KeepsStateAndSetsTheCap() public {
        address proxy = deployV1();
        uint256 held = custody();
        bytes32[] memory before = slots(proxy, capSlot());
        assertEq(vm.load(proxy, bytes32(capSlot())), bytes32(0));

        upgrade(proxy, implementation(), CAP);

        assertEq(slots(proxy, capSlot()), before);
        assertEq(custody(), held);
        assertEq(sent().balanceOf(user), 400e6 - FEE);
        assertEq(sent().balanceOf(collector), FEE);
        assertEq(token.owner(), owner);
        assertEq(token.host(), address(host));
        assertEq(token.supportedChain(polkadex), pallet);
        assertTrue(token.isRelayer(relayer));
        (bool set, uint256 fee, uint256 unit) = token.feeOf(polkadex);
        assertTrue(set);
        assertEq(fee, FEE);
        assertEq(unit, 1);
        assertEq(token.feeCollector(), collector);
        assertEq(token.minAmountOf(polkadex), 10e6);
        assertEq(token.dailyCap(), CAP);
        assertEq(token.usedToday(), 0);
        assertEq(token.leftToday(), CAP);
        assertEq(token.pauser(), address(0));
        assertFalse(token.paused());
        expectCapped(CAP + 1, CAP);
        deliver(CAP);
        expectCapped(1, 0);
        address next = implementation();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        upgrade(proxy, next, abi.encodeCall(IPaidSends.initializeDailyCap, (OPEN_CAP)));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertDailyCapSlots(proxy, capSlot(), CAP);
    }

    // An upgrade that leaves initializeDailyCap out fails closed: the cap is 0, so nothing is paid out until the
    // owner sets one, and initializeDailyCap stays closed to the owner and everyone else outside an upgrade.
    function test_UpgradeWithoutTheCapPaysOutNothing() public {
        address proxy = deployV1();
        upgrade(proxy, implementation(), "");
        vm.expectRevert(abi.encodeWithSelector(HFT.NotProxyAdmin.selector, owner));
        vm.prank(owner);
        token.initializeDailyCap(OPEN_CAP);
        assertCapStartsClosed(proxy, 5e6);
    }

    function admin(address proxy) internal view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
    }

    /// Upgrades `proxy` to `implementation` through its ProxyAdmin, as the owner, calling `data` in the same
    /// transaction.
    function upgrade(address proxy, address newImplementation, bytes memory data) internal {
        vm.prank(owner);
        admin(proxy).upgradeAndCall(ITransparentUpgradeableProxy(proxy), newImplementation, data);
    }

    /// Upgrades `proxy` to `implementation` with the daily cap set to `cap` in the same transaction.
    function upgrade(address proxy, address newImplementation, uint256 cap) internal {
        vm.expectEmit(proxy);
        emit DailyCap.DailyCapSet(cap);
        upgrade(proxy, newImplementation, abi.encodeCall(IPaidSends.initializeDailyCap, (cap)));
    }

    /// The appended state after setFees: the fee map at `base`, the collector at base + 1, the cap at base + 2.
    function assertBridgeFeeSlots(address proxy, uint256 base) internal view {
        bytes memory dest = polkadex;
        bytes32 entry = keccak256(abi.encodePacked(dest, base));
        assertEq(vm.load(proxy, entry), bytes32(uint256(1))); // Fee.set
        assertEq(vm.load(proxy, bytes32(uint256(entry) + 1)), bytes32(FEE)); // Fee.amount
        assertEq(vm.load(proxy, bytes32(uint256(entry) + 2)), bytes32(uint256(1))); // Fee.unit
        assertEq(vm.load(proxy, bytes32(base + 1)), bytes32(uint256(uint160(collector))));
        assertEq(vm.load(proxy, bytes32(base + 2)), bytes32(0)); // no data allowed yet
    }

    /// The allowlist after the fee state: the mapping at `base` holds the relayer.
    function assertRelayerSlot(address proxy, uint256 base) internal view {
        assertEq(vm.load(proxy, keccak256(abi.encode(relayer, base))), bytes32(uint256(1)));
    }

    /// The daily cap after the minimums: the cap at `base`, the day counted at base + 1 and what it paid out at
    /// base + 2. Then the pauser at base + 3, none until set.
    function assertDailyCapSlots(address proxy, uint256 base, uint256 cap) internal {
        token = IPaidSends(proxy);
        assertEq(vm.load(proxy, bytes32(base)), bytes32(cap));
        assertEq(vm.load(proxy, bytes32(base + 3)), bytes32(0));
        deliver(3e6);
        assertEq(vm.load(proxy, bytes32(base + 1)), bytes32(vm.getBlockTimestamp() / 1 days));
        assertEq(vm.load(proxy, bytes32(base + 2)), bytes32(token.usedToday()));
        vm.prank(owner);
        token.setPauser(pauser);
        assertEq(vm.load(proxy, bytes32(base + 3)), bytes32(uint256(uint160(pauser))));
    }

    /// After an upgrade that leaves the cap out, it is 0 and nothing is paid out, until the owner sets it.
    function assertCapStartsClosed(address proxy, uint256 amount) internal {
        token = IPaidSends(proxy);
        assertEq(token.dailyCap(), 0);
        expectCapped(amount, 0);
        vm.prank(owner);
        token.setDailyCap(amount);
        deliver(amount);
        assertEq(token.leftToday(), 0);
    }

    /// The minimums after the allowlist: none after an upgrade, then the mapping at `base` holds the one set.
    function assertMinAmountSlot(address proxy, uint256 base) internal {
        bytes memory dest = polkadex;
        assertEq(IPaidSends(proxy).minAmountOf(polkadex), 0);
        vm.prank(owner);
        IPaidSends(proxy).setMinAmount(polkadex, 10e6);
        assertEq(vm.load(proxy, keccak256(abi.encodePacked(dest, base))), bytes32(uint256(10e6)));
    }

    /// After an upgrade the allowlist is empty, so a delivery reverts until the owner allows the relayer, which is
    /// why an upgrade sets it in the same run. Then `amount` arrives for `user`.
    function assertAllowlistStartsEmpty(address proxy, uint256 amount) internal {
        token = IPaidSends(proxy);
        IncomingPostRequest memory transfer = incoming(user, amount);
        assertFalse(token.isRelayer(relayer));
        vm.expectRevert(abi.encodeWithSelector(HFT.UnauthorizedRelayer.selector, relayer));
        vm.prank(address(host));
        token.onAccept(transfer);
        vm.prank(owner);
        token.setRelayer(relayer, true);
        vm.prank(address(host));
        token.onAccept(transfer);
    }

    function slots(address proxy, uint256 count) internal view returns (bytes32[] memory values) {
        values = new bytes32[](count);
        for (uint256 i = 0; i < count; i++) {
            values[i] = vm.load(proxy, bytes32(i));
        }
    }

    /// After an upgrade, sends fail closed until the owner sets the fee and the collector, then pay it.
    function assertFailsClosedThenPays(address proxy, uint256 balance) internal {
        token = IPaidSends(proxy);
        expectRevertedSend(BridgeFees.FeeNotSet.selector, params(100e6));
        setFees();
        send(user, params(100e6));
        assertEq(sent().balanceOf(user), balance - 100e6 - FEE);
        assertEq(sent().balanceOf(collector), FEE);
    }
}

contract PolkadexHyperFungibleTokenTest is PaidSendsTest {
    function deploy() internal override returns (IPaidSends) {
        bytes memory init = abi.encodeCall(HFT.initialize, ("Polkadex", "PDEX", owner, OPEN_CAP));
        address proxy = address(new TransparentUpgradeableProxy(address(new HFT()), owner, init));
        vm.prank(owner);
        HFT(proxy).configure(HFT.ConfigOptions({host: address(host), dispatcher: address(0)}));
        return IPaidSends(proxy);
    }

    function implementation() internal override returns (address) {
        return address(new HFT());
    }

    function capSlot() internal pure override returns (uint256) {
        return 8;
    }

    function initializeAgain(address by) internal override {
        vm.prank(by);
        HFT(address(token)).initialize("Polkadex", "PDEX", by, OPEN_CAP);
    }

    function deployV1() internal override returns (address proxy) {
        bytes memory init = abi.encodeCall(HFTv1.initialize, ("Polkadex", "PDEX", owner));
        proxy = address(new TransparentUpgradeableProxy(address(new HFTv1()), owner, init));
        vm.prank(owner);
        HFTv1(proxy).configure(HFTv1.ConfigOptions({host: address(host), dispatcher: address(0xd15)}));
        configureV1(proxy);
        fund(user, 500e6);
        send(user, params(100e6));
    }

    function sent() internal view override returns (IERC20) {
        return IERC20(address(token));
    }

    function fund(address who, uint256 amount) internal override {
        vm.prank(address(host));
        token.onAccept(incoming(who, amount));
    }

    function custody() internal view override returns (uint256) {
        return sent().totalSupply();
    }

    function custodyDelta(uint256 before) internal view override returns (uint256) {
        return before - custody();
    }

    function stock(uint256) internal override {}

    function shortError(uint256 have, uint256 need) internal view override returns (bytes memory) {
        return abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, user, have, need);
    }

    // An existing upstream proxy upgrades in place: balances, settings and the upstream slots stay.
    function test_UpgradeKeepsBalancesAndSettings() public {
        bytes memory init = abi.encodeCall(UpstreamHFT.initialize, ("Polkadex", "PDEX", owner));
        address proxy = address(new TransparentUpgradeableProxy(address(new UpstreamHFT()), owner, init));
        vm.startPrank(owner);
        UpstreamHFT(proxy).configure(UpstreamHFT.ConfigOptions({host: address(host), dispatcher: address(0xd15)}));
        UpstreamHFT(proxy).addChain(polkadex, pallet);
        vm.stopPrank();
        vm.prank(address(host));
        UpstreamHFT(proxy).onAccept(incoming(user, 500e6));
        bytes32[] memory before = slots(proxy, 3);
        assertEq(before[0], bytes32(uint256(uint160(address(host)))));
        assertEq(before[1], bytes32(uint256(uint160(address(0xd15)))));

        upgrade(proxy, address(new HFT()), OPEN_CAP);

        HFT upgraded = HFT(proxy);
        assertEq(upgraded.balanceOf(user), 500e6);
        assertEq(upgraded.totalSupply(), 500e6);
        assertEq(upgraded.name(), "Polkadex");
        assertEq(upgraded.symbol(), "PDEX");
        assertEq(upgraded.owner(), owner);
        assertEq(upgraded.host(), address(host));
        assertEq(upgraded.dispatcher(), address(0xd15));
        assertEq(upgraded.supportedChain(polkadex), pallet);
        assertEq(upgraded.minAmountOf(polkadex), 0);
        assertEq(upgraded.dailyCap(), OPEN_CAP);
        assertAllowlistStartsEmpty(proxy, 1e6);
        assertEq(upgraded.balanceOf(user), 501e6);
        assertFailsClosedThenPays(proxy, 501e6);
        assertEq(slots(proxy, 3), before);
        assertBridgeFeeSlots(proxy, 3);
        assertRelayerSlot(proxy, 6);
        assertMinAmountSlot(proxy, 7);
        assertRelayerSlot(proxy, 6);
        assertDailyCapSlots(proxy, 8, OPEN_CAP);
    }
}

contract PolkadexWrappedHyperFungibleTokenTest is PaidSendsTest {
    TestUSDT internal usdt = new TestUSDT(address(this));

    function deploy() internal override returns (IPaidSends) {
        address proxy = address(
            new TransparentUpgradeableProxy(
                address(new WHFT()), owner, abi.encodeCall(WHFT.initialize, (owner, OPEN_CAP))
            )
        );
        configure(proxy, address(usdt), false);
        return IPaidSends(proxy);
    }

    function implementation() internal override returns (address) {
        return address(new WHFT());
    }

    function capSlot() internal pure override returns (uint256) {
        return 9;
    }

    function initializeAgain(address by) internal override {
        vm.prank(by);
        WHFT(payable(address(token))).initialize(by, OPEN_CAP);
    }

    function deployV1() internal override returns (address proxy) {
        bytes memory init = abi.encodeCall(WHFTv1.initialize, (owner));
        proxy = address(new TransparentUpgradeableProxy(address(new WHFTv1()), owner, init));
        vm.prank(owner);
        WHFTv1(payable(proxy)).configure(
            WHFTv1.WrappedConfigOptions({
                host: address(host), dispatcher: address(0xd15), underlying: address(usdt), isWeth: false
            })
        );
        configureV1(proxy);
        fund(user, 500e6);
        send(user, params(100e6));
    }

    function configure(address proxy, address underlying, bool isWeth) internal {
        vm.prank(owner);
        WHFT(payable(proxy)).configure(
            WHFT.WrappedConfigOptions({host: address(host), dispatcher: address(0), underlying: underlying, isWeth: isWeth})
        );
    }

    function sent() internal view override returns (IERC20) {
        return IERC20(address(usdt));
    }

    function fund(address who, uint256 amount) internal override {
        usdt.mint(who, amount);
        vm.prank(who);
        usdt.approve(address(token), amount);
    }

    function custody() internal view override returns (uint256) {
        return usdt.balanceOf(address(token));
    }

    function custodyDelta(uint256 before) internal view override returns (uint256) {
        return custody() - before;
    }

    function stock(uint256 amount) internal override {
        usdt.mint(address(token), amount);
    }

    function shortError(uint256 have, uint256 need) internal view override returns (bytes memory) {
        return abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(token), have, need);
    }

    // The allowance must cover the amount plus the fee: the fee is pulled first, then the amount.
    function test_AllowanceMustCoverAmountPlusFee() public {
        setFees();
        usdt.mint(user, 100e6 + FEE);
        vm.prank(user);
        usdt.approve(address(token), 100e6);
        bytes4 short = IERC20Errors.ERC20InsufficientAllowance.selector;
        vm.expectRevert(abi.encodeWithSelector(short, address(token), 100e6 - FEE, 100e6));
        send(user, params(100e6));
        vm.prank(user);
        usdt.approve(address(token), 100e6 + FEE);
        send(user, params(100e6));
        assertEq(usdt.balanceOf(collector), FEE);
        assertEq(usdt.balanceOf(address(token)), 100e6);
    }

    // configure refuses WETH: send does not wrap, so ETH sent as the amount would only pay the host's fee swap.
    function test_RevertWhen_ConfiguredForWeth() public {
        vm.expectRevert(WHFT.WethNotSupported.selector);
        configure(address(token), address(usdt), true);
        assertFalse(WHFT(payable(address(token))).isWeth());
    }

    // An existing upstream wrapper upgrades in place: locked funds, settings and the upstream slots stay.
    function test_UpgradeKeepsLockedFundsAndSettings() public {
        bytes memory init = abi.encodeCall(UpstreamWHFT.initialize, (owner));
        address proxy = address(new TransparentUpgradeableProxy(address(new UpstreamWHFT()), owner, init));
        vm.startPrank(owner);
        UpstreamWHFT(payable(proxy)).configure(
            UpstreamWHFT.WrappedConfigOptions({
                host: address(host),
                dispatcher: address(0xd15),
                underlying: address(usdt),
                isWeth: false
            })
        );
        UpstreamWHFT(payable(proxy)).addChain(polkadex, pallet);
        vm.stopPrank();
        usdt.mint(user, 500e6);
        vm.prank(user);
        usdt.approve(proxy, 200e6);
        vm.prank(user);
        IPaidSends(proxy).send(params(200e6)); // the upstream send locks 200 with no fee
        bytes32[] memory before = slots(proxy, 4);
        assertEq(before[2], bytes32(uint256(uint160(address(usdt))))); // _underlying, _isWeth false

        upgrade(proxy, address(new WHFT()), OPEN_CAP);

        WHFT upgraded = WHFT(payable(proxy));
        assertEq(usdt.balanceOf(proxy), 200e6);
        assertEq(upgraded.owner(), owner);
        assertEq(upgraded.host(), address(host));
        assertEq(upgraded.dispatcher(), address(0xd15));
        assertEq(upgraded.underlying(), address(usdt));
        assertFalse(upgraded.isWeth());
        assertEq(upgraded.supportedChain(polkadex), pallet);
        assertEq(upgraded.minAmountOf(polkadex), 0);
        assertEq(upgraded.dailyCap(), OPEN_CAP);
        assertAllowlistStartsEmpty(proxy, 50e6); // the locked funds still pay out, once the relayer is allowed
        assertEq(usdt.balanceOf(user), 350e6);
        vm.prank(user);
        usdt.approve(proxy, 100e6 + FEE);
        assertFailsClosedThenPays(proxy, 350e6);
        assertEq(slots(proxy, 4), before);
        assertBridgeFeeSlots(proxy, 4);
        assertRelayerSlot(proxy, 7);
        assertMinAmountSlot(proxy, 8);
        assertRelayerSlot(proxy, 7);
        assertDailyCapSlots(proxy, 9, OPEN_CAP);
    }

    // An upstream wrapper configured for WETH before its upgrade still pays out in ETH, or in WETH to a recipient that
    // cannot take ETH. Both count against the cap, deliveries and refunds alike, on a mixed day.
    function test_WethPathCountsAgainstTheCap() public {
        MockWETH weth = new MockWETH();
        bytes memory init = abi.encodeCall(UpstreamWHFT.initialize, (owner));
        address proxy = address(new TransparentUpgradeableProxy(address(new UpstreamWHFT()), owner, init));
        vm.startPrank(owner);
        UpstreamWHFT(payable(proxy)).configure(
            UpstreamWHFT.WrappedConfigOptions({
                host: address(host), dispatcher: address(0), underlying: address(weth), isWeth: true
            })
        );
        UpstreamWHFT(payable(proxy)).addChain(polkadex, pallet);
        vm.stopPrank();
        vm.deal(address(this), 200e6);
        weth.deposit{value: 200e6}();
        assertTrue(weth.transfer(proxy, 200e6)); // what earlier sends locked
        upgrade(proxy, address(new WHFT()), CAP);
        token = IPaidSends(proxy);
        assertTrue(WHFT(payable(proxy)).isWeth());
        vm.prank(owner);
        token.setRelayer(relayer, true);
        bytes memory from = abi.encodePacked(user);
        bytes memory body =
            abi.encode(HFT.Message({from: from, to: abi.encodePacked(bytes32(uint256(7))), amount: 50e6, data: ""}));
        PostRequestTimeout memory refund = timedOut(body, relayer);

        address noEth = address(new RefusesEth());

        vm.startPrank(address(host));
        token.onAccept(incoming(user, 60e6));
        assertEq(user.balance, 60e6);
        token.onAccept(incoming(noEth, 30e6)); // paid in WETH
        assertEq(weth.balanceOf(noEth), 30e6);
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 50e6, 10e6));
        token.onAccept(incoming(user, 50e6));
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 50e6, 10e6));
        token.onPostRequestTimeout(refund);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        token.onPostRequestTimeout(refund);
        token.onAccept(incoming(user, 40e6));
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 11e6, 10e6));
        token.onAccept(incoming(noEth, 11e6));
        token.onAccept(incoming(noEth, 10e6));
        vm.expectRevert(abi.encodeWithSelector(DailyCap.DailyCapExceeded.selector, 1, 0));
        token.onAccept(incoming(user, 1));
        vm.stopPrank();
        assertEq(user.balance, 150e6);
        assertEq(weth.balanceOf(noEth), 40e6);
        assertEq(token.usedToday(), CAP);
        assertEq(weth.balanceOf(proxy), 10e6);
    }
}
