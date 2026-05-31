// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

interface IRebalanceCallbackReceiver {
    function onRebalanceRequested(
        address rvmId,
        uint256 poolId,
        uint256 originChainId,
        uint256 signalNonce,
        uint64 configGeneration,
        uint64 expiresAt
    ) external;
}
