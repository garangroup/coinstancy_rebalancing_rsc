// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { IReactive } from "reactive-lib/interfaces/IReactive.sol";
import { RebalanceCallbackReceiver } from "../src/RebalanceCallbackReceiver.sol";
import { RebalanceTriggerRSC } from "../src/RebalanceTriggerRSC.sol";
import { IRebalanceCallbackReceiver } from "../src/interfaces/IRebalanceCallbackReceiver.sol";

contract ReactiveDemoCompatibilityTest is Test {
    uint256 private constant ORIGIN_CHAIN_ID = 42161;
    uint256 private constant DESTINATION_CHAIN_ID = 84532;
    uint256 private constant REACTIVE_CHAIN_ID = 1597;
    uint256 private constant ANSWER_UPDATED_TOPIC_0 =
        uint256(keccak256("AnswerUpdated(int256,uint256,uint256)"));
    uint64 private constant CALLBACK_GAS_LIMIT = 300_000;
    uint64 private constant SIGNAL_TTL_SECONDS = 6 hours;
    address private constant SYSTEM_ADDRESS = 0x0000000000000000000000000000000000fffFfF;
    address private constant ORACLE_ONE = address(0x1001);
    address private constant SEQUENCER_FEED = address(0x2001);
    address private constant CALLBACK_PROXY = address(0x3001);

    event Callback(
        uint256 indexed chain_id, address indexed _contract, uint64 indexed gas_limit, bytes payload
    );

    event RebalanceRequested(
        address indexed rvmId,
        uint256 indexed poolId,
        uint256 indexed originChainId,
        uint256 signalNonce,
        uint64 configGeneration,
        uint64 expiresAt,
        uint64 blockTimestamp
    );

    RebalanceTriggerRSC private trigger;
    RebalanceCallbackReceiver private receiver;
    address private owner;
    address private rvmId;

    function setUp() public {
        vm.etch(SYSTEM_ADDRESS, bytes(""));
        vm.warp(30 days);

        owner = makeAddr("owner");
        rvmId = makeAddr("rvmId");

        vm.prank(owner);
        trigger = new RebalanceTriggerRSC(
            owner, rvmId, CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, REACTIVE_CHAIN_ID
        );

        receiver = new RebalanceCallbackReceiver(CALLBACK_PROXY, rvmId);

        vm.prank(owner);
        trigger.setReceiverApproved(DESTINATION_CHAIN_ID, address(receiver), true);

        vm.prank(owner);
        trigger.setSupportedOriginChain(ORIGIN_CHAIN_ID, true);

        vm.prank(owner);
        trigger.updatePoolConfig(
            1, _settings(address(receiver), 500, 3), _oracleBindings(), _sequencerBindings()
        );

        vm.prank(owner);
        trigger.seedSequencerStatus(
            ORIGIN_CHAIN_ID, SEQUENCER_FEED, true, uint64(block.timestamp - 2 hours)
        );
    }

    function test_callback_payload_matches_receiver_selector_shape() public {
        bytes memory payload = emitCallbackPayload();
        bytes memory expectedPayload = abi.encodeCall(
            IRebalanceCallbackReceiver.onRebalanceRequested,
            (
                address(0),
                1,
                ORIGIN_CHAIN_ID,
                1,
                uint64(3),
                uint64(block.timestamp + SIGNAL_TTL_SECONDS)
            )
        );

        assertEq(_selector(payload), RebalanceCallbackReceiver.onRebalanceRequested.selector);
        assertEq(payload, expectedPayload);
        assertEq(_decodeAddressArgument(payload, 0), address(0));
    }

    function test_post_relay_callback_calldata_executes_with_configured_rvm_id() public {
        bytes memory preRelayPayload = emitCallbackPayload();
        bytes memory postRelayPayload = abi.encodeCall(
            IRebalanceCallbackReceiver.onRebalanceRequested,
            (rvmId, 1, ORIGIN_CHAIN_ID, 1, uint64(3), uint64(block.timestamp + SIGNAL_TTL_SECONDS))
        );

        assertEq(_decodeAddressArgument(preRelayPayload, 0), address(0));

        vm.expectEmit(address(receiver));
        emit RebalanceRequested(
            rvmId,
            1,
            ORIGIN_CHAIN_ID,
            1,
            3,
            uint64(block.timestamp + SIGNAL_TTL_SECONDS),
            uint64(block.timestamp)
        );

        vm.prank(CALLBACK_PROXY);
        (bool success,) = address(receiver).call(postRelayPayload);

        assertTrue(success);
    }

    function emitCallbackPayload() internal returns (bytes memory) {
        vm.recordLogs();
        trigger.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );

        Vm.Log[] memory entries = vm.getRecordedLogs();
        bytes32 callbackSignature = keccak256("Callback(uint256,address,uint64,bytes)");

        for (uint256 index = 0; index < entries.length; index++) {
            Vm.Log memory entry = entries[index];

            if (entry.topics.length == 4 && entry.topics[0] == callbackSignature) {
                (bytes memory payload) = abi.decode(entry.data, (bytes));

                return payload;
            }
        }

        fail("Callback event not found");

        return "";
    }

    function _settings(address callbackReceiver, uint16 thresholdBps, uint64 generation)
        internal
        pure
        returns (RebalanceTriggerRSC.PoolSettingsInput memory)
    {
        return RebalanceTriggerRSC.PoolSettingsInput({
            destinationChainId: DESTINATION_CHAIN_ID,
            callbackReceiver: callbackReceiver,
            dailyCapUsd: 1_000_000e6,
            configGeneration: generation,
            cooldownSeconds: 1 hours,
            maxOracleSkewSeconds: 900,
            maxOracleAgeSeconds: 2 hours,
            thresholdBps: thresholdBps,
            maxCallbacksPerDay: 3,
            enabled: true,
            paused: false
        });
    }

    function _oracleBindings()
        internal
        pure
        returns (RebalanceTriggerRSC.OracleBinding[] memory bindings)
    {
        bindings = new RebalanceTriggerRSC.OracleBinding[](1);
        bindings[0] = RebalanceTriggerRSC.OracleBinding({
            originChainId: ORIGIN_CHAIN_ID, oracle: ORACLE_ONE, confirmedReferencePrice: 1_000e8
        });
    }

    function _sequencerBindings()
        internal
        pure
        returns (RebalanceTriggerRSC.SequencerBinding[] memory bindings)
    {
        bindings = new RebalanceTriggerRSC.SequencerBinding[](1);
        bindings[0] = RebalanceTriggerRSC.SequencerBinding({
            originChainId: ORIGIN_CHAIN_ID, feed: SEQUENCER_FEED
        });
    }

    function _answerUpdatedLog(
        uint256 chainId,
        address contractAddress,
        int256 answer,
        uint64 updatedAt
    ) internal pure returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chain_id: chainId,
            _contract: contractAddress,
            topic_0: ANSWER_UPDATED_TOPIC_0,
            topic_1: uint256(answer),
            topic_2: 0,
            topic_3: 0,
            data: abi.encode(uint256(updatedAt)),
            block_number: 0,
            op_code: 0,
            block_hash: 0,
            tx_hash: 0,
            log_index: 0
        });
    }

    function _decodeAddressArgument(bytes memory payload, uint256 argumentIndex)
        internal
        pure
        returns (address)
    {
        uint256 offset = 4 + (argumentIndex * 32);
        bytes32 word;

        assembly {
            word := mload(add(add(payload, 32), offset))
        }

        return address(uint160(uint256(word)));
    }

    function _selector(bytes memory payload) internal pure returns (bytes4 selector) {
        assembly {
            selector := mload(add(payload, 32))
        }
    }
}
