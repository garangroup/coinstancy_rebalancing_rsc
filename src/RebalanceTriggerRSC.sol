// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Ownable } from "openzeppelin-contracts/contracts/access/Ownable.sol";
import { AbstractReactive } from "reactive-lib/abstract-base/AbstractReactive.sol";
import { IReactive } from "reactive-lib/interfaces/IReactive.sol";
import { IRebalanceCallbackReceiver } from "./interfaces/IRebalanceCallbackReceiver.sol";

contract RebalanceTriggerRSC is Ownable, AbstractReactive {
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint16 public constant MIN_THRESHOLD_BPS = 100;
    uint16 public constant MAX_CALLBACKS_PER_DAY = 24;
    uint16 public constant MAX_PRICE_JUMP_BPS = 5_000;
    uint16 public constant MAX_ORACLES_PER_POOL = 16;
    uint16 public constant MAX_SEQUENCERS_PER_POOL = 8;
    uint64 public constant MIN_COOLDOWN_SECONDS = 1 hours;
    uint64 public constant MAX_ORACLE_SKEW_SECONDS = 1 days;
    uint64 public constant MAX_ORACLE_AGE_CEILING_SECONDS = 1 days;
    uint64 public constant SEQUENCER_GRACE_PERIOD_SECONDS = 1 hours;
    uint64 public constant MAX_SEQUENCER_SEED_AGE_SECONDS = 1 hours;
    uint128 public constant MAX_DAILY_CAP_USD = 100_000_000e6;
    uint8 public constant POOL_REMOVED_SIGNAL_CANCEL_REASON = 255;
    bytes32 private constant SIGNAL_EXPIRY_NOT_DUE_REASON = keccak256("signal_not_expired");
    uint256 public constant ANSWER_UPDATED_TOPIC_0 =
        uint256(keccak256("AnswerUpdated(int256,uint256,uint256)"));
    uint256 public constant POOL_CONFIG_PUBLISHED_TOPIC_0 = uint256(
        keccak256(
            "PoolConfigPublished(uint256,uint64,(uint256,address,uint128,uint64,uint64,uint64,uint64,uint16,uint16,bool,bool),(uint256,address,int256)[],(uint256,address)[])"
        )
    );
    uint256 public constant RECEIVER_APPROVED_TOPIC_0 =
        uint256(keccak256("ReceiverApproved(uint256,address,bool)"));
    uint256 public constant SUPPORTED_ORIGIN_CHAIN_SET_TOPIC_0 =
        uint256(keccak256("SupportedOriginChainSet(uint256,bool)"));
    uint256 public constant SEQUENCER_STATUS_SEEDED_TOPIC_0 =
        uint256(keccak256("SequencerStatusSeeded(uint256,address,bool,uint64,uint64)"));
    uint256 public constant POOL_PAUSED_TOPIC_0 = uint256(keccak256("PoolPaused(uint256)"));
    uint256 public constant POOL_RESUMED_TOPIC_0 = uint256(keccak256("PoolResumed(uint256)"));
    uint256 public constant POOL_REMOVED_TOPIC_0 = uint256(keccak256("PoolRemoved(uint256)"));
    uint256 public constant ALL_PAUSED_TOPIC_0 = uint256(keccak256("AllPaused()"));
    uint256 public constant ALL_RESUMED_TOPIC_0 = uint256(keccak256("AllResumed()"));
    uint256 public constant SIGNAL_OUTCOME_PUBLISHED_TOPIC_0 =
        uint256(keccak256("SignalOutcomePublished(uint256,uint256,uint8,uint8,uint64)"));
    uint256 public constant SIGNAL_EXPIRY_REQUESTED_TOPIC_0 =
        uint256(keccak256("SignalExpiryRequested(uint256,uint256,uint64)"));

    error InvalidReactiveVmId();
    error ReceiverNotApproved();
    error OriginChainNotSupported(uint256 originChainId);
    error ReactiveChainIdMismatch(uint256 expectedReactiveChainId, uint256 actualReactiveChainId);

    address public immutable rvmId;
    uint256 public immutable reactiveChainId;

    enum SignalStatus {
        None,
        Active,
        Confirmed,
        Cancelled,
        Expired
    }

    struct PoolSettings {
        uint256 destinationChainId;
        address callbackReceiver;
        /// @dev Backend execution cap carried in config; the RSC does not know rebalance notional.
        uint128 dailyCapUsd;
        uint64 configGeneration;
        uint64 cooldownSeconds;
        uint64 maxOracleSkewSeconds;
        uint64 maxOracleAgeSeconds;
        uint16 thresholdBps;
        uint16 maxCallbacksPerDay;
        bool enabled;
        bool paused;
    }

    struct PoolSettingsInput {
        uint256 destinationChainId;
        address callbackReceiver;
        /// @dev Backend execution cap carried in config; the RSC does not know rebalance notional.
        uint128 dailyCapUsd;
        uint64 configGeneration;
        uint64 cooldownSeconds;
        uint64 maxOracleSkewSeconds;
        uint64 maxOracleAgeSeconds;
        uint16 thresholdBps;
        uint16 maxCallbacksPerDay;
        bool enabled;
        bool paused;
    }

    struct OracleBinding {
        uint256 originChainId;
        address oracle;
        int256 confirmedReferencePrice;
    }

    struct SequencerBinding {
        uint256 originChainId;
        address feed;
    }

    struct PricePoint {
        int256 price;
        uint64 updatedAt;
    }

    struct SequencerState {
        bool isSeeded;
        bool isUp;
        uint64 startedAt;
        uint64 seededAt;
    }

    struct ActiveSignal {
        uint256 signalNonce;
        uint256 originChainId;
        uint64 configGeneration;
        uint64 createdAt;
        uint64 expiresAt;
        SignalStatus status;
    }

    struct SubscriptionDefinition {
        uint256 chainId;
        address contractAddress;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    error InvalidPool(uint256 poolId);
    error InvalidConfig(string reason);
    error LengthMismatch();
    error DuplicateBinding();
    error MissingSequencer(uint256 originChainId);
    error ActiveSignalPresent(uint256 poolId, uint256 signalNonce);
    error SignalNotExpired(uint256 poolId, uint256 signalNonce, uint64 expiresAt);
    error InvalidSequencerSeed(uint64 startedAt, uint64 currentTimestamp);

    event PoolConfigUpdated(
        uint256 indexed poolId, uint64 indexed configGeneration, bool enabled, bool paused
    );
    event PoolConfigPublished(
        uint256 indexed poolId,
        uint64 indexed configGeneration,
        PoolSettingsInput settings,
        OracleBinding[] oracleBindings,
        SequencerBinding[] sequencerBindings
    );
    event PoolRemoved(uint256 indexed poolId);
    event PoolPaused(uint256 indexed poolId);
    event PoolResumed(uint256 indexed poolId);
    event AllPaused();
    event AllResumed();
    event SequencerStatusSeeded(
        uint256 indexed originChainId,
        address indexed feed,
        bool isUp,
        uint64 startedAt,
        uint64 seededAt
    );
    event SequencerStatusUpdated(
        uint256 indexed originChainId,
        address indexed feed,
        bool isUp,
        uint64 startedAt,
        uint64 seededAt
    );
    event OraclePriceUpdated(
        uint256 indexed originChainId, address indexed oracle, int256 price, uint64 updatedAt
    );
    event OraclePriceIgnored(
        uint256 indexed originChainId,
        address indexed oracle,
        int256 price,
        uint64 updatedAt,
        bytes32 indexed reason
    );
    event SignalActivated(
        uint256 indexed poolId,
        uint256 indexed signalNonce,
        uint256 indexed originChainId,
        uint64 configGeneration,
        uint64 expiresAt
    );
    event SignalConfirmed(uint256 indexed poolId, uint256 indexed signalNonce, uint64 confirmedAt);
    event SignalCancelled(
        uint256 indexed poolId, uint256 indexed signalNonce, uint8 reasonCode, uint64 cancelledAt
    );
    event SignalExpired(uint256 indexed poolId, uint256 indexed signalNonce, uint64 expiredAt);
    event SignalExpiryIgnored(
        uint256 indexed poolId,
        uint256 indexed signalNonce,
        uint64 requestedAt,
        bytes32 indexed reason
    );
    event SignalOutcomePublished(
        uint256 indexed poolId,
        uint256 indexed signalNonce,
        uint8 outcomeCode,
        uint8 reasonCode,
        uint64 occurredAt
    );
    event SignalExpiryRequested(
        uint256 indexed poolId, uint256 indexed signalNonce, uint64 requestedAt
    );
    event ControlLogIgnored(
        uint256 indexed chainId, address indexed emitter, uint256 indexed topic0, bytes32 reason
    );
    event ReceiverApproved(
        uint256 indexed destinationChainId, address indexed receiver, bool approved
    );
    event SupportedOriginChainSet(uint256 indexed originChainId, bool supported);

    uint64 public immutable callbackGasLimit;
    uint64 public immutable signalTtlSeconds;

    bool public globalPaused;

    uint256[] private knownPoolIds;

    mapping(uint256 => bool) public poolExists;
    mapping(uint256 => uint256) private poolIndexPlusOne;
    mapping(uint256 => PoolSettings) private poolSettings;
    mapping(uint256 => OracleBinding[]) private poolOracleBindings;
    mapping(uint256 => SequencerBinding[]) private poolSequencerBindings;
    mapping(uint256 => ActiveSignal) public activeSignals;
    mapping(uint256 => uint256) public nextSignalNonce;
    mapping(uint256 => uint64) public lastConfirmedAt;
    mapping(uint256 => uint64) public lastCooldownAt;
    mapping(uint256 => uint256) public lastConfirmedNonce;
    mapping(uint256 => uint256) public dailyCallbackCount;
    mapping(uint256 => uint64) public dailyCallbackCountResetAt;
    mapping(uint256 => mapping(uint256 => SignalStatus)) public signalStatuses;
    mapping(uint256 => mapping(bytes32 => int256)) private confirmedReferencePrices;

    mapping(bytes32 => PricePoint) public latestPrices;
    mapping(bytes32 => SequencerState) public sequencerStates;

    mapping(uint256 => mapping(address => bool)) public approvedReceivers;
    mapping(uint256 => bool) public supportedOriginChains;

    mapping(bytes32 => uint256) private configuredOracleUsage;
    mapping(bytes32 => uint256[]) private oraclePoolIds;
    mapping(bytes32 => mapping(uint256 => bool)) private oraclePoolKnown;
    mapping(bytes32 => uint256) private configuredSequencerUsage;
    mapping(bytes32 => uint256) private subscriptionRefCount;
    mapping(bytes32 => SubscriptionDefinition) private subscriptionDefinitions;
    mapping(bytes32 => bool) private subscriptionKnown;
    bytes32[] private subscriptionKeys;

    constructor(
        address initialOwner,
        address rvmId_,
        uint64 callbackGasLimit_,
        uint64 signalTtlSeconds_,
        uint256 reactiveChainId_
    ) payable Ownable(initialOwner) {
        if (rvmId_ == address(0)) {
            revert InvalidReactiveVmId();
        }

        if (callbackGasLimit_ == 0) {
            revert InvalidConfig("callback gas limit");
        }

        if (signalTtlSeconds_ == 0) {
            revert InvalidConfig("signal ttl");
        }

        if (reactiveChainId_ == 0) {
            revert InvalidConfig("reactive chain id");
        }

        rvmId = rvmId_;
        callbackGasLimit = callbackGasLimit_;
        signalTtlSeconds = signalTtlSeconds_;
        reactiveChainId = reactiveChainId_;

        if (!vm) {
            if (reactiveChainId_ != block.chainid) {
                revert ReactiveChainIdMismatch(reactiveChainId_, block.chainid);
            }

            _subscribeControlLogs();
        }
    }

    function updatePoolConfig(
        uint256 poolId,
        PoolSettingsInput calldata settingsInput,
        OracleBinding[] calldata oracleBindings,
        SequencerBinding[] calldata sequencerBindings
    ) external onlyOwner {
        _applyPoolConfig(poolId, settingsInput, oracleBindings, sequencerBindings, true);

        emit PoolConfigUpdated(
            poolId, settingsInput.configGeneration, settingsInput.enabled, settingsInput.paused
        );
        emit PoolConfigPublished(
            poolId, settingsInput.configGeneration, settingsInput, oracleBindings, sequencerBindings
        );
    }

    function removePool(uint256 poolId) external onlyOwner {
        if (!poolExists[poolId]) {
            revert InvalidPool(poolId);
        }

        ActiveSignal memory activeSignal = activeSignals[poolId];
        if (activeSignal.status == SignalStatus.Active) {
            revert ActiveSignalPresent(poolId, activeSignal.signalNonce);
        }

        if (_isPoolSubscriptionActive(poolId)) {
            _releasePoolSubscriptions(poolId);
        }

        _removeConfiguredBindings(poolId);

        delete activeSignals[poolId];
        delete poolSettings[poolId];
        _removeKnownPoolId(poolId);

        emit PoolRemoved(poolId);
    }

    function seedSequencerStatus(uint256 originChainId, address feed, bool isUp, uint64 startedAt)
        external
        onlyOwner
    {
        if (originChainId == 0 || feed == address(0)) {
            revert InvalidConfig("sequencer seed");
        }

        uint64 currentTimestamp = uint64(block.timestamp);
        if (startedAt == 0 || startedAt > currentTimestamp) {
            revert InvalidSequencerSeed(startedAt, currentTimestamp);
        }

        bytes32 sequencerKey = _oracleKey(originChainId, feed);
        sequencerStates[sequencerKey] = SequencerState({
            isSeeded: true, isUp: isUp, startedAt: startedAt, seededAt: currentTimestamp
        });

        emit SequencerStatusSeeded(originChainId, feed, isUp, startedAt, currentTimestamp);
    }

    function setReceiverApproved(uint256 destinationChainId, address receiver, bool approved)
        external
        onlyOwner
    {
        if (destinationChainId == 0 || receiver == address(0)) {
            revert InvalidConfig("approve receiver");
        }

        approvedReceivers[destinationChainId][receiver] = approved;

        emit ReceiverApproved(destinationChainId, receiver, approved);
    }

    function setSupportedOriginChain(uint256 originChainId, bool supported) external onlyOwner {
        if (originChainId == 0) {
            revert InvalidConfig("origin chain id");
        }

        supportedOriginChains[originChainId] = supported;

        emit SupportedOriginChainSet(originChainId, supported);
    }

    function pausePool(uint256 poolId) external onlyOwner {
        if (!poolExists[poolId]) {
            revert InvalidPool(poolId);
        }

        PoolSettings storage settings = poolSettings[poolId];
        if (settings.paused) {
            return;
        }

        if (_isPoolSubscriptionActive(poolId)) {
            _releasePoolSubscriptions(poolId);
        }

        settings.paused = true;

        emit PoolPaused(poolId);
    }

    function resumePool(uint256 poolId) external onlyOwner {
        if (!poolExists[poolId]) {
            revert InvalidPool(poolId);
        }

        PoolSettings storage settings = poolSettings[poolId];
        if (!settings.paused) {
            return;
        }

        settings.paused = false;

        if (_isPoolSubscriptionActive(poolId)) {
            _retainPoolSubscriptions(poolId);
        }

        emit PoolResumed(poolId);
    }

    function pauseAll() external onlyOwner {
        if (globalPaused) {
            return;
        }

        globalPaused = true;

        emit AllPaused();
    }

    function resumeAll() external onlyOwner {
        if (!globalPaused) {
            return;
        }

        globalPaused = false;

        emit AllResumed();
    }

    function confirmSignal(uint256 poolId, uint256 signalNonce) external onlyOwner {
        emit SignalOutcomePublished(
            poolId, signalNonce, uint8(SignalStatus.Confirmed), 0, uint64(block.timestamp)
        );
    }

    function cancelSignal(uint256 poolId, uint256 signalNonce, uint8 reasonCode)
        external
        onlyOwner
    {
        emit SignalOutcomePublished(
            poolId, signalNonce, uint8(SignalStatus.Cancelled), reasonCode, uint64(block.timestamp)
        );
    }

    function expireSignal(uint256 poolId, uint256 signalNonce) external {
        emit SignalExpiryRequested(poolId, signalNonce, uint64(block.timestamp));
    }

    function publishSignalOutcome(
        uint256 poolId,
        uint256 signalNonce,
        uint8 outcomeCode,
        uint8 reasonCode,
        uint64 occurredAt
    ) external onlyOwner {
        if (
            outcomeCode != uint8(SignalStatus.Confirmed)
                && outcomeCode != uint8(SignalStatus.Cancelled)
                && outcomeCode != uint8(SignalStatus.Expired)
        ) {
            revert InvalidConfig("signal outcome");
        }

        if (occurredAt == 0 || occurredAt > block.timestamp) {
            revert InvalidConfig("occurred at");
        }

        emit SignalOutcomePublished(poolId, signalNonce, outcomeCode, reasonCode, occurredAt);
    }

    function react(IReactive.LogRecord calldata log) external vmOnly {
        if (_handleControlLog(log)) {
            return;
        }

        if (globalPaused || log.topic_0 != ANSWER_UPDATED_TOPIC_0) {
            return;
        }

        bytes32 bindingKey = _oracleKey(log.chain_id, log._contract);
        if (configuredOracleUsage[bindingKey] > 0) {
            _handleOracleUpdate(log, bindingKey);
            return;
        }

        if (configuredSequencerUsage[bindingKey] > 0) {
            _handleSequencerUpdate(log, bindingKey);
        }
    }

    function isVmMode() external view returns (bool) {
        return vm;
    }

    function getPoolConfig(uint256 poolId) external view returns (PoolSettings memory) {
        if (!poolExists[poolId]) {
            revert InvalidPool(poolId);
        }

        return poolSettings[poolId];
    }

    function getPoolOracles(uint256 poolId) external view returns (OracleBinding[] memory) {
        if (!poolExists[poolId]) {
            revert InvalidPool(poolId);
        }

        return poolOracleBindings[poolId];
    }

    function getPoolSequencers(uint256 poolId) external view returns (SequencerBinding[] memory) {
        if (!poolExists[poolId]) {
            revert InvalidPool(poolId);
        }

        return poolSequencerBindings[poolId];
    }

    function getConfirmedReferencePrices(uint256 poolId)
        external
        view
        returns (int256[] memory referencePrices)
    {
        if (!poolExists[poolId]) {
            revert InvalidPool(poolId);
        }

        OracleBinding[] storage oracleBindings = poolOracleBindings[poolId];
        uint256 oracleCount = oracleBindings.length;
        referencePrices = new int256[](oracleCount);

        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding storage binding = oracleBindings[ix];
            referencePrices[ix] =
                confirmedReferencePrices[poolId][_oracleKey(binding.originChainId, binding.oracle)];
        }
    }

    function getKnownPoolIds() external view returns (uint256[] memory) {
        return knownPoolIds;
    }

    function getOraclePoolIds(uint256 originChainId, address oracle)
        external
        view
        returns (uint256[] memory)
    {
        return oraclePoolIds[_oracleKey(originChainId, oracle)];
    }

    function getSubscriptionRefCount(uint256 chainId, address contractAddress)
        external
        view
        returns (uint256)
    {
        return subscriptionRefCount[
            _subscriptionKey(
                chainId,
                contractAddress,
                ANSWER_UPDATED_TOPIC_0,
                REACTIVE_IGNORE,
                REACTIVE_IGNORE,
                REACTIVE_IGNORE
            )
        ];
    }

    function _handleOracleUpdate(IReactive.LogRecord calldata log, bytes32 oracleKeyValue)
        internal
    {
        int256 nextPrice = int256(log.topic_1);
        uint64 updatedAt = uint64(abi.decode(log.data, (uint256)));

        if (nextPrice <= 0) {
            emit OraclePriceIgnored(
                log.chain_id, log._contract, nextPrice, updatedAt, keccak256("non_positive_price")
            );
            return;
        }

        PricePoint memory currentPrice = latestPrices[oracleKeyValue];
        if (
            updatedAt == 0 || updatedAt > block.timestamp
                || (currentPrice.updatedAt != 0 && updatedAt < currentPrice.updatedAt)
        ) {
            emit OraclePriceIgnored(
                log.chain_id, log._contract, nextPrice, updatedAt, keccak256("invalid_updated_at")
            );
            return;
        }

        if (
            currentPrice.updatedAt != 0
                && _deviationBps(nextPrice, currentPrice.price) > MAX_PRICE_JUMP_BPS
        ) {
            emit OraclePriceIgnored(
                log.chain_id, log._contract, nextPrice, updatedAt, keccak256("price_jump_cap")
            );
            return;
        }

        latestPrices[oracleKeyValue] = PricePoint({ price: nextPrice, updatedAt: updatedAt });

        emit OraclePriceUpdated(log.chain_id, log._contract, nextPrice, updatedAt);

        uint256[] storage poolIds = oraclePoolIds[oracleKeyValue];
        uint256 poolCount = poolIds.length;
        for (uint256 ix = 0; ix < poolCount; ix++) {
            uint256 poolId = poolIds[ix];
            if (!poolExists[poolId] || !_isPoolSignalable(poolId)) {
                continue;
            }

            if (!_poolUsesOracle(poolId, oracleKeyValue)) {
                continue;
            }

            if (_currentCallbackCount(poolId) >= poolSettings[poolId].maxCallbacksPerDay) {
                continue;
            }

            _evaluatePool(poolId, log.chain_id);
        }
    }

    function _handleSequencerUpdate(IReactive.LogRecord calldata log, bytes32 sequencerKey)
        internal
    {
        int256 answer = int256(log.topic_1);
        uint64 updatedAt = uint64(abi.decode(log.data, (uint256)));
        SequencerState storage state = sequencerStates[sequencerKey];
        if (!state.isSeeded) {
            return;
        }

        if (configuredSequencerUsage[sequencerKey] == 0) {
            return;
        }

        if (answer != 0 && answer != 1) {
            return;
        }

        if (updatedAt == 0 || updatedAt > block.timestamp || updatedAt <= state.startedAt) {
            return;
        }

        state.isUp = answer == 0;
        state.startedAt = updatedAt;
        state.seededAt = uint64(block.timestamp);

        emit SequencerStatusUpdated(
            log.chain_id, log._contract, state.isUp, state.startedAt, state.seededAt
        );
    }

    function _evaluatePool(uint256 poolId, uint256 originChainId) internal {
        PoolSettings storage settings = poolSettings[poolId];
        if (!_hasHealthySequencers(poolId)) {
            return;
        }

        OracleBinding[] storage oracleBindings = poolOracleBindings[poolId];
        uint256 oracleCount = oracleBindings.length;
        uint256 maxDeviationBps;
        uint64 minUpdatedAt = type(uint64).max;
        uint64 maxUpdatedAt;

        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding storage binding = oracleBindings[ix];
            bytes32 oracleKeyValue = _oracleKey(binding.originChainId, binding.oracle);
            PricePoint memory latestPrice = latestPrices[oracleKeyValue];
            if (latestPrice.price <= 0 || latestPrice.updatedAt == 0) {
                return;
            }

            if (block.timestamp > latestPrice.updatedAt + settings.maxOracleAgeSeconds) {
                return;
            }

            int256 referencePrice = confirmedReferencePrices[poolId][oracleKeyValue];
            if (referencePrice <= 0) {
                return;
            }

            uint256 deviationBps = _deviationBps(latestPrice.price, referencePrice);
            if (deviationBps > maxDeviationBps) {
                maxDeviationBps = deviationBps;
            }

            if (latestPrice.updatedAt < minUpdatedAt) {
                minUpdatedAt = latestPrice.updatedAt;
            }

            if (latestPrice.updatedAt > maxUpdatedAt) {
                maxUpdatedAt = latestPrice.updatedAt;
            }
        }

        if (maxUpdatedAt - minUpdatedAt > settings.maxOracleSkewSeconds) {
            return;
        }

        if (maxDeviationBps < settings.thresholdBps) {
            return;
        }

        _activateSignal(poolId, originChainId);
    }

    function _activateSignal(uint256 poolId, uint256 originChainId) internal {
        uint64 createdAt = uint64(block.timestamp);
        uint64 expiresAt = createdAt + signalTtlSeconds;
        uint256 signalNonce = nextSignalNonce[poolId] + 1;
        nextSignalNonce[poolId] = signalNonce;

        PoolSettings storage settings = poolSettings[poolId];
        activeSignals[poolId] = ActiveSignal({
            signalNonce: signalNonce,
            originChainId: originChainId,
            configGeneration: settings.configGeneration,
            createdAt: createdAt,
            expiresAt: expiresAt,
            status: SignalStatus.Active
        });

        _incrementDailyCallbackCount(poolId, createdAt);

        bytes memory payload = abi.encodeCall(
            IRebalanceCallbackReceiver.onRebalanceRequested,
            (address(0), poolId, originChainId, signalNonce, settings.configGeneration, expiresAt)
        );

        emit SignalActivated(
            poolId, signalNonce, originChainId, settings.configGeneration, expiresAt
        );

        emit Callback(
            settings.destinationChainId, settings.callbackReceiver, callbackGasLimit, payload
        );
    }

    function _handleControlLog(IReactive.LogRecord calldata log) internal returns (bool) {
        if (!_isControlTopic(log.topic_0)) {
            return false;
        }

        if (log.chain_id != reactiveChainId || log._contract != address(this)) {
            emit ControlLogIgnored(
                log.chain_id,
                log._contract,
                log.topic_0,
                log.chain_id != reactiveChainId
                    ? keccak256("wrong_chain")
                    : keccak256("wrong_emitter")
            );

            return true;
        }

        if (log.topic_0 == POOL_CONFIG_PUBLISHED_TOPIC_0) {
            _handlePoolConfigPublished(log);

            return true;
        }

        if (log.topic_0 == RECEIVER_APPROVED_TOPIC_0) {
            (bool approved) = abi.decode(log.data, (bool));
            approvedReceivers[log.topic_1][address(uint160(log.topic_2))] = approved;

            return true;
        }

        if (log.topic_0 == SUPPORTED_ORIGIN_CHAIN_SET_TOPIC_0) {
            (bool supported) = abi.decode(log.data, (bool));
            supportedOriginChains[log.topic_1] = supported;

            return true;
        }

        if (log.topic_0 == SEQUENCER_STATUS_SEEDED_TOPIC_0) {
            (bool isUp, uint64 startedAt, uint64 seededAt) =
                abi.decode(log.data, (bool, uint64, uint64));
            sequencerStates[_oracleKey(log.topic_1, address(uint160(log.topic_2)))] = SequencerState({
                isSeeded: true, isUp: isUp, startedAt: startedAt, seededAt: seededAt
            });

            return true;
        }

        if (log.topic_0 == POOL_PAUSED_TOPIC_0) {
            if (poolExists[log.topic_1]) {
                poolSettings[log.topic_1].paused = true;
            }

            return true;
        }

        if (log.topic_0 == POOL_RESUMED_TOPIC_0) {
            if (poolExists[log.topic_1]) {
                poolSettings[log.topic_1].paused = false;
            }

            return true;
        }

        if (log.topic_0 == POOL_REMOVED_TOPIC_0) {
            if (poolExists[log.topic_1]) {
                _cancelActiveSignalForPoolRemoval(log.topic_1);
                _removeConfiguredBindings(log.topic_1);
                delete activeSignals[log.topic_1];
                delete poolSettings[log.topic_1];
                _removeKnownPoolId(log.topic_1);
            }

            return true;
        }

        if (log.topic_0 == ALL_PAUSED_TOPIC_0) {
            globalPaused = true;

            return true;
        }

        if (log.topic_0 == ALL_RESUMED_TOPIC_0) {
            globalPaused = false;

            return true;
        }

        if (log.topic_0 == SIGNAL_OUTCOME_PUBLISHED_TOPIC_0) {
            _handleSignalOutcomePublished(log);

            return true;
        }

        if (log.topic_0 == SIGNAL_EXPIRY_REQUESTED_TOPIC_0) {
            _handleSignalExpiryRequested(log);

            return true;
        }

        return false;
    }

    function _isControlTopic(uint256 topic0) internal pure returns (bool) {
        return topic0 == POOL_CONFIG_PUBLISHED_TOPIC_0 || topic0 == RECEIVER_APPROVED_TOPIC_0
            || topic0 == SUPPORTED_ORIGIN_CHAIN_SET_TOPIC_0
            || topic0 == SEQUENCER_STATUS_SEEDED_TOPIC_0 || topic0 == POOL_PAUSED_TOPIC_0
            || topic0 == POOL_RESUMED_TOPIC_0 || topic0 == POOL_REMOVED_TOPIC_0
            || topic0 == ALL_PAUSED_TOPIC_0 || topic0 == ALL_RESUMED_TOPIC_0
            || topic0 == SIGNAL_OUTCOME_PUBLISHED_TOPIC_0
            || topic0 == SIGNAL_EXPIRY_REQUESTED_TOPIC_0;
    }

    function _handlePoolConfigPublished(IReactive.LogRecord calldata log) internal {
        (
            PoolSettingsInput memory settingsInput,
            OracleBinding[] memory oracleBindings,
            SequencerBinding[] memory sequencerBindings
        ) = abi.decode(log.data, (PoolSettingsInput, OracleBinding[], SequencerBinding[]));

        if (settingsInput.configGeneration != uint64(log.topic_2)) {
            revert InvalidConfig("control generation");
        }

        _applyPoolConfig(log.topic_1, settingsInput, oracleBindings, sequencerBindings, false);
    }

    function _handleSignalOutcomePublished(IReactive.LogRecord calldata log) internal {
        (uint8 outcomeCode, uint8 reasonCode, uint64 occurredAt) =
            abi.decode(log.data, (uint8, uint8, uint64));

        uint64 currentTimestamp = uint64(block.timestamp);
        if (occurredAt < currentTimestamp) {
            occurredAt = currentTimestamp;
        }

        if (outcomeCode == uint8(SignalStatus.Confirmed)) {
            _confirmSignal(log.topic_1, log.topic_2, occurredAt, false);

            return;
        }

        if (outcomeCode == uint8(SignalStatus.Cancelled)) {
            _cancelSignal(log.topic_1, log.topic_2, reasonCode, occurredAt, false);

            return;
        }

        if (outcomeCode == uint8(SignalStatus.Expired)) {
            _expireSignal(log.topic_1, log.topic_2, occurredAt, true, false);
        }
    }

    function _handleSignalExpiryRequested(IReactive.LogRecord calldata log) internal {
        (uint64 requestedAt) = abi.decode(log.data, (uint64));
        _expireSignal(log.topic_1, log.topic_2, requestedAt, true, false);
    }

    function _applyPoolConfig(
        uint256 poolId,
        PoolSettingsInput memory settingsInput,
        OracleBinding[] memory oracleBindings,
        SequencerBinding[] memory sequencerBindings,
        bool manageSubscriptions
    ) internal {
        ActiveSignal memory activeSignal = activeSignals[poolId];
        if (activeSignal.status == SignalStatus.Active) {
            revert ActiveSignalPresent(poolId, activeSignal.signalNonce);
        }

        _validatePoolSettings(settingsInput, oracleBindings, sequencerBindings, poolId);

        if (manageSubscriptions && _isPoolSubscriptionActive(poolId)) {
            _releasePoolSubscriptions(poolId);
        }

        _removeConfiguredBindings(poolId);

        if (!poolExists[poolId]) {
            poolExists[poolId] = true;
            poolIndexPlusOne[poolId] = knownPoolIds.length + 1;
            knownPoolIds.push(poolId);
        }

        PoolSettings storage storedSettings = poolSettings[poolId];
        storedSettings.destinationChainId = settingsInput.destinationChainId;
        storedSettings.callbackReceiver = settingsInput.callbackReceiver;
        storedSettings.dailyCapUsd = settingsInput.dailyCapUsd;
        storedSettings.configGeneration = settingsInput.configGeneration;
        storedSettings.cooldownSeconds = settingsInput.cooldownSeconds;
        storedSettings.maxOracleSkewSeconds = settingsInput.maxOracleSkewSeconds;
        storedSettings.maxOracleAgeSeconds = settingsInput.maxOracleAgeSeconds;
        storedSettings.thresholdBps = settingsInput.thresholdBps;
        storedSettings.maxCallbacksPerDay = settingsInput.maxCallbacksPerDay;
        storedSettings.enabled = settingsInput.enabled;
        storedSettings.paused = settingsInput.paused;

        _storeConfiguredBindings(poolId, oracleBindings, sequencerBindings);

        if (manageSubscriptions && _isPoolSubscriptionActive(poolId)) {
            _retainPoolSubscriptions(poolId);
        }
    }

    function _confirmSignal(
        uint256 poolId,
        uint256 signalNonce,
        uint64 occurredAt,
        bool emitControlEvent
    ) internal {
        SignalStatus signalStatus = signalStatuses[poolId][signalNonce];
        if (signalStatus != SignalStatus.None) {
            return;
        }

        ActiveSignal memory activeSignal = activeSignals[poolId];
        if (activeSignal.status != SignalStatus.Active || activeSignal.signalNonce != signalNonce) {
            return;
        }

        _assertLatestPricesSafeForBaseline(poolId);

        OracleBinding[] storage oracleBindings = poolOracleBindings[poolId];
        uint256 oracleCount = oracleBindings.length;
        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding storage binding = oracleBindings[ix];
            bytes32 oracleKey = _oracleKey(binding.originChainId, binding.oracle);
            confirmedReferencePrices[poolId][oracleKey] = latestPrices[oracleKey].price;
        }

        lastConfirmedAt[poolId] = occurredAt;
        lastCooldownAt[poolId] = occurredAt;
        lastConfirmedNonce[poolId] = signalNonce;
        signalStatuses[poolId][signalNonce] = SignalStatus.Confirmed;

        delete activeSignals[poolId];

        emit SignalConfirmed(poolId, signalNonce, occurredAt);

        if (emitControlEvent) {
            emit SignalOutcomePublished(
                poolId, signalNonce, uint8(SignalStatus.Confirmed), 0, occurredAt
            );
        }
    }

    function _cancelSignal(
        uint256 poolId,
        uint256 signalNonce,
        uint8 reasonCode,
        uint64 occurredAt,
        bool emitControlEvent
    ) internal {
        SignalStatus signalStatus = signalStatuses[poolId][signalNonce];
        if (signalStatus != SignalStatus.None) {
            return;
        }

        ActiveSignal memory activeSignal = activeSignals[poolId];
        if (activeSignal.status != SignalStatus.Active || activeSignal.signalNonce != signalNonce) {
            return;
        }

        lastCooldownAt[poolId] = occurredAt;
        signalStatuses[poolId][signalNonce] = SignalStatus.Cancelled;

        delete activeSignals[poolId];

        emit SignalCancelled(poolId, signalNonce, reasonCode, occurredAt);

        if (emitControlEvent) {
            emit SignalOutcomePublished(
                poolId, signalNonce, uint8(SignalStatus.Cancelled), reasonCode, occurredAt
            );
        }
    }

    function _cancelActiveSignalForPoolRemoval(uint256 poolId) internal {
        ActiveSignal memory activeSignal = activeSignals[poolId];
        if (activeSignal.status != SignalStatus.Active) {
            return;
        }

        if (signalStatuses[poolId][activeSignal.signalNonce] != SignalStatus.None) {
            return;
        }

        uint64 occurredAt = uint64(block.timestamp);
        signalStatuses[poolId][activeSignal.signalNonce] = SignalStatus.Cancelled;
        delete activeSignals[poolId];

        emit SignalCancelled(
            poolId, activeSignal.signalNonce, POOL_REMOVED_SIGNAL_CANCEL_REASON, occurredAt
        );
    }

    function _expireSignal(
        uint256 poolId,
        uint256 signalNonce,
        uint64 occurredAt,
        bool enforceExpiry,
        bool emitControlEvent
    ) internal {
        SignalStatus signalStatus = signalStatuses[poolId][signalNonce];
        if (signalStatus != SignalStatus.None) {
            return;
        }

        ActiveSignal memory activeSignal = activeSignals[poolId];
        if (activeSignal.status != SignalStatus.Active || activeSignal.signalNonce != signalNonce) {
            return;
        }

        if (enforceExpiry && occurredAt < activeSignal.expiresAt) {
            emit SignalExpiryIgnored(poolId, signalNonce, occurredAt, SIGNAL_EXPIRY_NOT_DUE_REASON);

            return;
        }

        lastCooldownAt[poolId] = occurredAt;
        signalStatuses[poolId][signalNonce] = SignalStatus.Expired;

        delete activeSignals[poolId];

        emit SignalExpired(poolId, signalNonce, occurredAt);

        if (emitControlEvent) {
            emit SignalOutcomePublished(
                poolId, signalNonce, uint8(SignalStatus.Expired), 0, occurredAt
            );
        }
    }

    function _assertLatestPricesSafeForBaseline(uint256 poolId) internal view {
        PoolSettings storage settings = poolSettings[poolId];
        OracleBinding[] storage oracleBindings = poolOracleBindings[poolId];
        uint256 oracleCount = oracleBindings.length;
        uint64 minUpdatedAt = type(uint64).max;
        uint64 maxUpdatedAt;

        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding storage binding = oracleBindings[ix];
            PricePoint memory latestPrice =
                latestPrices[_oracleKey(binding.originChainId, binding.oracle)];
            if (latestPrice.price <= 0 || latestPrice.updatedAt == 0) {
                revert InvalidConfig("missing latest oracle price");
            }

            if (block.timestamp > latestPrice.updatedAt + settings.maxOracleAgeSeconds) {
                revert InvalidConfig("stale latest oracle price");
            }

            if (latestPrice.updatedAt < minUpdatedAt) {
                minUpdatedAt = latestPrice.updatedAt;
            }

            if (latestPrice.updatedAt > maxUpdatedAt) {
                maxUpdatedAt = latestPrice.updatedAt;
            }
        }

        if (maxUpdatedAt - minUpdatedAt > settings.maxOracleSkewSeconds) {
            revert InvalidConfig("skewed latest oracle prices");
        }
    }

    function _validatePoolSettings(
        PoolSettingsInput memory settingsInput,
        OracleBinding[] memory oracleBindings,
        SequencerBinding[] memory sequencerBindings,
        uint256 poolId
    ) internal view {
        if (settingsInput.configGeneration == 0) {
            revert InvalidConfig("config generation");
        }

        if (oracleBindings.length == 0 || sequencerBindings.length == 0) {
            revert LengthMismatch();
        }

        if (oracleBindings.length > MAX_ORACLES_PER_POOL) {
            revert InvalidConfig("oracle count");
        }

        if (sequencerBindings.length > MAX_SEQUENCERS_PER_POOL) {
            revert InvalidConfig("sequencer count");
        }

        if (settingsInput.destinationChainId == 0 || settingsInput.callbackReceiver == address(0)) {
            revert InvalidConfig("destination");
        }

        if (!approvedReceivers[settingsInput.destinationChainId][settingsInput.callbackReceiver]) {
            revert ReceiverNotApproved();
        }

        if (
            poolExists[poolId]
                && settingsInput.configGeneration <= poolSettings[poolId].configGeneration
        ) {
            revert InvalidConfig("config generation");
        }

        if (
            settingsInput.thresholdBps < MIN_THRESHOLD_BPS
                || settingsInput.thresholdBps > BPS_DENOMINATOR
        ) {
            revert InvalidConfig("threshold");
        }

        if (settingsInput.cooldownSeconds < MIN_COOLDOWN_SECONDS) {
            revert InvalidConfig("cooldown");
        }

        if (
            settingsInput.maxCallbacksPerDay == 0
                || settingsInput.maxCallbacksPerDay > MAX_CALLBACKS_PER_DAY
        ) {
            revert InvalidConfig("max callbacks");
        }

        if (
            settingsInput.maxOracleSkewSeconds == 0
                || settingsInput.maxOracleSkewSeconds > MAX_ORACLE_SKEW_SECONDS
        ) {
            revert InvalidConfig("oracle skew");
        }

        if (
            settingsInput.maxOracleAgeSeconds == 0
                || settingsInput.maxOracleAgeSeconds > MAX_ORACLE_AGE_CEILING_SECONDS
        ) {
            revert InvalidConfig("oracle age");
        }

        if (settingsInput.dailyCapUsd == 0 || settingsInput.dailyCapUsd > MAX_DAILY_CAP_USD) {
            revert InvalidConfig("daily cap");
        }

        uint256 oracleCount = oracleBindings.length;
        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding memory binding = oracleBindings[ix];
            if (binding.originChainId == 0 || binding.oracle == address(0)) {
                revert InvalidConfig("oracle binding");
            }

            if (!supportedOriginChains[binding.originChainId]) {
                revert OriginChainNotSupported(binding.originChainId);
            }

            if (binding.confirmedReferencePrice <= 0) {
                revert InvalidConfig("reference price");
            }

            for (uint256 jx = ix + 1; jx < oracleCount; jx++) {
                OracleBinding memory comparison = oracleBindings[jx];
                if (
                    binding.originChainId == comparison.originChainId
                        && binding.oracle == comparison.oracle
                ) {
                    revert DuplicateBinding();
                }
            }

            if (!_hasSequencerForChain(binding.originChainId, sequencerBindings)) {
                revert MissingSequencer(binding.originChainId);
            }
        }

        uint256 sequencerCount = sequencerBindings.length;
        for (uint256 ix = 0; ix < sequencerCount; ix++) {
            SequencerBinding memory binding = sequencerBindings[ix];
            if (binding.originChainId == 0 || binding.feed == address(0)) {
                revert InvalidConfig("sequencer binding");
            }

            if (!supportedOriginChains[binding.originChainId]) {
                revert OriginChainNotSupported(binding.originChainId);
            }

            for (uint256 jx = ix + 1; jx < sequencerCount; jx++) {
                SequencerBinding memory comparison = sequencerBindings[jx];
                if (
                    binding.originChainId == comparison.originChainId
                        && binding.feed == comparison.feed
                ) {
                    revert DuplicateBinding();
                }
            }
        }
    }

    function _hasSequencerForChain(
        uint256 originChainId,
        SequencerBinding[] memory sequencerBindings
    ) internal pure returns (bool) {
        uint256 sequencerCount = sequencerBindings.length;
        for (uint256 ix = 0; ix < sequencerCount; ix++) {
            if (sequencerBindings[ix].originChainId == originChainId) {
                return true;
            }
        }

        return false;
    }

    function _storeConfiguredBindings(
        uint256 poolId,
        OracleBinding[] memory oracleBindings,
        SequencerBinding[] memory sequencerBindings
    ) internal {
        uint256 oracleCount = oracleBindings.length;
        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding memory binding = oracleBindings[ix];
            poolOracleBindings[poolId].push(binding);
            bytes32 oracleKeyValue = _oracleKey(binding.originChainId, binding.oracle);
            configuredOracleUsage[oracleKeyValue]++;
            if (!oraclePoolKnown[oracleKeyValue][poolId]) {
                oraclePoolKnown[oracleKeyValue][poolId] = true;
                oraclePoolIds[oracleKeyValue].push(poolId);
            }
            confirmedReferencePrices[poolId][oracleKeyValue] = binding.confirmedReferencePrice;
        }

        uint256 sequencerCount = sequencerBindings.length;
        for (uint256 ix = 0; ix < sequencerCount; ix++) {
            SequencerBinding memory binding = sequencerBindings[ix];
            poolSequencerBindings[poolId].push(binding);
            configuredSequencerUsage[_oracleKey(binding.originChainId, binding.feed)]++;
        }
    }

    function _removeConfiguredBindings(uint256 poolId) internal {
        OracleBinding[] storage oracleBindings = poolOracleBindings[poolId];
        uint256 oracleCount = oracleBindings.length;
        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding storage binding = oracleBindings[ix];
            bytes32 oracleKeyValue = _oracleKey(binding.originChainId, binding.oracle);
            configuredOracleUsage[oracleKeyValue]--;
            _removeOraclePoolIndex(oracleKeyValue, poolId);
            if (configuredOracleUsage[oracleKeyValue] == 0) {
                delete latestPrices[oracleKeyValue];
            }
            delete confirmedReferencePrices[poolId][oracleKeyValue];
        }

        delete poolOracleBindings[poolId];

        SequencerBinding[] storage sequencerBindings = poolSequencerBindings[poolId];
        uint256 sequencerCount = sequencerBindings.length;
        for (uint256 ix = 0; ix < sequencerCount; ix++) {
            SequencerBinding storage binding = sequencerBindings[ix];
            configuredSequencerUsage[_oracleKey(binding.originChainId, binding.feed)]--;
        }

        delete poolSequencerBindings[poolId];
    }

    function _removeOraclePoolIndex(bytes32 oracleKeyValue, uint256 poolId) internal {
        if (!oraclePoolKnown[oracleKeyValue][poolId]) {
            return;
        }

        uint256[] storage indexedPoolIds = oraclePoolIds[oracleKeyValue];
        uint256 poolCount = indexedPoolIds.length;
        for (uint256 ix = 0; ix < poolCount; ix++) {
            if (indexedPoolIds[ix] != poolId) {
                continue;
            }

            if (ix != poolCount - 1) {
                indexedPoolIds[ix] = indexedPoolIds[poolCount - 1];
            }

            indexedPoolIds.pop();
            break;
        }

        delete oraclePoolKnown[oracleKeyValue][poolId];
    }

    function _removeKnownPoolId(uint256 poolId) internal {
        uint256 indexPlusOne = poolIndexPlusOne[poolId];
        if (indexPlusOne == 0) {
            delete poolExists[poolId];

            return;
        }

        uint256 index = indexPlusOne - 1;
        uint256 lastIndex = knownPoolIds.length - 1;
        if (index != lastIndex) {
            uint256 movedPoolId = knownPoolIds[lastIndex];
            knownPoolIds[index] = movedPoolId;
            poolIndexPlusOne[movedPoolId] = index + 1;
        }

        knownPoolIds.pop();
        delete poolIndexPlusOne[poolId];
        delete poolExists[poolId];
    }

    function _isPoolSubscriptionActive(uint256 poolId) internal view returns (bool) {
        if (!poolExists[poolId]) {
            return false;
        }

        PoolSettings storage settings = poolSettings[poolId];
        return settings.enabled && !settings.paused && !globalPaused;
    }

    function _isPoolSignalable(uint256 poolId) internal view returns (bool) {
        if (!_isPoolSubscriptionActive(poolId)) {
            return false;
        }

        ActiveSignal memory activeSignal = activeSignals[poolId];
        if (activeSignal.status == SignalStatus.Active) {
            return false;
        }

        return block.timestamp >= lastCooldownAt[poolId] + poolSettings[poolId].cooldownSeconds;
    }

    function _subscribeControlLogs() internal {
        _subscribeControlLog(POOL_CONFIG_PUBLISHED_TOPIC_0);
        _subscribeControlLog(RECEIVER_APPROVED_TOPIC_0);
        _subscribeControlLog(SUPPORTED_ORIGIN_CHAIN_SET_TOPIC_0);
        _subscribeControlLog(SEQUENCER_STATUS_SEEDED_TOPIC_0);
        _subscribeControlLog(POOL_PAUSED_TOPIC_0);
        _subscribeControlLog(POOL_RESUMED_TOPIC_0);
        _subscribeControlLog(POOL_REMOVED_TOPIC_0);
        _subscribeControlLog(ALL_PAUSED_TOPIC_0);
        _subscribeControlLog(ALL_RESUMED_TOPIC_0);
        _subscribeControlLog(SIGNAL_OUTCOME_PUBLISHED_TOPIC_0);
        _subscribeControlLog(SIGNAL_EXPIRY_REQUESTED_TOPIC_0);
    }

    function _subscribeControlLog(uint256 topic0) internal {
        _subscribe(
            SubscriptionDefinition({
                chainId: reactiveChainId,
                contractAddress: address(this),
                topic0: topic0,
                topic1: REACTIVE_IGNORE,
                topic2: REACTIVE_IGNORE,
                topic3: REACTIVE_IGNORE
            })
        );
    }

    function _retainPoolSubscriptions(uint256 poolId) internal {
        OracleBinding[] storage oracleBindings = poolOracleBindings[poolId];
        uint256 oracleCount = oracleBindings.length;
        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding storage binding = oracleBindings[ix];
            _retainSubscription(
                SubscriptionDefinition({
                    chainId: binding.originChainId,
                    contractAddress: binding.oracle,
                    topic0: ANSWER_UPDATED_TOPIC_0,
                    topic1: REACTIVE_IGNORE,
                    topic2: REACTIVE_IGNORE,
                    topic3: REACTIVE_IGNORE
                })
            );
        }

        SequencerBinding[] storage sequencerBindings = poolSequencerBindings[poolId];
        uint256 sequencerCount = sequencerBindings.length;
        for (uint256 ix = 0; ix < sequencerCount; ix++) {
            SequencerBinding storage binding = sequencerBindings[ix];
            _retainSubscription(
                SubscriptionDefinition({
                    chainId: binding.originChainId,
                    contractAddress: binding.feed,
                    topic0: ANSWER_UPDATED_TOPIC_0,
                    topic1: REACTIVE_IGNORE,
                    topic2: REACTIVE_IGNORE,
                    topic3: REACTIVE_IGNORE
                })
            );
        }
    }

    function _releasePoolSubscriptions(uint256 poolId) internal {
        OracleBinding[] storage oracleBindings = poolOracleBindings[poolId];
        uint256 oracleCount = oracleBindings.length;
        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding storage binding = oracleBindings[ix];
            _releaseSubscription(
                SubscriptionDefinition({
                    chainId: binding.originChainId,
                    contractAddress: binding.oracle,
                    topic0: ANSWER_UPDATED_TOPIC_0,
                    topic1: REACTIVE_IGNORE,
                    topic2: REACTIVE_IGNORE,
                    topic3: REACTIVE_IGNORE
                })
            );
        }

        SequencerBinding[] storage sequencerBindings = poolSequencerBindings[poolId];
        uint256 sequencerCount = sequencerBindings.length;
        for (uint256 ix = 0; ix < sequencerCount; ix++) {
            SequencerBinding storage binding = sequencerBindings[ix];
            _releaseSubscription(
                SubscriptionDefinition({
                    chainId: binding.originChainId,
                    contractAddress: binding.feed,
                    topic0: ANSWER_UPDATED_TOPIC_0,
                    topic1: REACTIVE_IGNORE,
                    topic2: REACTIVE_IGNORE,
                    topic3: REACTIVE_IGNORE
                })
            );
        }
    }

    function _retainSubscription(SubscriptionDefinition memory definition) internal {
        bytes32 key = _subscriptionKey(
            definition.chainId,
            definition.contractAddress,
            definition.topic0,
            definition.topic1,
            definition.topic2,
            definition.topic3
        );

        if (!subscriptionKnown[key]) {
            subscriptionKnown[key] = true;
            subscriptionDefinitions[key] = definition;
            subscriptionKeys.push(key);
        }

        subscriptionRefCount[key]++;

        if (!vm && !globalPaused && subscriptionRefCount[key] == 1) {
            _subscribe(definition);
        }
    }

    function _releaseSubscription(SubscriptionDefinition memory definition) internal {
        bytes32 key = _subscriptionKey(
            definition.chainId,
            definition.contractAddress,
            definition.topic0,
            definition.topic1,
            definition.topic2,
            definition.topic3
        );
        uint256 currentCount = subscriptionRefCount[key];
        if (currentCount == 0) {
            return;
        }

        subscriptionRefCount[key] = currentCount - 1;

        if (!vm && !globalPaused && currentCount == 1) {
            _unsubscribe(definition);
        }
    }

    function _subscribe(SubscriptionDefinition memory definition) internal {
        service.subscribe(
            definition.chainId,
            definition.contractAddress,
            definition.topic0,
            definition.topic1,
            definition.topic2,
            definition.topic3
        );
    }

    function _unsubscribe(SubscriptionDefinition memory definition) internal {
        service.unsubscribe(
            definition.chainId,
            definition.contractAddress,
            definition.topic0,
            definition.topic1,
            definition.topic2,
            definition.topic3
        );
    }

    function _hasHealthySequencers(uint256 poolId) internal view returns (bool) {
        SequencerBinding[] storage sequencerBindings = poolSequencerBindings[poolId];
        uint256 sequencerCount = sequencerBindings.length;
        for (uint256 ix = 0; ix < sequencerCount; ix++) {
            SequencerBinding storage binding = sequencerBindings[ix];
            SequencerState memory state =
                sequencerStates[_oracleKey(binding.originChainId, binding.feed)];
            if (!state.isSeeded || !state.isUp) {
                return false;
            }

            if (block.timestamp > state.seededAt + MAX_SEQUENCER_SEED_AGE_SECONDS) {
                return false;
            }

            if (block.timestamp < state.startedAt + SEQUENCER_GRACE_PERIOD_SECONDS) {
                return false;
            }
        }

        return true;
    }

    function _poolUsesOracle(uint256 poolId, bytes32 oracleKeyValue) internal view returns (bool) {
        OracleBinding[] storage oracleBindings = poolOracleBindings[poolId];
        uint256 oracleCount = oracleBindings.length;
        for (uint256 ix = 0; ix < oracleCount; ix++) {
            OracleBinding storage binding = oracleBindings[ix];
            if (_oracleKey(binding.originChainId, binding.oracle) == oracleKeyValue) {
                return true;
            }
        }

        return false;
    }

    function _incrementDailyCallbackCount(uint256 poolId, uint64 currentTimestamp) internal {
        if (
            dailyCallbackCountResetAt[poolId] == 0
                || currentTimestamp >= dailyCallbackCountResetAt[poolId] + 1 days
        ) {
            dailyCallbackCountResetAt[poolId] = currentTimestamp;
            dailyCallbackCount[poolId] = 0;
        }

        dailyCallbackCount[poolId]++;
    }

    function _currentCallbackCount(uint256 poolId) internal view returns (uint256) {
        uint64 resetAt = dailyCallbackCountResetAt[poolId];
        if (resetAt == 0 || block.timestamp >= resetAt + 1 days) {
            return 0;
        }

        return dailyCallbackCount[poolId];
    }

    function _deviationBps(int256 currentPrice, int256 referencePrice)
        internal
        pure
        returns (uint256)
    {
        uint256 currentValue = uint256(currentPrice);
        uint256 referenceValue = uint256(referencePrice);

        if (currentValue >= referenceValue) {
            return ((currentValue - referenceValue) * BPS_DENOMINATOR) / referenceValue;
        }

        return ((referenceValue - currentValue) * BPS_DENOMINATOR) / referenceValue;
    }

    function _oracleKey(uint256 originChainId, address oracle) internal pure returns (bytes32) {
        return keccak256(abi.encode(originChainId, oracle));
    }

    function _subscriptionKey(
        uint256 chainId,
        address contractAddress,
        uint256 topic0,
        uint256 topic1,
        uint256 topic2,
        uint256 topic3
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(chainId, contractAddress, topic0, topic1, topic2, topic3));
    }
}
