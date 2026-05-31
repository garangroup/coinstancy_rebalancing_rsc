// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Script } from "forge-std/Script.sol";
import { RebalanceCallbackReceiver } from "../src/RebalanceCallbackReceiver.sol";

contract DeployCallbackReceiver is Script {
    error CallbackProxyMissing();
    error ReactiveVmIdMissing();

    function run() external returns (RebalanceCallbackReceiver receiver) {
        uint256 deployerPrivateKey = vm.envUint("DESTINATION_PRIVATE_KEY");
        address callbackProxyAddress = _readCallbackProxy();
        address expectedReactiveVmId = _readExpectedReactiveVmId();

        vm.startBroadcast(deployerPrivateKey);
        receiver = new RebalanceCallbackReceiver(callbackProxyAddress, expectedReactiveVmId);
        vm.stopBroadcast();
    }

    function _readCallbackProxy() internal view returns (address) {
        address fromSender = vm.envOr("CALLBACK_SENDER_ADDRESS", address(0));
        if (fromSender != address(0)) {
            return fromSender;
        }

        address fromProxy = vm.envOr("CALLBACK_PROXY_ADDR", address(0));
        if (fromProxy != address(0)) {
            return fromProxy;
        }

        address fromDemo = vm.envOr("DESTINATION_CALLBACK_PROXY_ADDR", address(0));
        if (fromDemo != address(0)) {
            return fromDemo;
        }

        revert CallbackProxyMissing();
    }

    function _readExpectedReactiveVmId() internal view returns (address) {
        address configuredRvmId = vm.envOr("RVM_ID", address(0));
        address reactiveDeployerAddress = vm.envOr("REACTIVE_DEPLOYER_ADDRESS", address(0));
        uint256 reactivePrivateKey = vm.envOr("REACTIVE_PRIVATE_KEY", uint256(0));
        if (reactiveDeployerAddress == address(0) && reactivePrivateKey != 0) {
            reactiveDeployerAddress = vm.addr(reactivePrivateKey);
        }

        return resolveExpectedReactiveVmId(configuredRvmId, reactiveDeployerAddress);
    }

    function resolveExpectedReactiveVmId(address configuredRvmId, address reactiveDeployerAddress)
        public
        pure
        returns (address)
    {
        if (configuredRvmId != address(0)) {
            return configuredRvmId;
        }

        if (reactiveDeployerAddress != address(0)) {
            return reactiveDeployerAddress;
        }

        revert ReactiveVmIdMissing();
    }
}
