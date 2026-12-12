// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {Script, console} from "forge-std/Script.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {StateMachine} from "@hyperbridge/core/libraries/StateMachine.sol";
import {PolkadexHyperFungibleToken as HFT} from "../src/PolkadexHyperFungibleToken.sol";
import {PolkadexWrappedHyperFungibleToken as WHFT} from "../src/PolkadexWrappedHyperFungibleToken.sol";

/// The parts of a Safe the checks read.
interface ISafe {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
    function nonce() external view returns (uint256);
}

/// The state machine id an IsmpHost serves, "EVM-1" on Ethereum mainnet.
interface IHostId {
    function host() external view returns (bytes memory);
}

/// @notice The inputs of the Ethereum mainnet deployment, read from the environment and checked, and the checks a
/// finished deployment must pass. DeployMainnet runs them before it sends anything and on its simulation afterwards,
/// VerifyMainnet runs them alone against the chain.
abstract contract MainnetChecks is Script {
    /// The Safe that takes everything is 3 of 5, with the five SAFE_OWNERS.
    uint256 internal constant SAFE_THRESHOLD = 3;
    uint256 internal constant SAFE_OWNER_COUNT = 5;
    /// The module id of the token pallet on Polkadex.
    bytes internal constant PEER = "pall_hft";
    /// PDEX has 18 decimals here and 12 on Polkadex, so amounts sent must be multiples of 10^6.
    uint256 internal constant HFT_UNIT_EXPECTED = 1e6;
    /// USDT has 6 decimals on Polkadex, so the wrapper's unit is 10^(USDT's decimals here minus 6).
    uint256 internal constant USDT_DECIMALS_ON_POLKADEX = 6;
    /// Polkadex: PDEX's existential deposit there, 1 PDEX in 12 decimals. The token's minimum send is this times its unit.
    uint256 internal constant PDEX_EXISTENTIAL_DEPOSIT = 1e12;
    /// Polkadex: the minimum balance of the bridged USDT there, 0.01 USDT. The wrapper's minimum is this times its unit.
    uint256 internal constant USDT_MIN_BALANCE = 10000;
    /// Polkadex: a minimum send over 100 times the minimum there is taken for extra zeros, as fixing it needs the Safe.
    uint256 internal constant MIN_SEND_CEILING = 100;
    /// PDEX has 18 decimals here: the token's daily cap is DAILY_CAP_TOKEN_WHOLE times 10^18.
    uint256 internal constant PDEX_DECIMALS = 18;
    /// Polkadex: the token's daily cap may be at most this many whole PDEX, a bigger one is taken for extra zeros.
    /// Raise it here if the cap must be more.
    uint256 internal constant DAILY_CAP_CEILING_TOKEN = 100_000;
    /// Polkadex: the wrapper's daily cap may be at most this many whole USDT, a bigger one is taken for extra zeros.
    /// Raise it here if the cap must be more.
    uint256 internal constant DAILY_CAP_CEILING_WRAPPER = 100_000;

    struct Inputs {
        address safe;
        address[] owners;
        address relayer;
        address collector;
        address pauser;
        address host;
        address dispatcher;
        bytes polkadex;
        bytes peer;
        bool deployToken;
        string name;
        string symbol;
        uint256 hftFee;
        uint256 hftUnit;
        uint256 hftMin;
        uint256 hftCap;
        bool deployWrapper;
        address usdt;
        uint256 whftFee;
        uint256 whftUnit;
        uint256 whftMin;
        uint256 whftCap;
    }

    /// Every input from the environment, checked: DEPLOY_TOKEN and DEPLOY_WRAPPER (both required, exactly one true, so
    /// a flag left over from the other phase cannot deploy a second live copy), each address EIP-55 checksummed and not
    /// zero, five distinct Safe owners, the relayer, the collector and the pauser not the Safe singleton, the pauser a
    /// key of its own, not the relayer, the collector or the Safe, the host Ethereum mainnet's, the peer pall_hft, the
    /// units as expected, each minimum send a multiple of its unit, from the minimum on Polkadex to 100 times it, and
    /// each daily cap the same as its _WHOLE twin in whole tokens, at most its asset's ceiling of them
    /// (DAILY_CAP_CEILING_TOKEN, DAILY_CAP_CEILING_WRAPPER) and at least its minimum send. A run reads only the inputs
    /// of what it deploys. Polkadex's state machine id comes from StateMachine, not from the environment.
    function inputs() internal view returns (Inputs memory i) {
        i.deployToken = vm.envBool("DEPLOY_TOKEN");
        i.deployWrapper = vm.envBool("DEPLOY_WRAPPER");
        require(i.deployToken != i.deployWrapper, "set exactly one of DEPLOY_TOKEN and DEPLOY_WRAPPER to true");
        i.safe = contractAt("SAFE");
        string[] memory owners = vm.envString("SAFE_OWNERS", ",");
        require(owners.length == SAFE_OWNER_COUNT, "SAFE_OWNERS must list five owners");
        i.owners = new address[](owners.length);
        for (uint256 k = 0; k < owners.length; k++) {
            i.owners[k] = checksummed("SAFE_OWNERS", owners[k]);
            for (uint256 j = 0; j < k; j++) {
                require(i.owners[j] != i.owners[k], "SAFE_OWNERS repeats an owner");
            }
        }
        i.relayer = account("RELAYER");
        i.collector = account("FEE_COLLECTOR");
        i.pauser = account("PAUSER");
        i.host = contractAt("ISMP_HOST");
        i.dispatcher = contractAt("CALL_DISPATCHER");
        i.polkadex = StateMachine.substrate(bytes4("PDEX"));
        i.peer = vm.envBytes("POLKADEX_PEER");
        if (i.deployToken) {
            i.name = vm.envString("HFT_NAME");
            i.symbol = vm.envString("HFT_SYMBOL");
            i.hftFee = vm.envUint("HFT_FEE");
            i.hftUnit = vm.envUint("HFT_UNIT");
            require(i.hftUnit == HFT_UNIT_EXPECTED, "HFT_UNIT is not 1e6");
            i.hftMin = minimum("MIN_SEND_TOKEN", i.hftUnit, PDEX_EXISTENTIAL_DEPOSIT);
            i.hftCap = dailyCap("DAILY_CAP_TOKEN", PDEX_DECIMALS, i.hftMin, DAILY_CAP_CEILING_TOKEN);
        }
        if (i.deployWrapper) {
            i.usdt = contractAt("USDT");
            i.whftFee = vm.envUint("WHFT_FEE");
            i.whftUnit = vm.envUint("WHFT_UNIT");
            uint256 decimals = IERC20Metadata(i.usdt).decimals();
            uint256 unit = 10 ** (decimals - USDT_DECIMALS_ON_POLKADEX);
            require(i.whftUnit == unit, "WHFT_UNIT does not match USDT's decimals");
            i.whftMin = minimum("MIN_SEND_WRAPPER", i.whftUnit, USDT_MIN_BALANCE);
            i.whftCap = dailyCap("DAILY_CAP_WRAPPER", decimals, i.whftMin, DAILY_CAP_CEILING_WRAPPER);
        }
        address singleton = singletonOf(i.safe);
        require(i.relayer != singleton && i.collector != singleton, "RELAYER or FEE_COLLECTOR is the Safe singleton");
        require(i.pauser != singleton, "PAUSER is the Safe singleton");
        // a key of its own, so a stolen relayer or collector key cannot also pause, and the Safe can pause as the owner
        bool ownKey = i.pauser != i.relayer && i.pauser != i.collector && i.pauser != i.safe;
        require(ownKey, "PAUSER is the RELAYER, the FEE_COLLECTOR or the SAFE");
        require(keccak256(IHostId(i.host).host()) == keccak256(StateMachine.evm(1)), "ISMP_HOST is not EVM-1's host");
        require(keccak256(i.peer) == keccak256(PEER), "POLKADEX_PEER is not pall_hft");
    }

    /// The Safe that will own everything: threshold 3, exactly the five SAFE_OWNERS, and a nonce of at least 1, which
    /// is the proof of life its owners sign and execute once before the deployment.
    function checkSafe(Inputs memory i) internal view {
        ISafe safe = ISafe(i.safe);
        address[] memory owners = safe.getOwners();
        require(safe.getThreshold() == SAFE_THRESHOLD, "the Safe's threshold is not 3");
        require(owners.length == SAFE_OWNER_COUNT, "the Safe does not have five owners");
        for (uint256 k = 0; k < owners.length; k++) {
            require(listed(i.owners, owners[k]), "a Safe owner is not in SAFE_OWNERS");
        }
        require(safe.nonce() >= 1, "the Safe has not executed its proof of life yet");
    }

    /// Everything a finished run must show: the Safe as above, and on each token it deployed the implementation this
    /// checkout builds, the Safe as owner and as ProxyAdmin owner, the relayer, the fee, unit, minimum send and daily
    /// cap, the pauser, the collector, host, dispatcher and peer, no data allowed, and USDT under the wrapper. `token`
    /// or `wrapper` is 0 when the run did not deploy it.
    /// The output lists every address checked and every part skipped.
    function verify(Inputs memory i, address token, address wrapper) internal view {
        checkSafe(i);
        console.log("checked Safe", i.safe, "3 of 5 with the five SAFE_OWNERS, nonce", ISafe(i.safe).nonce());
        require((token != address(0)) == i.deployToken, "DEPLOY_TOKEN and the token address disagree");
        require((wrapper != address(0)) == i.deployWrapper, "DEPLOY_WRAPPER and the wrapper address disagree");
        if (i.deployToken) {
            checkBuild("token", token, "PolkadexHyperFungibleToken.sol:PolkadexHyperFungibleToken");
            checkToken("token", token, i, i.hftFee, i.hftUnit, i.hftMin, i.hftCap);
        } else {
            console.log("skipped the token: DEPLOY_TOKEN is false, TOKEN is not read");
        }
        if (i.deployWrapper) {
            checkBuild("wrapper", wrapper, "PolkadexWrappedHyperFungibleToken.sol:PolkadexWrappedHyperFungibleToken");
            checkToken("wrapper", wrapper, i, i.whftFee, i.whftUnit, i.whftMin, i.whftCap);
            WHFT w = WHFT(payable(wrapper));
            require(w.underlying() == i.usdt && !w.isWeth(), "the wrapper does not lock USDT");
            console.log("checked the wrapper's underlying, USDT", i.usdt);
        } else {
            console.log("skipped the wrapper: DEPLOY_WRAPPER is false, WRAPPER is not read");
        }
        console.log("checked relayer", i.relayer, "fee collector", i.collector);
        console.log("checked pauser", i.pauser);
        console.log("checked host", i.host, "dispatcher", i.dispatcher);
        console.log("verified: every check above passed");
    }

    /// The implementation behind `proxy` runs the code `artifact` builds to in this checkout, so the chain runs what
    /// was reviewed. Checked before anything calls through the proxy. Run it from the commit that was deployed.
    function checkBuild(string memory name, address proxy, string memory artifact) internal view {
        address implementation = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
        bool built = implementation.codehash == keccak256(vm.getDeployedCode(artifact));
        require(built, string.concat("the ", name, " implementation is not this build"));
        console.log(string.concat("checked the ", name, " implementation, this build"), implementation);
    }

    /// One token's checks (the same selectors on the wrapper), with the addresses checked in the output.
    function checkToken(
        string memory name,
        address token,
        Inputs memory i,
        uint256 fee,
        uint256 unit,
        uint256 min,
        uint256 cap
    ) internal view {
        HFT t = HFT(token);
        (bool set, uint256 setFee, uint256 setUnit) = t.feeOf(i.polkadex);
        require(t.owner() == i.safe, "the Safe does not own a token");
        require(admin(token).owner() == i.safe, "the Safe does not own a ProxyAdmin");
        require(t.isRelayer(i.relayer), "relayer not allowed");
        require(set && setFee == fee && setUnit == unit, "fee or unit not set");
        require(t.minAmountOf(i.polkadex) == min, "minimum send not set");
        require(t.dailyCap() == cap, "daily cap not set");
        require(t.pauser() == i.pauser, "pauser not set");
        require(t.feeCollector() == i.collector, "fee collector not set");
        require(t.host() == i.host && t.dispatcher() == i.dispatcher, "host or dispatcher not set");
        require(keccak256(t.supportedChain(i.polkadex)) == keccak256(i.peer), "Polkadex peer not set");
        require(t.maxDataLength() == 0, "maxDataLength is not 0");
        console.log(string.concat("checked ", name), token, "ProxyAdmin", address(admin(token)));
        console.log(string.concat("  ", name, " fee, unit and minimum send"), fee, unit, min);
        console.log(string.concat("  ", name, " daily cap"), cap);
    }

    /// The smallest send to Polkadex in `name`, so a transfer can always arrive: a delivery below the asset's minimum
    /// balance to a fresh account fails there, and with timeout 0 it is never refunded. A multiple of `unit`, from
    /// `polkadexMinimum` units, the minimum there, to 100 times that, as an extra zero would need the Safe to fix.
    function minimum(string memory name, uint256 unit, uint256 polkadexMinimum) internal view returns (uint256 amount) {
        amount = vm.envOr(name, uint256(0));
        uint256 lowest = polkadexMinimum * unit;
        require(amount != 0, string.concat(name, " is missing or zero"));
        require(amount % unit == 0, string.concat(name, " is not a multiple of the unit"));
        require(amount >= lowest, string.concat(name, " is below the minimum on Polkadex"));
        require(amount <= lowest * MIN_SEND_CEILING, string.concat(name, " is over 100 times the minimum on Polkadex"));
    }

    /// The most the token in `name` may pay out or mint per UTC day, deliveries and timeout refunds together, in its
    /// own units of `decimals` decimals. The input `name`_WHOLE gives the same cap in whole tokens, so a slip in the
    /// decimals fails here. At most `ceiling` of them, the asset's own ceiling, which stops a cap far too large, but an
    /// extra zero typed in both still passes while it stays at or below the ceiling, so the whole tokens are logged for
    /// a check by eye. Not zero, as a cap of 0 pays out nothing, and at least `minSend`.
    function dailyCap(string memory name, uint256 decimals, uint256 minSend, uint256 ceiling)
        internal
        view
        returns (uint256 cap)
    {
        string memory wholeName = string.concat(name, "_WHOLE");
        cap = vm.envOr(name, uint256(0));
        uint256 whole = vm.envOr(wholeName, uint256(0));
        require(cap != 0, string.concat(name, " is missing or zero"));
        require(whole != 0, string.concat(wholeName, " is missing or zero"));
        require(whole <= ceiling, string.concat(wholeName, " is over the ceiling"));
        require(cap == whole * 10 ** decimals, string.concat(name, " is not ", wholeName, " whole tokens"));
        console.log(string.concat(wholeName, ", the daily cap in whole tokens"), whole);
        require(cap >= minSend, string.concat(name, " is below the minimum send"));
    }

    /// The address in the environment variable `name`.
    function account(string memory name) internal view returns (address) {
        return checksummed(name, vm.envString(name));
    }

    /// An address that must hold code on this chain: a typo or an account on another chain fails here.
    function contractAt(string memory name) internal view returns (address a) {
        a = account(name);
        require(a.code.length > 0, string.concat(name, " has no code on this chain"));
    }

    /// `raw` as an address, which must not be zero and must be written with its EIP-55 checksum, so that a mistyped
    /// character fails here.
    function checksummed(string memory name, string memory raw) internal pure returns (address a) {
        a = vm.parseAddress(raw);
        require(a != address(0), string.concat(name, " is the zero address"));
        require(keccak256(bytes(raw)) == keccak256(bytes(vm.toString(a))), string.concat(name, " is not checksummed"));
    }

    /// The singleton behind a Safe proxy, which keeps it in its first slot. The singleton itself has none there.
    function singletonOf(address safe) internal view returns (address singleton) {
        singleton = address(uint160(uint256(vm.load(safe, bytes32(0)))));
        require(singleton.code.length > 0, "SAFE is not a Safe proxy");
    }

    function admin(address proxy) internal view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
    }

    function listed(address[] memory list, address a) internal pure returns (bool) {
        for (uint256 k = 0; k < list.length; k++) {
            if (list[k] == a) return true;
        }
        return false;
    }
}
