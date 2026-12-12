// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {MainnetChecks} from "./MainnetChecks.sol";

/// @notice Read only: checks a finished mainnet run on the chain, with that run's environment, DEPLOY_TOKEN and
/// DEPLOY_WRAPPER included (exactly one true), plus TOKEN with DEPLOY_TOKEN or WRAPPER with DEPLOY_WRAPPER. The Safe
/// is still 3 of 5 with the five SAFE_OWNERS and a nonce of at least 1, what the run deployed runs the implementation
/// this checkout builds, the Safe owns it and its ProxyAdmin, and the relayer, fee, unit, minimum send, daily cap,
/// pauser, collector, host, dispatcher, Polkadex peer and data cap are set. Run it from the commit that was deployed.
/// The output lists every address it checked and every part it skipped. It fails, for example, when a run stopped
/// before its last transferOwnership. Nothing goes ahead on Polkadex until it passes. Phase 1:
///     DEPLOY_TOKEN=false DEPLOY_WRAPPER=true WRAPPER=0x... forge script script/VerifyMainnet.s.sol --rpc-url <rpc>
contract VerifyMainnet is MainnetChecks {
    function run() external view {
        Inputs memory i = inputs();
        verify(i, i.deployToken ? account("TOKEN") : address(0), i.deployWrapper ? account("WRAPPER") : address(0));
    }
}
