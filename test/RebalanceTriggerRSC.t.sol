// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { IReactive } from "reactive-lib/interfaces/IReactive.sol";
import { RebalanceTriggerRSC } from "../src/RebalanceTriggerRSC.sol";
import { IRebalanceCallbackReceiver } from "../src/interfaces/IRebalanceCallbackReceiver.sol";
import { MockSystemContract } from "./mocks/MockSystemContract.sol";

contract RebalanceTriggerRSCTest is Test {
    uint256 private constant ORIGIN_CHAIN_ID = 42161;
    uint256 private constant DESTINATION_CHAIN_ID = 84532;
    uint256 private constant REACTIVE_CHAIN_ID = 1597;
    uint256 private constant OTHER_REACTIVE_CHAIN_ID = 5318007;
    uint256 private constant ANSWER_UPDATED_TOPIC_0 =
        uint256(keccak256("AnswerUpdated(int256,uint256,uint256)"));
    uint64 private constant CALLBACK_GAS_LIMIT = 300_000;
    uint64 private constant SIGNAL_TTL_SECONDS = 6 hours;
    address private constant SYSTEM_ADDRESS = 0x0000000000000000000000000000000000fffFfF;
    address private constant ORACLE_ONE = address(0x1001);
    address private constant ORACLE_TWO = address(0x1002);
    address private constant SEQUENCER_FEED = address(0x2001);
    address private constant SEQUENCER_FEED_TWO = address(0x2002);
    address private constant CALLBACK_RECEIVER = address(0x3001);
    address private constant RVM_ID = address(0x9001);

    event Callback(
        uint256 indexed chain_id, address indexed _contract, uint64 indexed gas_limit, bytes payload
    );

    event SignalActivated(
        uint256 indexed poolId,
        uint256 indexed signalNonce,
        uint256 indexed originChainId,
        uint64 configGeneration,
        uint64 expiresAt
    );

    RebalanceTriggerRSC private rsc;
    address private owner;

    function setUp() public {
        vm.etch(SYSTEM_ADDRESS, bytes(""));
        vm.warp(30 days);

        owner = makeAddr("owner");
        vm.prank(owner);
        rsc = new RebalanceTriggerRSC(
            owner, RVM_ID, CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, REACTIVE_CHAIN_ID
        );

        vm.prank(owner);
        rsc.setReceiverApproved(DESTINATION_CHAIN_ID, CALLBACK_RECEIVER, true);

        vm.prank(owner);
        rsc.setSupportedOriginChain(ORIGIN_CHAIN_ID, true);
    }

    function test_emits_signal_without_mutating_confirmed_reference_prices() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        int256[] memory initialReferences = rsc.getConfirmedReferencePrices(1);
        assertEq(initialReferences[0], 1_000e8);

        uint64 updatedAt = uint64(block.timestamp);
        uint64 expiresAt = updatedAt + SIGNAL_TTL_SECONDS;
        bytes memory payload = abi.encodeCall(
            IRebalanceCallbackReceiver.onRebalanceRequested,
            (address(0), 1, ORIGIN_CHAIN_ID, 1, uint64(3), expiresAt)
        );

        vm.expectEmit(address(rsc));
        emit SignalActivated(1, 1, ORIGIN_CHAIN_ID, 3, expiresAt);

        vm.expectEmit(address(rsc));
        emit Callback(DESTINATION_CHAIN_ID, CALLBACK_RECEIVER, CALLBACK_GAS_LIMIT, payload);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, updatedAt));

        (
            uint256 signalNonce,
            uint256 originChainId,
            uint64 configGeneration,
            uint64 createdAt,
            uint64 signalExpiresAt,
            RebalanceTriggerRSC.SignalStatus status
        ) = rsc.activeSignals(1);

        assertEq(signalNonce, 1);
        assertEq(originChainId, ORIGIN_CHAIN_ID);
        assertEq(configGeneration, 3);
        assertEq(createdAt, updatedAt);
        assertEq(signalExpiresAt, expiresAt);
        assertEq(uint256(status), uint256(RebalanceTriggerRSC.SignalStatus.Active));

        int256[] memory referencesAfterSignal = rsc.getConfirmedReferencePrices(1);
        assertEq(referencesAfterSignal[0], 1_000e8);
        assertEq(rsc.lastConfirmedAt(1), 0);
    }

    function test_confirm_signal_is_idempotent_and_updates_reference_prices() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));

        vm.warp(block.timestamp + 1);

        vm.recordLogs();
        vm.prank(owner);
        rsc.confirmSignal(1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        int256[] memory references = rsc.getConfirmedReferencePrices(1);
        assertEq(references[0], 1_100e8);
        assertEq(rsc.lastConfirmedNonce(1), 1);
        assertEq(
            uint256(rsc.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.Confirmed)
        );

        vm.recordLogs();
        vm.prank(owner);
        rsc.confirmSignal(1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        assertEq(
            uint256(rsc.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.Confirmed)
        );

        vm.warp(block.timestamp + 30 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (uint256 activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 0);

        vm.warp(block.timestamp + 31 minutes);
        _seedHealthySequencer(block.timestamp - 2 hours);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 2);
    }

    function test_confirm_signal_rejects_stale_latest_prices() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));

        vm.warp(block.timestamp + 2 hours + 1);

        vm.recordLogs();
        vm.prank(owner);
        rsc.confirmSignal(1, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                RebalanceTriggerRSC.InvalidConfig.selector, "stale latest oracle price"
            )
        );
        _applyControlLogs(rsc, vm.getRecordedLogs());
    }

    function test_confirm_signal_rejects_skewed_latest_prices() public {
        RebalanceTriggerRSC.OracleBinding[] memory oracleBindings =
            new RebalanceTriggerRSC.OracleBinding[](2);
        oracleBindings[0] = RebalanceTriggerRSC.OracleBinding({
            originChainId: ORIGIN_CHAIN_ID, oracle: ORACLE_ONE, confirmedReferencePrice: 1_000e8
        });
        oracleBindings[1] = RebalanceTriggerRSC.OracleBinding({
            originChainId: ORIGIN_CHAIN_ID, oracle: ORACLE_TWO, confirmedReferencePrice: 1_000e8
        });

        vm.prank(owner);
        rsc.updatePoolConfig(
            1, _settings(500, 3, true, false, 3), oracleBindings, _sequencerBindings()
        );
        _seedHealthySequencer(block.timestamp - 2 hours);

        uint64 activationTimestamp = uint64(block.timestamp);
        uint64 skewedTimestamp = activationTimestamp + 901;

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_TWO, 1_000e8, activationTimestamp));
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, activationTimestamp));

        vm.warp(skewedTimestamp);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_TWO, 1_000e8, skewedTimestamp));

        vm.recordLogs();
        vm.prank(owner);
        rsc.confirmSignal(1, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                RebalanceTriggerRSC.InvalidConfig.selector, "skewed latest oracle prices"
            )
        );
        _applyControlLogs(rsc, vm.getRecordedLogs());
    }

    function test_cancel_signal_is_idempotent_and_applies_cooldown_without_baseline_mutation()
        public
    {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));

        vm.recordLogs();
        vm.prank(owner);
        rsc.cancelSignal(1, 1, 9);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        assertEq(
            uint256(rsc.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.Cancelled)
        );

        int256[] memory references = rsc.getConfirmedReferencePrices(1);
        assertEq(references[0], 1_000e8);

        vm.recordLogs();
        vm.prank(owner);
        rsc.cancelSignal(1, 1, 9);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        vm.warp(block.timestamp + 30 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (uint256 activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 0);

        vm.warp(block.timestamp + 31 minutes);
        _seedHealthySequencer(block.timestamp - 2 hours);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 2);
    }

    function test_expire_signal_is_permissionless_after_ttl_and_idempotent() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));

        vm.recordLogs();
        rsc.expireSignal(1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        (uint256 activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 1);
        assertEq(uint256(rsc.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.None));

        vm.warp(block.timestamp + SIGNAL_TTL_SECONDS + 1);
        vm.recordLogs();
        vm.prank(makeAddr("keeper"));
        rsc.expireSignal(1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        assertEq(
            uint256(rsc.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.Expired)
        );

        vm.recordLogs();
        vm.prank(makeAddr("keeper"));
        rsc.expireSignal(1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        assertEq(
            uint256(rsc.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.Expired)
        );
    }

    function test_sequencer_seed_grace_and_seed_staleness_gate_signal_emission() public {
        _configureSinglePool(500, 3);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));
        (uint256 activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 0);

        _seedHealthySequencer(block.timestamp - 30 minutes);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 0);

        vm.warp(block.timestamp + 31 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 1);

        vm.recordLogs();
        vm.prank(owner);
        rsc.cancelSignal(1, 1, 4);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        vm.warp(block.timestamp + 61 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_300e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 0);

        _seedHealthySequencer(block.timestamp - 2 hours);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_300e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 2);
    }

    function test_sequencer_event_refreshes_seed_liveness() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        vm.warp(block.timestamp + 50 minutes);
        uint64 refreshedStartedAt =
            uint64(block.timestamp - rsc.SEQUENCER_GRACE_PERIOD_SECONDS() + 10 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, SEQUENCER_FEED, 0, refreshedStartedAt));

        vm.warp(block.timestamp + 20 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));

        (uint256 activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 1);
    }

    function test_seed_sequencer_status_rejects_zero_started_at() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                RebalanceTriggerRSC.InvalidSequencerSeed.selector,
                uint64(0),
                uint64(block.timestamp)
            )
        );
        rsc.seedSequencerStatus(ORIGIN_CHAIN_ID, SEQUENCER_FEED, true, 0);
    }

    function test_max_callbacks_per_day_caps_storm_until_window_resets() public {
        _configureSinglePool(500, 3, 1);
        _seedHealthySequencer(block.timestamp - 2 hours);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));
        vm.recordLogs();
        vm.prank(owner);
        rsc.cancelSignal(1, 1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        vm.warp(block.timestamp + 61 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (uint256 activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 0);

        uint64 resetWindowTimestamp = uint64(block.timestamp + 1 days + 1);
        vm.warp(resetWindowTimestamp);
        _seedHealthySequencer(resetWindowTimestamp - 2 hours);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_300e8, resetWindowTimestamp));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 2);
    }

    function test_pool_and_global_pause_block_new_signals() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        vm.prank(owner);
        rsc.pausePool(1);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));
        (uint256 activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 0);

        vm.prank(owner);
        rsc.resumePool(1);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 1);

        vm.recordLogs();
        vm.prank(owner);
        rsc.cancelSignal(1, 1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        vm.prank(owner);
        rsc.pauseAll();

        vm.warp(block.timestamp + 61 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 0);

        vm.prank(owner);
        rsc.resumeAll();

        _seedHealthySequencer(block.timestamp - 2 hours);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, uint64(block.timestamp)));
        (activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 2);
    }

    function test_pause_all_remains_bounded_after_subscription_churn() public {
        MockSystemContract implementation = new MockSystemContract();
        vm.etch(SYSTEM_ADDRESS, address(implementation).code);
        vm.chainId(REACTIVE_CHAIN_ID);

        vm.prank(owner);
        RebalanceTriggerRSC rnModeRsc = new RebalanceTriggerRSC(
            owner, RVM_ID, CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, REACTIVE_CHAIN_ID
        );

        vm.startPrank(owner);
        rnModeRsc.setReceiverApproved(DESTINATION_CHAIN_ID, CALLBACK_RECEIVER, true);
        rnModeRsc.setSupportedOriginChain(ORIGIN_CHAIN_ID, true);

        for (uint64 generation = 1; generation <= 80; generation++) {
            rnModeRsc.updatePoolConfig(
                1,
                _settings(500, generation, true, false, 3),
                _oracleBindings(address(uint160(0x6000 + generation))),
                _sequencerBindings(address(uint160(0x7000 + generation)))
            );
        }
        vm.stopPrank();

        MockSystemContract system = MockSystemContract(payable(SYSTEM_ADDRESS));
        uint256 unsubscribeCountBeforePause = system.unsubscribeCallCount();

        vm.prank(owner);
        (bool pauseSucceeded,) = address(rnModeRsc).call{ gas: 150_000 }(
            abi.encodeCall(RebalanceTriggerRSC.pauseAll, ())
        );

        assertTrue(pauseSucceeded);
        assertTrue(rnModeRsc.globalPaused());
        assertEq(system.unsubscribeCallCount(), unsubscribeCountBeforePause);

        uint256 subscribeCountBeforeResume = system.subscribeCallCount();
        vm.prank(owner);
        (bool resumeSucceeded,) = address(rnModeRsc).call{ gas: 150_000 }(
            abi.encodeCall(RebalanceTriggerRSC.resumeAll, ())
        );

        assertTrue(resumeSucceeded);
        assertFalse(rnModeRsc.globalPaused());
        assertEq(system.unsubscribeCallCount(), unsubscribeCountBeforePause);
        assertEq(system.subscribeCallCount(), subscribeCountBeforeResume);
    }

    function test_oracle_updates_ignore_zero_future_and_non_monotonic_timestamps() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        bytes32 oracleKey = keccak256(abi.encode(ORIGIN_CHAIN_ID, ORACLE_ONE));

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, 0));
        (int256 price, uint64 updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        rsc.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp + 1))
        );
        (price, updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 0);
        assertEq(updatedAt, 0);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));
        (price, updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 1_100e8);
        assertEq(updatedAt, uint64(block.timestamp));

        rsc.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_120e8, uint64(block.timestamp - 1))
        );
        (price, updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 1_100e8);
        assertEq(updatedAt, uint64(block.timestamp));

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_120e8, uint64(block.timestamp)));
        (price, updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 1_120e8);
        assertEq(updatedAt, uint64(block.timestamp));
    }

    function test_config_update_resets_price_jump_cap_for_owner_recovery() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        bytes32 oracleKey = keccak256(abi.encode(ORIGIN_CHAIN_ID, ORACLE_ONE));

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_000e8, uint64(block.timestamp)));

        uint64 repricedAt = uint64(block.timestamp + 1);
        vm.warp(repricedAt);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_600e8, repricedAt));
        (int256 price, uint64 updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 1_000e8);
        assertEq(updatedAt, repricedAt - 1);

        vm.prank(owner);
        rsc.updatePoolConfig(
            1, _settings(500, 4, true, false, 3), _oracleBindings(), _sequencerBindings()
        );

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_600e8, repricedAt));
        (price, updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 1_600e8);
        assertEq(updatedAt, repricedAt);

        (uint256 activeNonce,,,,,) = rsc.activeSignals(1);
        assertEq(activeNonce, 1);
    }

    function test_config_update_preserves_shared_latest_price_for_other_pools() public {
        vm.prank(owner);
        rsc.updatePoolConfig(
            1, _settings(500, 3, true, false, 3), _oracleBindings(ORACLE_ONE), _sequencerBindings()
        );

        vm.prank(owner);
        rsc.updatePoolConfig(
            2, _settings(500, 1, true, false, 3), _oracleBindings(ORACLE_ONE), _sequencerBindings()
        );

        _seedHealthySequencer(block.timestamp - 2 hours);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_020e8, uint64(block.timestamp)));

        bytes32 oracleKey = keccak256(abi.encode(ORIGIN_CHAIN_ID, ORACLE_ONE));
        (int256 price, uint64 updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 1_020e8);
        assertEq(updatedAt, uint64(block.timestamp));

        vm.prank(owner);
        rsc.updatePoolConfig(
            1, _settings(500, 4, true, false, 3), _oracleBindings(ORACLE_TWO), _sequencerBindings()
        );

        (price, updatedAt) = rsc.latestPrices(oracleKey);
        assertEq(price, 1_020e8);
        assertEq(updatedAt, uint64(block.timestamp));
    }

    function test_oracle_pool_index_tracks_relevant_active_pools() public {
        vm.prank(owner);
        rsc.updatePoolConfig(
            1, _settings(500, 3, true, false, 3), _oracleBindings(ORACLE_ONE), _sequencerBindings()
        );

        vm.prank(owner);
        rsc.updatePoolConfig(
            2, _settings(500, 1, true, false, 3), _oracleBindings(ORACLE_TWO), _sequencerBindings()
        );

        uint256[] memory oracleOnePools = rsc.getOraclePoolIds(ORIGIN_CHAIN_ID, ORACLE_ONE);
        uint256[] memory oracleTwoPools = rsc.getOraclePoolIds(ORIGIN_CHAIN_ID, ORACLE_TWO);
        assertEq(oracleOnePools.length, 1);
        assertEq(oracleOnePools[0], 1);
        assertEq(oracleTwoPools.length, 1);
        assertEq(oracleTwoPools[0], 2);

        vm.prank(owner);
        rsc.updatePoolConfig(
            1, _settings(500, 4, true, false, 3), _oracleBindings(ORACLE_TWO), _sequencerBindings()
        );

        oracleOnePools = rsc.getOraclePoolIds(ORIGIN_CHAIN_ID, ORACLE_ONE);
        oracleTwoPools = rsc.getOraclePoolIds(ORIGIN_CHAIN_ID, ORACLE_TWO);
        assertEq(oracleOnePools.length, 0);
        assertEq(oracleTwoPools.length, 2);

        _seedHealthySequencer(block.timestamp - 2 hours);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));

        (uint256 reconfiguredPoolNonce,,,,,) = rsc.activeSignals(1);
        (uint256 indexedPoolNonce,,,,,) = rsc.activeSignals(2);
        assertEq(reconfiguredPoolNonce, 0);
        assertEq(indexedPoolNonce, 0);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_TWO, 1_100e8, uint64(block.timestamp)));

        (reconfiguredPoolNonce,,,,,) = rsc.activeSignals(1);
        (indexedPoolNonce,,,,,) = rsc.activeSignals(2);
        assertEq(reconfiguredPoolNonce, 1);
        assertEq(indexedPoolNonce, 1);

        vm.recordLogs();
        vm.prank(owner);
        rsc.cancelSignal(1, 1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        vm.recordLogs();
        vm.prank(owner);
        rsc.cancelSignal(2, 1, 1);
        _applyControlLogs(rsc, vm.getRecordedLogs());

        vm.prank(owner);
        rsc.removePool(1);

        uint256[] memory activePoolIds = rsc.getKnownPoolIds();
        assertEq(activePoolIds.length, 1);
        assertEq(activePoolIds[0], 2);

        vm.warp(block.timestamp + 61 minutes);
        _seedHealthySequencer(block.timestamp - 2 hours);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_TWO, 1_200e8, uint64(block.timestamp)));

        (uint256 removedPoolNonce,,,,,) = rsc.activeSignals(1);
        (uint256 remainingPoolNonce,,,,,) = rsc.activeSignals(2);
        assertEq(removedPoolNonce, 0);
        assertEq(remainingPoolNonce, 2);
    }

    function test_rnk_config_does_not_affect_vm_copy_without_control_event() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();

        vm.startPrank(owner);
        rnModeRsc.setReceiverApproved(DESTINATION_CHAIN_ID, CALLBACK_RECEIVER, true);
        rnModeRsc.setSupportedOriginChain(ORIGIN_CHAIN_ID, true);
        rnModeRsc.updatePoolConfig(
            1, _settings(500, 3, true, false, 3), _oracleBindings(), _sequencerBindings()
        );
        rnModeRsc.seedSequencerStatus(
            ORIGIN_CHAIN_ID, SEQUENCER_FEED, true, uint64(block.timestamp - 2 hours)
        );
        vm.stopPrank();

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );

        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
    }

    function test_control_events_apply_config_to_vm_copy_and_allow_signal() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();

        Vm.Log[] memory controlLogs = _recordInitialControlLogs(rnModeRsc);
        _applyControlLogs(vmCopy, controlLogs);

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );

        (uint256 activeNonce, uint256 originChainId, uint64 configGeneration,,,) =
            vmCopy.activeSignals(1);
        assertEq(activeNonce, 1);
        assertEq(originChainId, ORIGIN_CHAIN_ID);
        assertEq(configGeneration, 3);
    }

    function test_vm_copy_accepts_control_logs_from_reactive_chain_when_local_chain_changes()
        public
    {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();

        Vm.Log[] memory controlLogs = _recordInitialControlLogs(rnModeRsc);
        vm.chainId(REACTIVE_CHAIN_ID + 11);
        _applyControlLogs(vmCopy, controlLogs);

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );

        (uint256 activeNonce, uint256 originChainId, uint64 configGeneration,,,) =
            vmCopy.activeSignals(1);
        assertEq(activeNonce, 1);
        assertEq(originChainId, ORIGIN_CHAIN_ID);
        assertEq(configGeneration, 3);
    }

    function test_signal_outcome_event_clears_vm_active_signal() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();
        _applyControlLogs(vmCopy, _recordInitialControlLogs(rnModeRsc));

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );
        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 1);

        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.publishSignalOutcome(
            1, 1, uint8(RebalanceTriggerRSC.SignalStatus.Cancelled), 7, uint64(block.timestamp)
        );
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        (activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
        assertEq(
            uint256(vmCopy.signalStatuses(1, 1)),
            uint256(RebalanceTriggerRSC.SignalStatus.Cancelled)
        );
    }

    function test_owner_published_stale_cancel_outcome_cannot_bypass_cooldown() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();
        _applyControlLogs(vmCopy, _recordInitialControlLogs(rnModeRsc));

        uint64 signalTimestamp = uint64(block.timestamp);
        vmCopy.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, signalTimestamp));

        vm.warp(signalTimestamp + 30 minutes);
        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.publishSignalOutcome(
            1, 1, uint8(RebalanceTriggerRSC.SignalStatus.Cancelled), 7, signalTimestamp
        );
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        uint64 blockedTimestamp = signalTimestamp + 61 minutes;
        vm.warp(blockedTimestamp);
        vmCopy.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, blockedTimestamp));
        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);

        uint64 recoveredTimestamp = signalTimestamp + 91 minutes;
        vm.warp(recoveredTimestamp);
        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.seedSequencerStatus(
            ORIGIN_CHAIN_ID, SEQUENCER_FEED, true, recoveredTimestamp - 2 hours
        );
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        vmCopy.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_200e8, recoveredTimestamp));
        (activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 2);
    }

    function test_rnk_confirm_and_cancel_emit_control_events_without_local_active_signal() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();
        _applyControlLogs(vmCopy, _recordInitialControlLogs(rnModeRsc));

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );
        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 1);

        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.confirmSignal(1, 1);
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        (activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
        assertEq(
            uint256(vmCopy.signalStatuses(1, 1)),
            uint256(RebalanceTriggerRSC.SignalStatus.Confirmed)
        );

        vm.warp(block.timestamp + 61 minutes);
        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.seedSequencerStatus(
            ORIGIN_CHAIN_ID, SEQUENCER_FEED, true, uint64(block.timestamp - 2 hours)
        );
        _applyControlLogs(vmCopy, vm.getRecordedLogs());
        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_300e8, uint64(block.timestamp))
        );
        (activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 2);

        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.cancelSignal(1, 2, 8);
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        (activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
        assertEq(
            uint256(vmCopy.signalStatuses(1, 2)),
            uint256(RebalanceTriggerRSC.SignalStatus.Cancelled)
        );
    }

    function test_permissionless_expiry_request_clears_vm_signal_after_ttl() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();
        _applyControlLogs(vmCopy, _recordInitialControlLogs(rnModeRsc));

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );

        vm.recordLogs();
        vm.prank(makeAddr("keeper"));
        rnModeRsc.expireSignal(1, 1);
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 1);
        assertEq(
            uint256(vmCopy.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.None)
        );

        vm.warp(block.timestamp + SIGNAL_TTL_SECONDS + 1);
        vm.recordLogs();
        vm.prank(makeAddr("keeper"));
        rnModeRsc.expireSignal(1, 1);
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        (activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
        assertEq(
            uint256(vmCopy.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.Expired)
        );

        vm.recordLogs();
        vm.prank(makeAddr("keeper"));
        rnModeRsc.expireSignal(1, 1);
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        assertEq(
            uint256(vmCopy.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.Expired)
        );
    }

    function test_owner_published_expired_outcome_cannot_bypass_ttl() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();
        _applyControlLogs(vmCopy, _recordInitialControlLogs(rnModeRsc));

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );

        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.publishSignalOutcome(
            1, 1, uint8(RebalanceTriggerRSC.SignalStatus.Expired), 0, uint64(block.timestamp)
        );
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 1);
        assertEq(
            uint256(vmCopy.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.None)
        );

        uint64 expiredOutcomeTimestamp = uint64(block.timestamp + SIGNAL_TTL_SECONDS + 1);
        vm.warp(expiredOutcomeTimestamp);
        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.publishSignalOutcome(
            1, 1, uint8(RebalanceTriggerRSC.SignalStatus.Expired), 0, expiredOutcomeTimestamp
        );
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        (activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
        assertEq(
            uint256(vmCopy.signalStatuses(1, 1)), uint256(RebalanceTriggerRSC.SignalStatus.Expired)
        );
    }

    function test_pool_removed_control_event_cancels_vm_active_signal() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();
        _applyControlLogs(vmCopy, _recordInitialControlLogs(rnModeRsc));

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );
        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 1);

        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.removePool(1);
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        (activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
        assertEq(
            uint256(vmCopy.signalStatuses(1, 1)),
            uint256(RebalanceTriggerRSC.SignalStatus.Cancelled)
        );
    }

    function test_control_logs_from_wrong_chain_or_contract_are_ignored() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();

        Vm.Log[] memory entries = _recordInitialControlLogs(rnModeRsc);
        vmCopy.react(_logRecord(entries[0], address(0xdead)));
        vmCopy.react(_logRecordWithChain(entries[1], address(vmCopy), REACTIVE_CHAIN_ID + 1));

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );

        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
    }

    function test_pause_control_event_blocks_vm_signal_emission() public {
        (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy) = _deployRnAndVmPair();
        _applyControlLogs(vmCopy, _recordInitialControlLogs(rnModeRsc));

        vm.recordLogs();
        vm.prank(owner);
        rnModeRsc.pauseAll();
        _applyControlLogs(vmCopy, vm.getRecordedLogs());

        vmCopy.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp))
        );
        (uint256 activeNonce,,,,,) = vmCopy.activeSignals(1);
        assertEq(activeNonce, 0);
    }

    function test_rn_mode_subscribes_and_unsubscribes_through_system_contract() public {
        MockSystemContract implementation = new MockSystemContract();
        vm.etch(SYSTEM_ADDRESS, address(implementation).code);
        vm.chainId(REACTIVE_CHAIN_ID);

        vm.prank(owner);
        RebalanceTriggerRSC rnModeRsc = new RebalanceTriggerRSC(
            owner, RVM_ID, CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, REACTIVE_CHAIN_ID
        );

        vm.prank(owner);
        rnModeRsc.setReceiverApproved(DESTINATION_CHAIN_ID, CALLBACK_RECEIVER, true);

        vm.prank(owner);
        rnModeRsc.setSupportedOriginChain(ORIGIN_CHAIN_ID, true);

        vm.prank(owner);
        rnModeRsc.updatePoolConfig(
            1, _settings(500, 3, true, false, 3), _oracleBindings(), _sequencerBindings()
        );

        MockSystemContract system = MockSystemContract(payable(SYSTEM_ADDRESS));
        assertFalse(rnModeRsc.isVmMode());
        assertEq(system.subscribeCallCount(), 13);
        (uint256 controlChainId,,,,,) = system.subscribeCalls(0);
        assertEq(controlChainId, REACTIVE_CHAIN_ID);

        vm.prank(owner);
        rnModeRsc.pausePool(1);
        assertEq(system.unsubscribeCallCount(), 2);

        vm.prank(owner);
        rnModeRsc.resumePool(1);
        assertEq(system.subscribeCallCount(), 15);

        vm.prank(owner);
        rnModeRsc.pauseAll();
        assertEq(system.unsubscribeCallCount(), 2);

        vm.prank(owner);
        rnModeRsc.resumeAll();
        assertEq(system.subscribeCallCount(), 15);
    }

    function test_rn_mode_rejects_reactive_chain_id_mismatch_during_deploy() public {
        MockSystemContract implementation = new MockSystemContract();
        vm.etch(SYSTEM_ADDRESS, address(implementation).code);
        vm.chainId(REACTIVE_CHAIN_ID);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                RebalanceTriggerRSC.ReactiveChainIdMismatch.selector,
                OTHER_REACTIVE_CHAIN_ID,
                REACTIVE_CHAIN_ID
            )
        );
        new RebalanceTriggerRSC(
            owner, RVM_ID, CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, OTHER_REACTIVE_CHAIN_ID
        );
    }

    function test_sequencer_health_is_keyed_by_feed_for_same_origin_pools() public {
        vm.prank(owner);
        rsc.updatePoolConfig(
            1,
            _settings(500, 3, true, false, 3),
            _oracleBindings(),
            _sequencerBindings(SEQUENCER_FEED)
        );

        vm.prank(owner);
        rsc.updatePoolConfig(
            2,
            _settings(500, 1, true, false, 3),
            _oracleBindings(),
            _sequencerBindings(SEQUENCER_FEED_TWO)
        );

        _seedHealthySequencer(SEQUENCER_FEED, block.timestamp - 2 hours);
        _seedHealthySequencer(SEQUENCER_FEED_TWO, block.timestamp - 2 hours);

        vm.warp(block.timestamp + rsc.MAX_SEQUENCER_SEED_AGE_SECONDS() + 1);
        rsc.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, SEQUENCER_FEED, 0, uint64(block.timestamp - 2 hours))
        );
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));

        (uint256 refreshedFeedNonce,,,,,) = rsc.activeSignals(1);
        (uint256 staleFeedNonce,,,,,) = rsc.activeSignals(2);
        assertEq(refreshedFeedNonce, 0);
        assertEq(staleFeedNonce, 0);

        uint64 healthySequencerStartedAt =
            uint64(block.timestamp - rsc.SEQUENCER_GRACE_PERIOD_SECONDS() - 1);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, SEQUENCER_FEED, 0, healthySequencerStartedAt));
        vm.warp(block.timestamp + 1);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_120e8, uint64(block.timestamp)));

        (refreshedFeedNonce,,,,,) = rsc.activeSignals(1);
        (staleFeedNonce,,,,,) = rsc.activeSignals(2);
        assertEq(refreshedFeedNonce, 1);
        assertEq(staleFeedNonce, 0);
    }

    function test_sequencer_updates_ignore_zero_future_and_non_monotonic_timestamps() public {
        _configureSinglePool(500, 3);
        _seedHealthySequencer(block.timestamp - 2 hours);

        bytes32 sequencerKey = keccak256(abi.encode(ORIGIN_CHAIN_ID, SEQUENCER_FEED));
        (bool isSeeded, bool isUp, uint64 startedAt, uint64 seededAt) =
            rsc.sequencerStates(sequencerKey);
        assertTrue(isSeeded);
        assertTrue(isUp);

        vm.warp(block.timestamp + 1 hours);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, SEQUENCER_FEED, 0, 0));
        (,, uint64 rejectedStartedAt, uint64 rejectedSeededAt) = rsc.sequencerStates(sequencerKey);
        assertEq(rejectedStartedAt, startedAt);
        assertEq(rejectedSeededAt, seededAt);

        rsc.react(
            _answerUpdatedLog(ORIGIN_CHAIN_ID, SEQUENCER_FEED, 0, uint64(block.timestamp + 1))
        );
        (,, rejectedStartedAt, rejectedSeededAt) = rsc.sequencerStates(sequencerKey);
        assertEq(rejectedStartedAt, startedAt);
        assertEq(rejectedSeededAt, seededAt);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, SEQUENCER_FEED, 0, startedAt));
        (,, rejectedStartedAt, rejectedSeededAt) = rsc.sequencerStates(sequencerKey);
        assertEq(rejectedStartedAt, startedAt);
        assertEq(rejectedSeededAt, seededAt);

        uint64 freshStartedAt = uint64(block.timestamp);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, SEQUENCER_FEED, 0, freshStartedAt));
        (,, uint64 acceptedStartedAt, uint64 acceptedSeededAt) = rsc.sequencerStates(sequencerKey);
        assertEq(acceptedStartedAt, freshStartedAt);
        assertEq(acceptedSeededAt, freshStartedAt);
    }

    function test_accepts_initial_funding_during_deploy() public {
        vm.deal(owner, 0.01 ether);
        vm.prank(owner);
        RebalanceTriggerRSC fundedRsc = new RebalanceTriggerRSC{ value: 0.01 ether }(
            owner, RVM_ID, CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, REACTIVE_CHAIN_ID
        );

        assertEq(address(fundedRsc).balance, 0.01 ether);
    }

    function test_rejects_zero_rvm_id_during_deploy() public {
        vm.expectRevert(RebalanceTriggerRSC.InvalidReactiveVmId.selector);
        new RebalanceTriggerRSC(
            owner, address(0), CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, REACTIVE_CHAIN_ID
        );
    }

    function test_updatePoolConfig_reverts_when_receiver_is_not_approved() public {
        address strangerReceiver = address(0xdead);

        vm.prank(owner);
        vm.expectRevert(RebalanceTriggerRSC.ReceiverNotApproved.selector);
        rsc.updatePoolConfig(
            1,
            RebalanceTriggerRSC.PoolSettingsInput({
                destinationChainId: DESTINATION_CHAIN_ID,
                callbackReceiver: strangerReceiver,
                dailyCapUsd: 1_000_000e6,
                configGeneration: 1,
                cooldownSeconds: 1 hours,
                maxOracleSkewSeconds: 900,
                maxOracleAgeSeconds: 2 hours,
                thresholdBps: 500,
                maxCallbacksPerDay: 3,
                enabled: true,
                paused: false
            }),
            _oracleBindings(),
            _sequencerBindings()
        );
    }

    function test_updatePoolConfig_reverts_when_origin_chain_is_not_supported() public {
        uint256 unsupportedChain = 4242;

        RebalanceTriggerRSC.OracleBinding[] memory oracleBindings =
            new RebalanceTriggerRSC.OracleBinding[](1);
        oracleBindings[0] = RebalanceTriggerRSC.OracleBinding({
            originChainId: unsupportedChain, oracle: ORACLE_ONE, confirmedReferencePrice: 1_000e8
        });

        RebalanceTriggerRSC.SequencerBinding[] memory sequencerBindings =
            new RebalanceTriggerRSC.SequencerBinding[](1);
        sequencerBindings[0] = RebalanceTriggerRSC.SequencerBinding({
            originChainId: unsupportedChain, feed: SEQUENCER_FEED
        });

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                RebalanceTriggerRSC.OriginChainNotSupported.selector, unsupportedChain
            )
        );
        rsc.updatePoolConfig(
            1, _settings(500, 1, true, false, 3), oracleBindings, sequencerBindings
        );
    }

    function test_updatePoolConfig_reverts_when_oracle_count_exceeds_cap() public {
        uint256 oversizedCount = uint256(rsc.MAX_ORACLES_PER_POOL()) + 1;

        RebalanceTriggerRSC.OracleBinding[] memory oracleBindings =
            new RebalanceTriggerRSC.OracleBinding[](oversizedCount);
        for (uint256 ix = 0; ix < oversizedCount; ix++) {
            oracleBindings[ix] = RebalanceTriggerRSC.OracleBinding({
                originChainId: ORIGIN_CHAIN_ID,
                oracle: address(uint160(0x10000 + ix)),
                confirmedReferencePrice: 1_000e8
            });
        }

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(RebalanceTriggerRSC.InvalidConfig.selector, "oracle count")
        );
        rsc.updatePoolConfig(
            1, _settings(500, 1, true, false, 3), oracleBindings, _sequencerBindings()
        );
    }

    function test_updatePoolConfig_accepts_max_size_bindings_and_republishes() public {
        RebalanceTriggerRSC.OracleBinding[] memory oracleBindings = _maxOracleBindings();
        RebalanceTriggerRSC.SequencerBinding[] memory sequencerBindings = _maxSequencerBindings();

        vm.prank(owner);
        rsc.updatePoolConfig(
            9, _settings(500, 3, true, false, 3), oracleBindings, sequencerBindings
        );

        RebalanceTriggerRSC.OracleBinding[] memory configuredOracles = rsc.getPoolOracles(9);
        RebalanceTriggerRSC.SequencerBinding[] memory configuredSequencers =
            rsc.getPoolSequencers(9);
        assertEq(configuredOracles.length, rsc.MAX_ORACLES_PER_POOL());
        assertEq(configuredSequencers.length, rsc.MAX_SEQUENCERS_PER_POOL());

        vm.prank(owner);
        rsc.updatePoolConfig(
            9, _settings(500, 4, true, false, 3), oracleBindings, sequencerBindings
        );

        RebalanceTriggerRSC.PoolSettings memory settings = rsc.getPoolConfig(9);
        assertEq(settings.configGeneration, 4);
        assertEq(settings.maxOracleAgeSeconds, 2 hours);
    }

    function test_updatePoolConfig_reverts_when_oracle_age_zero_or_above_ceiling() public {
        RebalanceTriggerRSC.PoolSettingsInput memory zeroAge = _settings(500, 1, true, false, 3);
        zeroAge.maxOracleAgeSeconds = 0;

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(RebalanceTriggerRSC.InvalidConfig.selector, "oracle age")
        );
        rsc.updatePoolConfig(1, zeroAge, _oracleBindings(), _sequencerBindings());

        RebalanceTriggerRSC.PoolSettingsInput memory pastCeiling = _settings(500, 1, true, false, 3);
        pastCeiling.maxOracleAgeSeconds = rsc.MAX_ORACLE_AGE_CEILING_SECONDS() + 1;

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(RebalanceTriggerRSC.InvalidConfig.selector, "oracle age")
        );
        rsc.updatePoolConfig(1, pastCeiling, _oracleBindings(), _sequencerBindings());
    }

    function test_updatePoolConfig_reverts_when_config_generation_is_zero() public {
        RebalanceTriggerRSC.PoolSettingsInput memory zeroGeneration =
            _settings(500, 0, true, false, 3);

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(RebalanceTriggerRSC.InvalidConfig.selector, "config generation")
        );
        rsc.updatePoolConfig(1, zeroGeneration, _oracleBindings(), _sequencerBindings());
    }

    function test_per_pool_oracle_age_gates_signal_emission() public {
        RebalanceTriggerRSC.PoolSettingsInput memory tightAge = _settings(500, 1, true, false, 3);
        tightAge.maxOracleAgeSeconds = 30 minutes;

        vm.prank(owner);
        rsc.updatePoolConfig(1, tightAge, _oracleBindings(), _sequencerBindings());

        _seedHealthySequencer(block.timestamp - 2 hours);

        uint64 staleUpdatedAt = uint64(block.timestamp - 31 minutes);
        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, staleUpdatedAt));

        (uint256 staleNonce,,,,,) = rsc.activeSignals(1);
        assertEq(staleNonce, 0);

        rsc.react(_answerUpdatedLog(ORIGIN_CHAIN_ID, ORACLE_ONE, 1_100e8, uint64(block.timestamp)));

        (uint256 freshNonce,,,,,) = rsc.activeSignals(1);
        assertEq(freshNonce, 1);
    }

    function _configureSinglePool(uint16 thresholdBps, uint64 generation) internal {
        _configureSinglePool(thresholdBps, generation, 3);
    }

    function _configureSinglePool(uint16 thresholdBps, uint64 generation, uint16 maxCallbacksPerDay)
        internal
    {
        vm.prank(owner);
        rsc.updatePoolConfig(
            1,
            _settings(thresholdBps, generation, true, false, maxCallbacksPerDay),
            _oracleBindings(),
            _sequencerBindings()
        );
    }

    function _settings(
        uint16 thresholdBps,
        uint64 generation,
        bool enabled,
        bool paused,
        uint16 maxCallbacksPerDay
    ) internal pure returns (RebalanceTriggerRSC.PoolSettingsInput memory) {
        return RebalanceTriggerRSC.PoolSettingsInput({
            destinationChainId: DESTINATION_CHAIN_ID,
            callbackReceiver: CALLBACK_RECEIVER,
            dailyCapUsd: 1_000_000e6,
            configGeneration: generation,
            cooldownSeconds: 1 hours,
            maxOracleSkewSeconds: 900,
            maxOracleAgeSeconds: 2 hours,
            thresholdBps: thresholdBps,
            maxCallbacksPerDay: maxCallbacksPerDay,
            enabled: enabled,
            paused: paused
        });
    }

    function _oracleBindings()
        internal
        pure
        returns (RebalanceTriggerRSC.OracleBinding[] memory bindings)
    {
        return _oracleBindings(ORACLE_ONE);
    }

    function _oracleBindings(address oracle)
        internal
        pure
        returns (RebalanceTriggerRSC.OracleBinding[] memory bindings)
    {
        bindings = new RebalanceTriggerRSC.OracleBinding[](1);
        bindings[0] = RebalanceTriggerRSC.OracleBinding({
            originChainId: ORIGIN_CHAIN_ID, oracle: oracle, confirmedReferencePrice: 1_000e8
        });
    }

    function _sequencerBindings()
        internal
        pure
        returns (RebalanceTriggerRSC.SequencerBinding[] memory bindings)
    {
        return _sequencerBindings(SEQUENCER_FEED);
    }

    function _sequencerBindings(address feed)
        internal
        pure
        returns (RebalanceTriggerRSC.SequencerBinding[] memory bindings)
    {
        bindings = new RebalanceTriggerRSC.SequencerBinding[](1);
        bindings[0] =
            RebalanceTriggerRSC.SequencerBinding({ originChainId: ORIGIN_CHAIN_ID, feed: feed });
    }

    function _maxOracleBindings()
        internal
        view
        returns (RebalanceTriggerRSC.OracleBinding[] memory bindings)
    {
        uint256 oracleCount = rsc.MAX_ORACLES_PER_POOL();
        bindings = new RebalanceTriggerRSC.OracleBinding[](oracleCount);

        for (uint256 ix = 0; ix < oracleCount; ix++) {
            bindings[ix] = RebalanceTriggerRSC.OracleBinding({
                originChainId: ORIGIN_CHAIN_ID,
                oracle: address(uint160(0x4000 + ix)),
                confirmedReferencePrice: 1_000e8
            });
        }
    }

    function _maxSequencerBindings()
        internal
        view
        returns (RebalanceTriggerRSC.SequencerBinding[] memory bindings)
    {
        uint256 sequencerCount = rsc.MAX_SEQUENCERS_PER_POOL();
        bindings = new RebalanceTriggerRSC.SequencerBinding[](sequencerCount);

        for (uint256 ix = 0; ix < sequencerCount; ix++) {
            bindings[ix] = RebalanceTriggerRSC.SequencerBinding({
                originChainId: ORIGIN_CHAIN_ID, feed: address(uint160(0x5000 + ix))
            });
        }
    }

    function _seedHealthySequencer(uint256 startedAt) internal {
        _seedHealthySequencer(SEQUENCER_FEED, startedAt);
    }

    function _seedHealthySequencer(address feed, uint256 startedAt) internal {
        vm.prank(owner);
        rsc.seedSequencerStatus(ORIGIN_CHAIN_ID, feed, true, uint64(startedAt));
    }

    function _deployRnAndVmPair()
        internal
        returns (RebalanceTriggerRSC rnModeRsc, RebalanceTriggerRSC vmCopy)
    {
        MockSystemContract implementation = new MockSystemContract();
        vm.etch(SYSTEM_ADDRESS, address(implementation).code);

        vm.prank(owner);
        vm.chainId(REACTIVE_CHAIN_ID);
        rnModeRsc = new RebalanceTriggerRSC(
            owner, RVM_ID, CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, REACTIVE_CHAIN_ID
        );

        vm.etch(SYSTEM_ADDRESS, bytes(""));

        vm.prank(owner);
        vmCopy = new RebalanceTriggerRSC(
            owner, RVM_ID, CALLBACK_GAS_LIMIT, SIGNAL_TTL_SECONDS, REACTIVE_CHAIN_ID
        );

        vm.etch(SYSTEM_ADDRESS, address(implementation).code);
    }

    function _recordInitialControlLogs(RebalanceTriggerRSC rnModeRsc)
        internal
        returns (Vm.Log[] memory)
    {
        vm.recordLogs();
        vm.startPrank(owner);
        rnModeRsc.setReceiverApproved(DESTINATION_CHAIN_ID, CALLBACK_RECEIVER, true);
        rnModeRsc.setSupportedOriginChain(ORIGIN_CHAIN_ID, true);
        rnModeRsc.updatePoolConfig(
            1, _settings(500, 3, true, false, 3), _oracleBindings(), _sequencerBindings()
        );
        rnModeRsc.seedSequencerStatus(
            ORIGIN_CHAIN_ID, SEQUENCER_FEED, true, uint64(block.timestamp - 2 hours)
        );
        vm.stopPrank();

        return vm.getRecordedLogs();
    }

    function _applyControlLogs(RebalanceTriggerRSC vmCopy, Vm.Log[] memory entries) internal {
        for (uint256 ix = 0; ix < entries.length; ix++) {
            vmCopy.react(_logRecordWithChain(entries[ix], address(vmCopy), REACTIVE_CHAIN_ID));
        }
    }

    function _logRecord(Vm.Log memory entry, address controlEmitter)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return _logRecordWithChain(entry, controlEmitter, block.chainid);
    }

    function _logRecordWithChain(Vm.Log memory entry, address controlEmitter, uint256 chainId)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chain_id: chainId,
            _contract: controlEmitter,
            topic_0: entry.topics.length > 0 ? uint256(entry.topics[0]) : 0,
            topic_1: entry.topics.length > 1 ? uint256(entry.topics[1]) : 0,
            topic_2: entry.topics.length > 2 ? uint256(entry.topics[2]) : 0,
            topic_3: entry.topics.length > 3 ? uint256(entry.topics[3]) : 0,
            data: entry.data,
            block_number: block.number,
            op_code: 0,
            block_hash: block.number > 0 ? uint256(blockhash(block.number - 1)) : 0,
            tx_hash: 0,
            log_index: 0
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
}
