// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { AbstractCallback } from "reactive-lib/abstract-base/AbstractCallback.sol";

contract RebalanceCallbackReceiver is AbstractCallback {
    error InvalidCallbackSender();
    error InvalidReactiveVmId();

    event RebalanceRequested(
        address indexed rvmId,
        uint256 indexed poolId,
        uint256 indexed originChainId,
        uint256 signalNonce,
        uint64 configGeneration,
        uint64 expiresAt,
        uint64 blockTimestamp
    );

    constructor(address callbackSender, address expectedReactiveVmId)
        payable
        AbstractCallback(callbackSender)
    {
        if (callbackSender == address(0)) {
            revert InvalidCallbackSender();
        }

        if (expectedReactiveVmId == address(0)) {
            revert InvalidReactiveVmId();
        }

        rvm_id = expectedReactiveVmId;
    }

    function onRebalanceRequested(
        address rvmId,
        uint256 poolId,
        uint256 originChainId,
        uint256 signalNonce,
        uint64 configGeneration,
        uint64 expiresAt
    ) external authorizedSenderOnly rvmIdOnly(rvmId) {
        emit RebalanceRequested(
            rvmId,
            poolId,
            originChainId,
            signalNonce,
            configGeneration,
            expiresAt,
            uint64(block.timestamp)
        );
    }

    function reactiveVmId() external view returns (address) {
        return rvm_id;
    }
}
