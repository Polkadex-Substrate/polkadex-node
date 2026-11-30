// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

import {MainnetChecks} from "./MainnetChecks.sol";

/// @notice Read only: checks a finished mainnet deployment on the chain, with the deployment's environment plus TOKEN
/// and, with DEPLOY_WRAPPER, WRAPPER. The Safe is still 3 of 5 with the five SAFE_OWNERS and a nonce of at least 1,
/// it owns the token, the wrapper and both ProxyAdmins, and the relayer, fees, units, collector, host, dispatcher,
/// Polkadex peer and data cap are set. It fails, for example, when a run stopped before its last transferOwnership.
/// Nothing goes ahead on Polkadex until it passes:
///     TOKEN=0x... WRAPPER=0x... forge script script/VerifyMainnet.s.sol --rpc-url <ethereum rpc>
contract VerifyMainnet is MainnetChecks {
    function run() external view {
        Inputs memory i = inputs();
        verify(i, account("TOKEN"), i.deployWrapper ? account("WRAPPER") : address(0));
    }
}
