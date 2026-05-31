// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Test } from "forge-std/Test.sol";
import { DeployRebalancePhase1 } from "../script/DeployRebalancePhase1.s.sol";

contract DeployRebalancePhase1Test is Test {
    DeployRebalancePhase1 private script;

    function setUp() public {
        script = new DeployRebalancePhase1();
    }

    function test_resolveReactivePrivateKey_falls_back_to_legacy_key() public view {
        assertEq(script.resolveReactivePrivateKey(0, 11), 11);
        assertEq(script.resolveReactivePrivateKey(22, 11), 22);
    }

    function test_resolveDestinationPrivateKey_prefers_explicit_destination_key() public view {
        assertEq(script.resolveDestinationPrivateKey(0, 11), 11);
        assertEq(script.resolveDestinationPrivateKey(22, 11), 22);
    }

    function test_resolveReactiveVmId_defaults_to_reactive_deployer() public view {
        address configuredRvmId = address(0x9012);
        address reactiveDeployer = address(0xBEEF);

        assertEq(script.resolveReactiveVmId(address(0), reactiveDeployer), reactiveDeployer);
        assertEq(script.resolveReactiveVmId(configuredRvmId, reactiveDeployer), configuredRvmId);
    }

    function test_resolveCallbackSender_falls_back_to_legacy_callback_proxy() public view {
        address legacySender = address(0x1234);
        address configuredSender = address(0x5678);
        address demoSender = address(0x9abc);

        assertEq(script.resolveCallbackSender(address(0), legacySender, address(0)), legacySender);
        assertEq(
            script.resolveCallbackSender(configuredSender, legacySender, demoSender),
            configuredSender
        );
        assertEq(script.resolveCallbackSender(address(0), address(0), demoSender), demoSender);
        assertEq(script.resolveCallbackSender(address(0), legacySender, demoSender), legacySender);
    }

    function test_validateConfig_reverts_when_reactive_rpc_url_is_missing() public {
        DeployRebalancePhase1.DeploymentConfig memory config = _baseConfig();
        config.reactiveRpcUrl = "";

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector, "reactive rpc url"
            )
        );

        script.validateConfig(config);
    }

    function test_validateConfig_reverts_when_callback_sender_is_missing() public {
        DeployRebalancePhase1.DeploymentConfig memory config = _baseConfig();
        config.callbackSender = address(0);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector, "callback sender"
            )
        );

        script.validateConfig(config);
    }

    function test_validateConfig_reverts_when_reactive_chain_id_is_missing_or_unsupported() public {
        DeployRebalancePhase1.DeploymentConfig memory config = _baseConfig();
        config.reactiveChainId = 0;

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector, "reactive chain id"
            )
        );
        script.validateConfig(config);

        config.reactiveChainId = 1;

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector, "reactive chain id"
            )
        );
        script.validateConfig(config);
    }

    function test_validateConfig_reverts_when_rvm_id_is_missing() public {
        DeployRebalancePhase1.DeploymentConfig memory config = _baseConfig();
        config.expectedReactiveVmId = address(0);

        vm.expectRevert(
            abi.encodeWithSelector(DeployRebalancePhase1.InvalidDeploymentConfig.selector, "rvm id")
        );

        script.validateConfig(config);
    }

    function test_validateConfig_accepts_cross_chain_phase1_shape() public view {
        script.validateConfig(_baseConfig());
    }

    function test_validateConfig_reverts_when_trigger_funding_below_floor() public {
        DeployRebalancePhase1.DeploymentConfig memory config = _baseConfig();
        config.triggerInitialFundingWei = 0.05 ether;

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector,
                "trigger funding below 0.1 ether floor"
            )
        );

        script.validateConfig(config);
    }

    function test_validateConfig_reverts_when_receiver_funding_below_floor() public {
        DeployRebalancePhase1.DeploymentConfig memory config = _baseConfig();
        config.receiverInitialFundingWei = 0.01 ether;

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector,
                "receiver funding below 0.02 ether floor"
            )
        );

        script.validateConfig(config);
    }

    function test_validateConfig_reverts_when_origin_chain_ids_are_missing() public {
        DeployRebalancePhase1.DeploymentConfig memory config = _baseConfig();
        config.initialOriginChainIds = new uint256[](0);

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector, "origin chain ids"
            )
        );

        script.validateConfig(config);
    }

    function test_validateOriginChainIds_rejects_zero_and_duplicate_entries() public {
        uint256[] memory originChainIds = new uint256[](2);
        originChainIds[0] = 42161;
        originChainIds[1] = 0;

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector, "origin chain id"
            )
        );
        script.validateOriginChainIds(originChainIds);

        originChainIds[1] = 42161;

        vm.expectRevert(
            abi.encodeWithSelector(
                DeployRebalancePhase1.InvalidDeploymentConfig.selector, "duplicate origin chain id"
            )
        );
        script.validateOriginChainIds(originChainIds);
    }

    function test_isSupportedDestinationChain_accepts_known_chains() public view {
        assertTrue(script.isSupportedDestinationChain(1));
        assertTrue(script.isSupportedDestinationChain(42161));
        assertTrue(script.isSupportedDestinationChain(8453));
        assertTrue(script.isSupportedDestinationChain(43114));
        assertTrue(script.isSupportedDestinationChain(11155111));
        assertTrue(script.isSupportedDestinationChain(84532));
        assertTrue(script.isSupportedDestinationChain(1301));
        assertTrue(script.isSupportedDestinationChain(5318007));
    }

    function test_isSupportedDestinationChain_rejects_arbitrum_sepolia_and_unknown() public view {
        assertFalse(script.isSupportedDestinationChain(421614));
        assertFalse(script.isSupportedDestinationChain(0));
        assertFalse(script.isSupportedDestinationChain(137));
    }

    function test_isSupportedReactiveChain_accepts_mainnet_and_lasna_only() public view {
        assertTrue(script.isSupportedReactiveChain(1597));
        assertTrue(script.isSupportedReactiveChain(5318007));
        assertFalse(script.isSupportedReactiveChain(1));
        assertFalse(script.isSupportedReactiveChain(42161));
        assertFalse(script.isSupportedReactiveChain(0));
    }

    function _baseConfig()
        internal
        pure
        returns (DeployRebalancePhase1.DeploymentConfig memory config)
    {
        config.reactiveRpcUrl = "reactive";
        config.destinationRpcUrl = "destination";
        config.reactiveChainId = 1597;
        config.reactivePrivateKey = 11;
        config.destinationPrivateKey = 22;
        config.initialOwner = address(0x1234);
        config.callbackSender = address(0x5678);
        config.expectedReactiveVmId = address(0x9012);
        config.callbackGasLimit = 300_000;
        config.signalTtlSeconds = 6 hours;
        config.triggerInitialFundingWei = 1 ether;
        config.receiverInitialFundingWei = 0.5 ether;
        config.initialOriginChainIds = new uint256[](1);
        config.initialOriginChainIds[0] = 42161;
    }
}
