// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Script } from "forge-std/Script.sol";
import { RebalanceCallbackReceiver } from "../src/RebalanceCallbackReceiver.sol";
import { RebalanceTriggerRSC } from "../src/RebalanceTriggerRSC.sol";

contract DeployRebalancePhase1 is Script {
    error InvalidDeploymentConfig(string reason);
    error UnsupportedChain(string side, uint256 chainId);

    uint256 public constant MIN_TRIGGER_FUNDING_WEI = 0.1 ether;
    uint256 public constant MIN_RECEIVER_FUNDING_WEI = 0.02 ether;

    struct DeploymentConfig {
        string reactiveRpcUrl;
        string destinationRpcUrl;
        uint256 reactiveChainId;
        uint256 reactivePrivateKey;
        uint256 destinationPrivateKey;
        address initialOwner;
        address callbackSender;
        address expectedReactiveVmId;
        uint64 callbackGasLimit;
        uint64 signalTtlSeconds;
        uint256 triggerInitialFundingWei;
        uint256 receiverInitialFundingWei;
        uint256[] initialOriginChainIds;
    }

    function run()
        external
        returns (RebalanceTriggerRSC trigger, RebalanceCallbackReceiver receiver)
    {
        DeploymentConfig memory config = loadConfig();

        vm.createSelectFork(config.reactiveRpcUrl);
        if (!isSupportedReactiveChain(block.chainid)) {
            revert UnsupportedChain("reactive", block.chainid);
        }
        if (config.reactiveChainId != block.chainid) {
            revert InvalidDeploymentConfig("reactive chain id mismatch");
        }
        address reactiveBroadcaster = vm.addr(config.reactivePrivateKey);
        vm.startBroadcast(config.reactivePrivateKey);
        trigger = new RebalanceTriggerRSC{ value: config.triggerInitialFundingWei }(
            reactiveBroadcaster,
            config.expectedReactiveVmId,
            config.callbackGasLimit,
            config.signalTtlSeconds,
            config.reactiveChainId
        );
        vm.stopBroadcast();

        vm.createSelectFork(config.destinationRpcUrl);
        if (!isSupportedDestinationChain(block.chainid)) {
            revert UnsupportedChain("destination", block.chainid);
        }
        uint256 destinationChainId = block.chainid;
        vm.startBroadcast(config.destinationPrivateKey);
        receiver = new RebalanceCallbackReceiver{ value: config.receiverInitialFundingWei }(
            config.callbackSender, config.expectedReactiveVmId
        );
        vm.stopBroadcast();

        vm.createSelectFork(config.reactiveRpcUrl);
        vm.startBroadcast(config.reactivePrivateKey);
        trigger.setReceiverApproved(destinationChainId, address(receiver), true);
        for (uint256 index = 0; index < config.initialOriginChainIds.length; index++) {
            trigger.setSupportedOriginChain(config.initialOriginChainIds[index], true);
        }
        if (config.initialOwner != reactiveBroadcaster) {
            trigger.transferOwnership(config.initialOwner);
        }
        vm.stopBroadcast();
    }

    function loadConfig() public view returns (DeploymentConfig memory config) {
        config.reactiveRpcUrl = vm.envOr("REACTIVE_RPC_URL", string(""));
        config.destinationRpcUrl = vm.envOr("DESTINATION_RPC_URL", string(""));
        config.reactiveChainId = vm.envUint("REACTIVE_CHAIN_ID");
        config.reactivePrivateKey = _readReactivePrivateKey();
        config.destinationPrivateKey = _readDestinationPrivateKey(config.reactivePrivateKey);
        config.initialOwner = vm.envAddress("INITIAL_OWNER");
        config.callbackSender = _readCallbackSender();
        config.expectedReactiveVmId =
            resolveReactiveVmId(vm.envOr("RVM_ID", address(0)), vm.addr(config.reactivePrivateKey));
        config.callbackGasLimit = uint64(vm.envUint("CALLBACK_GAS_LIMIT"));
        config.signalTtlSeconds = uint64(vm.envOr("SIGNAL_TTL_SECONDS", uint256(6 hours)));
        config.triggerInitialFundingWei = vm.envUint("TRIGGER_INITIAL_FUNDING_WEI");
        config.receiverInitialFundingWei = vm.envUint("RECEIVER_INITIAL_FUNDING_WEI");
        uint256[] memory defaultOriginChainIds = new uint256[](0);
        config.initialOriginChainIds = vm.envOr("ORIGIN_CHAIN_IDS", ",", defaultOriginChainIds);

        validateConfig(config);
    }

    function validateConfig(DeploymentConfig memory config) public pure {
        if (bytes(config.reactiveRpcUrl).length == 0) {
            revert InvalidDeploymentConfig("reactive rpc url");
        }

        if (bytes(config.destinationRpcUrl).length == 0) {
            revert InvalidDeploymentConfig("destination rpc url");
        }

        if (!isSupportedReactiveChain(config.reactiveChainId)) {
            revert InvalidDeploymentConfig("reactive chain id");
        }

        if (config.reactivePrivateKey == 0) {
            revert InvalidDeploymentConfig("reactive private key");
        }

        if (config.destinationPrivateKey == 0) {
            revert InvalidDeploymentConfig("destination private key");
        }

        if (config.initialOwner == address(0)) {
            revert InvalidDeploymentConfig("initial owner");
        }

        if (config.callbackSender == address(0)) {
            revert InvalidDeploymentConfig("callback sender");
        }

        if (config.expectedReactiveVmId == address(0)) {
            revert InvalidDeploymentConfig("rvm id");
        }

        if (config.callbackGasLimit == 0) {
            revert InvalidDeploymentConfig("callback gas limit");
        }

        if (config.signalTtlSeconds == 0) {
            revert InvalidDeploymentConfig("signal ttl");
        }

        if (config.triggerInitialFundingWei < MIN_TRIGGER_FUNDING_WEI) {
            revert InvalidDeploymentConfig("trigger funding below 0.1 ether floor");
        }

        if (config.receiverInitialFundingWei < MIN_RECEIVER_FUNDING_WEI) {
            revert InvalidDeploymentConfig("receiver funding below 0.02 ether floor");
        }

        validateOriginChainIds(config.initialOriginChainIds);
    }

    function validateOriginChainIds(uint256[] memory originChainIds) public pure {
        if (originChainIds.length == 0) {
            revert InvalidDeploymentConfig("origin chain ids");
        }

        for (uint256 index = 0; index < originChainIds.length; index++) {
            if (originChainIds[index] == 0) {
                revert InvalidDeploymentConfig("origin chain id");
            }

            for (uint256 priorIndex = 0; priorIndex < index; priorIndex++) {
                if (originChainIds[priorIndex] == originChainIds[index]) {
                    revert InvalidDeploymentConfig("duplicate origin chain id");
                }
            }
        }
    }

    function isSupportedDestinationChain(uint256 chainId) public pure returns (bool) {
        return chainId == 1 || chainId == 42161 || chainId == 8453 || chainId == 43114
            || chainId == 11155111 || chainId == 84532 || chainId == 1301 || chainId == 5318007;
    }

    function isSupportedReactiveChain(uint256 chainId) public pure returns (bool) {
        return chainId == 1597 || chainId == 5318007;
    }

    function _readReactivePrivateKey() internal view returns (uint256) {
        return resolveReactivePrivateKey(
            vm.envOr("REACTIVE_PRIVATE_KEY", uint256(0)), vm.envOr("PRIVATE_KEY", uint256(0))
        );
    }

    function _readDestinationPrivateKey(uint256 reactivePrivateKey)
        internal
        view
        returns (uint256)
    {
        return resolveDestinationPrivateKey(
            vm.envOr("DESTINATION_PRIVATE_KEY", uint256(0)), reactivePrivateKey
        );
    }

    function _readCallbackSender() internal view returns (address) {
        return resolveCallbackSender(
            vm.envOr("CALLBACK_SENDER_ADDRESS", address(0)),
            vm.envOr("CALLBACK_PROXY_ADDR", address(0)),
            vm.envOr("DESTINATION_CALLBACK_PROXY_ADDR", address(0))
        );
    }

    function resolveReactivePrivateKey(uint256 configuredKey, uint256 legacyKey)
        public
        pure
        returns (uint256)
    {
        if (configuredKey != 0) {
            return configuredKey;
        }

        return legacyKey;
    }

    function resolveDestinationPrivateKey(uint256 configuredKey, uint256 reactivePrivateKey)
        public
        pure
        returns (uint256)
    {
        if (configuredKey != 0) {
            return configuredKey;
        }

        return reactivePrivateKey;
    }

    function resolveReactiveVmId(address configuredReactiveVmId, address reactiveBroadcaster)
        public
        pure
        returns (address)
    {
        if (configuredReactiveVmId != address(0)) {
            return configuredReactiveVmId;
        }

        return reactiveBroadcaster;
    }

    function resolveCallbackSender(
        address configuredSender,
        address legacySender,
        address demoSender
    ) public pure returns (address) {
        if (configuredSender != address(0)) {
            return configuredSender;
        }

        if (legacySender != address(0)) {
            return legacySender;
        }

        return demoSender;
    }
}
