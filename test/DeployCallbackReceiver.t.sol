// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Test } from "forge-std/Test.sol";
import { DeployCallbackReceiver } from "../script/DeployCallbackReceiver.s.sol";

contract DeployCallbackReceiverTest is Test {
    DeployCallbackReceiver private script;

    function setUp() public {
        script = new DeployCallbackReceiver();
    }

    function test_resolveExpectedReactiveVmId_prefers_explicit_rvm_id() public view {
        address configuredRvmId = address(0x9012);
        address reactiveDeployer = address(0xBEEF);

        assertEq(
            script.resolveExpectedReactiveVmId(configuredRvmId, reactiveDeployer), configuredRvmId
        );
    }

    function test_resolveExpectedReactiveVmId_defaults_to_reactive_deployer() public view {
        address reactiveDeployer = address(0xBEEF);

        assertEq(script.resolveExpectedReactiveVmId(address(0), reactiveDeployer), reactiveDeployer);
    }

    function test_resolveExpectedReactiveVmId_reverts_when_no_identity_is_available() public {
        vm.expectRevert(DeployCallbackReceiver.ReactiveVmIdMissing.selector);

        script.resolveExpectedReactiveVmId(address(0), address(0));
    }
}
