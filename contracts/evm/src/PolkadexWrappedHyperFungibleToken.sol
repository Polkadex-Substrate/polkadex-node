// Copyright (C) Polytope Labs Ltd.
// SPDX-License-Identifier: Apache-2.0
// Modified by The Polkadex Authors in 2026: paid sends, size caps, minimum sends, an owner-set host, no WETH, a
// relayer allowlist, a daily cap on what is paid out, a pause-only role.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
// 	http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
pragma solidity ^0.8.17;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ERC165Upgradeable} from "@openzeppelin/contracts-upgradeable/utils/introspection/ERC165Upgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IWrappedHyperFungibleToken} from "@hyperbridge/core/interfaces/IHyperFungibleToken.sol";
import {PostRequest} from "@hyperbridge/core/libraries/Message.sol";
import {DispatchPost, IDispatcher} from "@hyperbridge/core/interfaces/IDispatcher.sol";
import {IncomingPostRequest, PostRequestTimeout} from "@hyperbridge/core/interfaces/IApp.sol";
import {ICallDispatcher} from "@hyperbridge/core/interfaces/ICallDispatcher.sol";
import {IWETH} from "@hyperbridge/core/interfaces/IWETH.sol";
import {HyperApp} from "@hyperbridge/core/apps/HyperApp.sol";
import {PolkadexHyperFungibleToken} from "./PolkadexHyperFungibleToken.sol";
import {BridgeFees} from "./BridgeFees.sol";
import {DailyCap} from "./DailyCap.sol";

/**
 * @title PolkadexWrappedHyperFungibleToken
 * @author Polytope Labs; modified by The Polkadex Authors
 * @notice Polytope's WrappedHyperFungibleTokenUpgradeable with paid sends: each send pays the owner-set fee for
 * its destination, in the underlying token, to the fee collector before the lock, and reverts while either is
 * unset, so the allowance must cover the amount plus the fee. `send` no longer wraps native ETH (that path skipped
 * the token fee) and `configure` refuses WETH; msg.value pays Hyperbridge only. `to` is capped at 32 bytes and `data` at an owner-set length,
 * and the owner can move the wrapper to another host. Deliveries and timeouts are taken only from relayers the owner
 * allows, a send below the owner-set minimum for its destination reverts, and ownership cannot be renounced. What
 * deliveries and timeout refunds pay out together is capped per UTC day by the owner, on the WETH path too, and a
 * pauser the owner sets can pause but not unpause. The storage is the upstream layout with the new state after it, so
 * an upstream proxy can upgrade to this contract.
 *
 * Upgradeable cross-chain wrapper for existing ERC20 tokens.
 * Locks the underlying token on the source chain and mints/unlocks on the destination chain.
 *
 * @dev Inherits HyperApp for cross-chain message handling and OwnableUpgradeable for configuration.
 * The owner configures which chains this wrapper can communicate with, the address of the
 * corresponding deployment on each chain, and the underlying ERC20 token.
 *
 * When isWeth is true, incoming transfers and timeout refunds unwrap the underlying WETH to native ETH.
 *
 * Supports optional calldata execution on the destination chain via CallDispatcher,
 * enabling composable cross-chain interactions (e.g., transfer-and-swap).
 */
contract PolkadexWrappedHyperFungibleToken is
    Initializable,
    ERC165Upgradeable,
    HyperApp,
    OwnableUpgradeable,
    PausableUpgradeable
{
    using SafeERC20 for IERC20;
    using BridgeFees for BridgeFees.Config;
    using DailyCap for DailyCap.State;

    /**
     * @title WrappedConfigOptions
     * @notice Configuration parameters for WrappedHyperFungibleTokenUpgradeable
     */
    struct WrappedConfigOptions {
        /// @notice Address of the ISMP host contract on this chain
        address host;
        /// @notice Address of the CallDispatcher contract for executing calldata on receive
        address dispatcher;
        /// @notice Address of the underlying ERC20 token to wrap
        address underlying;
        /// @notice Whether the underlying token is WETH (enables native ETH refunds on timeout); Polkadex: must be false
        bool isWeth;
    }

    /// @notice Thrown when the provided bytes are too short to extract an address
    error InvalidAddress(uint256 length);

    /// @notice Thrown when a native ETH transfer fails during timeout refund
    error TransferFailed();

    /// @notice Thrown when attempting to send to or receive from an unconfigured chain
    error UnsupportedChain();

    /// @notice Polkadex: thrown when configure asks for WETH, which send no longer wraps
    error WethNotSupported();

    /**
     * @notice Thrown when the source address of an incoming message does not match the
     * expected contract address for that chain
     */
    error UnauthorizedSource();

    /// @notice Polkadex: thrown when a delivery or a timeout comes from a relayer the owner has not allowed
    error UnauthorizedRelayer(address relayer);

    /// @notice Polkadex: thrown by renounceOwnership, which is disabled so the owner cannot be lost by mistake
    error RenounceDisabled();

    /// @notice Polkadex: thrown when a send is below the minimum for its destination
    error BelowMinimum(uint256 amount, uint256 minimum);

    /// @notice Polkadex: thrown when an account that is neither the owner nor the pauser calls pause
    error UnauthorizedPauser(address account);

    /// @notice Polkadex: thrown when initializeDailyCap is called other than by the ProxyAdmin, in an upgrade
    error NotProxyAdmin(address caller);

    /// @notice Address of the ISMP host contract on this chain
    address internal _host;

    /// @notice Address of the CallDispatcher contract for executing destination calldata
    address internal _dispatcher;

    /// @notice The underlying ERC20 token being wrapped for cross-chain transfers
    address internal _underlying;

    /// @notice Whether the underlying token is WETH
    bool internal _isWeth;

    /**
     * @notice Maps chain identifiers to the module ID of the peer on that chain.
     * An empty value means the chain is not supported.
     */
    mapping(bytes => bytes) internal _supportedChains;

    /// @notice Polkadex: fees, fee collector and `data` cap, after the upstream storage
    BridgeFees.Config internal _bridgeFees;

    /// @notice Polkadex: the relayers allowed to deliver requests and submit timeouts, after the fee state
    mapping(address => bool) private _relayers;

    /// @notice Polkadex: the smallest amount a send to each destination may carry, after the allowlist (0 for none)
    mapping(bytes => uint256) private _minAmounts;

    /// @notice Polkadex: the most paid out per UTC day and what was paid out today, after the minimums
    DailyCap.State private _dailyCap;

    /// @notice Polkadex: the account that can pause besides the owner, after the daily cap (0 for none)
    address private _pauser;

    /**
     * @notice Emitted when tokens are locked and a cross-chain transfer is dispatched
     * @param from The sender on the source chain
     * @param to The recipient on the destination chain
     * @param dest The destination chain identifier
     * @param amount The amount of tokens sent
     * @param commitment The ISMP request commitment hash for tracking
     */
    event Sent(address from, bytes to, string dest, uint256 amount, bytes32 commitment);

    /**
     * @notice Emitted when tokens are unlocked from an incoming cross-chain transfer
     * @param from The original sender on the source chain
     * @param to The recipient on this chain
     * @param source The source chain identifier
     * @param amount The amount of tokens unlocked
     */
    event Received(bytes from, address to, string source, uint256 amount);

    /**
     * @notice Emitted when tokens are refunded after a cross-chain transfer timeout
     * @param to The original sender being refunded
     * @param amount The amount of tokens refunded
     */
    event Refunded(address to, uint256 amount);

    /// @notice Polkadex: the owner moved the wrapper to another host
    event HostSet(address host);

    /// @notice Polkadex: the owner allowed a relayer, or removed it
    event RelayerSet(address indexed relayer, bool allowed);

    /// @notice Polkadex: the owner set the minimum send to a destination
    event MinAmountSet(bytes dest, uint256 amount);

    /// @notice Polkadex: the owner set the pauser, or cleared it with the zero address
    event PauserSet(address indexed pauser);

    /// @notice Polkadex: a delivery or a timeout passes only when the relayer that submitted it is allowed
    modifier onlyRelayer(address relayer) {
        if (!_relayers[relayer]) revert UnauthorizedRelayer(relayer);
        _;
    }

    /// @notice Polkadex: only on a proxy that was never initialized, where `initializer` would run
    modifier onlyFresh() {
        if (_getInitializedVersion() != 0) revert InvalidInitialization();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes the contract with the given owner and daily cap. Polkadex: only on a proxy that was never
     * initialized, and as version 2, the version initializeDailyCap sets, so initializeDailyCap never runs after it.
     * @param initialOwner The address that will own this contract
     * @param initialDailyCap Polkadex: the most deliveries and timeout refunds may pay out per UTC day (0 for nothing)
     */
    function initialize(address initialOwner, uint256 initialDailyCap) public virtual onlyFresh reinitializer(2) {
        __WrappedHyperFungibleToken_init(initialOwner);
        _dailyCap.set(initialDailyCap);
    }

    /**
     * @notice Polkadex: sets the daily cap on a proxy initialized before the cap existed, in the transaction that
     * upgrades it: `ProxyAdmin.upgradeAndCall(proxy, implementation, abi.encodeCall(initializeDailyCap, (cap)))`. So
     * the proxy never runs this implementation without a cap. Only the proxy's ProxyAdmin can call it, which it does
     * only inside an upgrade, and only once. A proxy deployed with initialize is at version 2 already, so this never
     * runs on it.
     * @param initialDailyCap The most deliveries and timeout refunds may pay out per UTC day (0 for nothing)
     */
    function initializeDailyCap(uint256 initialDailyCap) external reinitializer(2) {
        if (msg.sender != ERC1967Utils.getAdmin()) revert NotProxyAdmin(msg.sender);
        _dailyCap.set(initialDailyCap);
    }

    /**
     * @notice Initializes the inherited upgradeable modules for derived contracts
     * @param initialOwner The address that will own this contract
     */
    function __WrappedHyperFungibleToken_init(address initialOwner) internal virtual onlyInitializing {
        __ERC165_init();
        __Ownable_init(initialOwner);
        __Pausable_init();
    }

    /**
     * @notice Returns the ISMP host address for this chain
     * @return The host contract address
     */
    function host() public view override returns (address) {
        return _host;
    }

    /**
     * @notice Returns the address of the underlying ERC20 token
     * @return The underlying token address
     */
    function underlying() public view returns (address) {
        return _underlying;
    }

    /**
     * @notice Returns the CallDispatcher address
     * @return The dispatcher contract address
     */
    function dispatcher() public view returns (address) {
        return _dispatcher;
    }

    /**
     * @notice Returns whether the underlying token is WETH
     * @return True if the underlying token is WETH
     */
    function isWeth() public view returns (bool) {
        return _isWeth;
    }

    /**
     * @notice Returns the module ID of the peer on a given chain
     * @param chainId The chain identifier
     * @return The module ID of the peer on the specified chain
     */
    function supportedChain(bytes calldata chainId) public view returns (bytes memory) {
        return _supportedChains[chainId];
    }

    /**
     * @notice Configures the host, dispatcher, and underlying token addresses
     * @dev Only callable by the contract owner
     * @param options The configuration parameters
     */
    function configure(WrappedConfigOptions calldata options) external onlyOwner {
        // Polkadex: send does not wrap, so ETH sent as the amount would only pay the host's fee swap
        if (options.isWeth) revert WethNotSupported();
        if (_host == address(0)) {
            _host = options.host;
        }
        _dispatcher = options.dispatcher;
        _underlying = options.underlying;
        _isWeth = options.isWeth;
    }

    /// @notice Polkadex: moves the wrapper to another host; `onlyHost` reads it on every call
    function setHost(address newHost) external onlyOwner {
        if (newHost == address(0)) revert BridgeFees.ZeroAddress();
        _host = newHost;
        emit HostSet(newHost);
    }

    /// @notice Polkadex: allows a relayer for deliveries and timeouts, or removes it. The list starts empty.
    function setRelayer(address relayer, bool allowed) external onlyOwner {
        if (relayer == address(0)) revert BridgeFees.ZeroAddress();
        _relayers[relayer] = allowed;
        emit RelayerSet(relayer, allowed);
    }

    /// @notice Polkadex: whether the owner allows `relayer` to deliver requests and submit timeouts
    function isRelayer(address relayer) external view returns (bool) {
        return _relayers[relayer];
    }

    /// @notice Polkadex: sets the smallest amount a send to `dest` may carry, so it can always arrive (0 for none)
    function setMinAmount(bytes calldata dest, uint256 amount) external onlyOwner {
        _minAmounts[dest] = amount;
        emit MinAmountSet(dest, amount);
    }

    /// @notice Polkadex: the smallest amount a send to `dest` may carry, 0 when there is none
    function minAmountOf(bytes calldata dest) external view returns (uint256) {
        return _minAmounts[dest];
    }

    /// @notice Polkadex: sets the most deliveries and timeout refunds may pay out per UTC day. 0 pays out nothing, and
    /// a cap below what was paid out today leaves nothing for the rest of the day.
    function setDailyCap(uint256 newDailyCap) external onlyOwner {
        _dailyCap.set(newDailyCap);
    }

    /// @notice Polkadex: the most deliveries and timeout refunds may pay out per UTC day
    function dailyCap() external view returns (uint256) {
        return _dailyCap.cap;
    }

    /// @notice Polkadex: what deliveries and timeout refunds paid out today, UTC
    function usedToday() external view returns (uint256) {
        return _dailyCap.usedToday();
    }

    /// @notice Polkadex: what can still be paid out today, UTC: a delivery or refund of more reverts until 00:00 UTC
    function leftToday() external view returns (uint256) {
        return _dailyCap.leftToday();
    }

    /// @notice Polkadex: sets the one account that can pause besides the owner, or clears it with the zero address.
    /// It can call pause and nothing else: unpause stays with the owner.
    // forge-lint: disable-next-line(missing-zero-check)
    function setPauser(address newPauser) external onlyOwner {
        _pauser = newPauser;
        emit PauserSet(newPauser);
    }

    /// @notice Polkadex: the account that can pause besides the owner, 0 when there is none
    function pauser() external view returns (address) {
        return _pauser;
    }

    /// @notice Polkadex: always reverts, so the owner cannot be lost by mistake
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /// @notice Polkadex: sets the fee for sends to `dest`, in the underlying token (zero makes them free), and the
    /// unit amounts sent there must be multiples of: 10^(decimals here - decimals there), 1 when they match
    function setFee(bytes calldata dest, uint256 amount, uint256 unit) external onlyOwner {
        _bridgeFees.setFee(dest, amount, unit);
    }

    /// @notice Polkadex: removes the fee for `dest`, so sends there revert
    function removeFee(bytes calldata dest) external onlyOwner {
        _bridgeFees.removeFee(dest);
    }

    /// @notice Polkadex: sets the account the fees go to
    function setFeeCollector(address collector) external onlyOwner {
        _bridgeFees.setCollector(collector);
    }

    /// @notice Polkadex: sets the longest `data` a send may carry, in bytes
    function setMaxDataLength(uint256 newMaxDataLength) external onlyOwner {
        _bridgeFees.setMaxDataLength(newMaxDataLength);
    }

    /// @notice Polkadex: the fee for sends to `dest`, whether one is set, and the unit amounts must be multiples of
    function feeOf(bytes calldata dest) external view returns (bool set, uint256 amount, uint256 unit) {
        BridgeFees.Fee storage fee = _bridgeFees.fees[dest];
        return (fee.set, fee.amount, fee.unit);
    }

    /// @notice Polkadex: the account the fees go to
    function feeCollector() external view returns (address) {
        return _bridgeFees.collector;
    }

    /// @notice Polkadex: the longest `data` a send may carry, in bytes
    function maxDataLength() external view returns (uint256) {
        return _bridgeFees.maxDataLength;
    }

    /**
     * @notice Registers a supported chain and its corresponding wrapper contract address
     * @dev Only callable by the contract owner
     * @param chainId The chain identifier (e.g., StateMachine.evm(1))
     * @param moduleId The module ID of the peer on the specified chain
     */
    function addChain(bytes calldata chainId, bytes calldata moduleId) external onlyOwner {
        _supportedChains[chainId] = moduleId;
    }

    /**
     * @notice Removes a chain from the supported set
     * @dev Only callable by the contract owner. After removal, transfers to/from this chain will revert.
     * @param chainId The chain identifier to remove
     */
    function removeChain(bytes calldata chainId) external onlyOwner {
        delete _supportedChains[chainId];
    }

    /**
     * @notice Pauses all cross-chain operations (send and receive)
     * @dev Only callable by the contract owner. Polkadex: or by the pauser.
     */
    function pause() external {
        if (msg.sender != owner() && msg.sender != _pauser) revert UnauthorizedPauser(msg.sender);
        _pause();
    }

    /**
     * @notice Unpauses all cross-chain operations
     * @dev Only callable by the contract owner
     */
    function unpause() external onlyOwner {
        _unpause();
    }

    /**
     * @notice Returns the fee in native currency for sending a cross-chain transfer.
     * @param params The send parameters
     * @return The fee amount in native currency
     */
    function quote(PolkadexHyperFungibleToken.SendParams calldata params) public returns (uint256) {
        return quote(_buildDispatchPost(params));
    }

    /**
     * @dev Builds the DispatchPost from SendParams.
     */
    function _buildDispatchPost(PolkadexHyperFungibleToken.SendParams calldata params)
        internal
        view
        returns (DispatchPost memory)
    {
        bytes memory dest = _supportedChains[params.dest];
        if (dest.length == 0) revert UnsupportedChain();

        bytes memory body = abi.encode(
            PolkadexHyperFungibleToken.Message({
                from: abi.encodePacked(msg.sender),
                to: params.to,
                amount: params.amount,
                data: params.data
            })
        );

        return DispatchPost({
            dest: params.dest,
            to: dest,
            body: body,
            timeout: params.timeout,
            fee: params.relayerFee,
            payer: msg.sender
        });
    }

    /**
     * @notice Locks underlying tokens and dispatches a cross-chain transfer message
     * @dev Polkadex: the bridge fee for `params.dest` moves from the caller to the fee collector first, then the
     * amount is locked, both by safeTransferFrom, so the allowance covers the amount plus the fee. The upstream
     * native-ETH wrap is removed: it locked msg.value instead and skipped the fee. A non-zero msg.value pays
     * dispatch fees in native tokens; otherwise they are paid in the host's fee token (pulled from msg.sender).
     *
     * @param params The send parameters including destination, recipient, amount, and optional calldata
     */
    function send(PolkadexHyperFungibleToken.SendParams calldata params) external payable whenNotPaused {
        // Polkadex: the minimum for the destination, on the amount delivered, before anything moves
        uint256 minimum = _minAmounts[params.dest];
        if (params.amount < minimum) revert BelowMinimum(params.amount, minimum);
        // Polkadex: size caps, then the bridge fee, before the lock
        _bridgeFees.checkSize(params.to, params.data);
        (address collector, uint256 fee) = _bridgeFees.charge(params.dest, params.amount);
        if (fee > 0) IERC20(_underlying).safeTransferFrom(msg.sender, collector, fee);
        IERC20(_underlying).safeTransferFrom(msg.sender, address(this), params.amount);

        DispatchPost memory request = _buildDispatchPost(params);
        // Polkadex: a `to` the peer can credit, 20 bytes for an EVM contract and 32 for a pallet, or the send reverts
        if (params.to.length != (request.to.length == 20 ? 20 : 32)) revert InvalidAddress(params.to.length);
        // Polkadex: never the all-zero address: an EVM token cannot mint to it, and on Polkadex it is nobody's
        if (keccak256(params.to) == keccak256(new bytes(params.to.length))) revert InvalidAddress(params.to.length);
        bytes32 commitment;
        if (msg.value > 0) {
            commitment = IDispatcher(_host).dispatch{value: msg.value}(request);
        } else {
            commitment = dispatchWithFeeToken(request);
        }

        emit Sent({
            from: msg.sender,
            to: params.to,
            dest: string(params.dest),
            amount: params.amount,
            commitment: commitment
        });
    }

    /**
     * @notice Handles incoming cross-chain token transfer messages
     * @dev Called by the ISMP host when a POST request is received. Verifies the source
     * address matches the configured contract for that chain, then transfers the underlying
     * ERC20 to the recipient. If calldata is present, executes it via the CallDispatcher.
     * @param incoming The incoming POST request containing the token transfer message
     */
    function onAccept(IncomingPostRequest calldata incoming)
        external
        override
        onlyHost
        whenNotPaused
        onlyRelayer(incoming.relayer)
    {
        PostRequest calldata request = incoming.request;

        bytes memory expectedSource = _supportedChains[request.source];
        if (expectedSource.length == 0) revert UnsupportedChain();
        if (keccak256(request.from) != keccak256(expectedSource)) revert UnauthorizedSource();

        PolkadexHyperFungibleToken.Message memory message =
            abi.decode(request.body, (PolkadexHyperFungibleToken.Message));
        address beneficiary = _toAddr(message.to);
        // Polkadex: counts against today's cap before anything is paid out, on the WETH path too
        _dailyCap.spend(message.amount);

        if (_isWeth) {
            // Try a native-ETH push first (cheap for EOAs and payable contracts);
            // if the recipient cannot accept native value (no `receive()` / `fallback()
            // payable`), re-wrap the withdrawn ETH and deliver the underlying WETH as
            // an ERC-20 transfer instead. This mirrors the deposit-side flexibility of
            // `send()` (which accepts WETH from non-payable callers via `safeTransferFrom`)
            // so the refund path doesn't permanently lock funds for the same caller class.
            IWETH(_underlying).withdraw(message.amount);
            (bool sent,) = beneficiary.call{value: message.amount}("");
            if (!sent) {
                IWETH(_underlying).deposit{value: message.amount}();
                IERC20(_underlying).safeTransfer(beneficiary, message.amount);
            }
        } else {
            IERC20(_underlying).safeTransfer(beneficiary, message.amount);
        }

        if (message.data.length > 0) {
            ICallDispatcher(_dispatcher).dispatch(message.data);
        }

        emit Received({from: message.from, to: beneficiary, source: string(request.source), amount: message.amount});
    }

    /**
     * @notice Handles timeout of a previously dispatched cross-chain transfer
     * @dev Called by the ISMP host when a sent message times out without being delivered.
     * Attempts to unwrap WETH and refund native tokens.
     * @param incoming The timed-out POST request and the relayer that submitted the timeout proof
     */
    function onPostRequestTimeout(PostRequestTimeout calldata incoming)
        external
        override
        onlyHost
        whenNotPaused
        onlyRelayer(incoming.relayer)
    {
        PolkadexHyperFungibleToken.Message memory message =
            abi.decode(incoming.request.body, (PolkadexHyperFungibleToken.Message));
        address refundee = _toAddr(message.from);
        // Polkadex: a refund counts against today's cap like a delivery, on the WETH path too
        _dailyCap.spend(message.amount);

        if (_isWeth) {
            // Try a native-ETH push first; if the refundee cannot accept native value
            // (e.g. the caller used the ERC-20 deposit path in `send()` from a
            // non-payable contract), re-wrap the withdrawn ETH and deliver the
            // underlying WETH as an ERC-20 transfer so the timeout still settles and
            // funds are not permanently locked.
            IWETH(_underlying).withdraw(message.amount);
            (bool sent,) = refundee.call{value: message.amount}("");
            if (!sent) {
                IWETH(_underlying).deposit{value: message.amount}();
                IERC20(_underlying).safeTransfer(refundee, message.amount);
            }
        } else {
            IERC20(_underlying).safeTransfer(refundee, message.amount);
        }

        emit Refunded({to: refundee, amount: message.amount});
    }

    /// @notice Accepts native ETH transfers, required for receiving ETH from WETH.withdraw()
    receive() external payable {}

    /// @notice Extracts an address from the first 20 bytes of a bytes memory value
    function _toAddr(bytes memory b) internal pure returns (address addr) {
        if (b.length != 20) revert InvalidAddress(b.length);
        // casting to 'bytes20' is safe because we already checked length
        // forge-lint: disable-next-line(unsafe-typecast)
        return address(bytes20(b));
    }

    /// @notice ERC165 interface detection
    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC165Upgradeable) returns (bool) {
        return interfaceId == type(IWrappedHyperFungibleToken).interfaceId || super.supportsInterface(interfaceId);
    }
}
