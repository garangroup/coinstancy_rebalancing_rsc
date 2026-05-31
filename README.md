# Coinstancy Reactive Contracts

Public review package for the Coinstancy Reactive Network milestone 1 contracts.

This repository is intentionally limited to project-authored Solidity code and Foundry verification assets. It excludes the private Coinstancy application, private documentation, deployment secrets, build artifacts, and vendored third-party dependencies.

## Contents

- `src/`: Reactive Network RSC, callback receiver, demo compatibility contract, and interfaces.
- `script/`: milestone 1 deployment scripts for the callback receiver and full rebalance phase 1 deployment.
- `test/`: Foundry tests covering contract behavior, deployment wiring, Reactive callback authentication, oracle/sequencer freshness, control-log ingestion, and demo compatibility.
- `fixtures/`: ABI/event payload notes used by the integration side.
- `foundry.toml`, `foundry.lock`, `remappings.txt`, `.gas-snapshot`: reproducible Foundry configuration and verification metadata.

## Dependencies

Dependencies are not vendored in this public package. Install them locally before building:

```bash
forge install foundry-rs/forge-std@v1.15.0 --no-git --shallow
forge install OpenZeppelin/openzeppelin-contracts@v5.6.1 --no-git --shallow
forge install Reactive-Network/reactive-lib@v0.2.0 --no-git --shallow
```

Do not commit `lib/`. It is ignored so the public repository hosts only Coinstancy-authored contract code. `reactive-lib` is consumed as an upstream dependency and should not be republished here without Reactive Network's permission.

## Verification

Run the Foundry checks from the repository root:

```bash
forge fmt --check
forge build --sizes
forge test -vvv
forge snapshot
```

The source worktree was last verified with 68 passing Foundry tests. `RebalanceTriggerRSC` compiled to 24,386 runtime bytes, leaving 190 bytes below the EIP-170 limit.

## Deployment Reproduction

Use `script/DeployRebalancePhase1.s.sol` to reproduce the milestone 1 deployment path. The script deploys the RSC on the Reactive Network chain, deploys the callback receiver on the destination chain, approves the receiver on the RSC, enables the configured origin chains, and transfers RSC ownership when `INITIAL_OWNER` differs from the reactive deployer.

1. Create a private `.env` from the example and replace every placeholder:

```bash
cp .env.example .env
```

2. Export the environment for the current shell:

```bash
set -a
source .env
set +a
```

Required variables:

- `REACTIVE_RPC_URL`: RPC URL for the Reactive Network chain.
- `DESTINATION_RPC_URL`: RPC URL for the destination chain that receives callbacks.
- `REACTIVE_CHAIN_ID`: Reactive chain ID. The script accepts `1597` and `5318007`.
- `ORIGIN_CHAIN_IDS`: comma-separated origin chain IDs accepted by the RSC, for example `84532`.
- `REACTIVE_PRIVATE_KEY`: deployer key for the RSC deployment.
- `DESTINATION_PRIVATE_KEY`: deployer key for the callback receiver. If omitted in code, it falls back to `REACTIVE_PRIVATE_KEY`.
- `INITIAL_OWNER`: final owner for the RSC after deployment setup.
- `CALLBACK_SENDER_ADDRESS`: Reactive callback sender/proxy authorized by `RebalanceCallbackReceiver`.
- `RVM_ID`: expected ReactVM identity. If omitted in code, it defaults to the reactive deployer address.
- `CALLBACK_GAS_LIMIT`: callback gas limit encoded into emitted Reactive callbacks.
- `SIGNAL_TTL_SECONDS`: active signal TTL; defaults in code to 6 hours when omitted.
- `TRIGGER_INITIAL_FUNDING_WEI`: initial native funding for `RebalanceTriggerRSC`; must be at least `0.1 ether`.
- `RECEIVER_INITIAL_FUNDING_WEI`: initial native funding for `RebalanceCallbackReceiver`; must be at least `0.02 ether`.

3. Dry-run the deployment:

```bash
forge script script/DeployRebalancePhase1.s.sol:DeployRebalancePhase1 --multi --slow --non-interactive -vvv
```

4. Broadcast the deployment:

```bash
forge script script/DeployRebalancePhase1.s.sol:DeployRebalancePhase1 --multi --slow --broadcast --non-interactive -vvv
```

5. Capture the deployed addresses from Foundry's `broadcast/` receipts. `broadcast/` is intentionally ignored and should not be committed.

6. Verify the deployment configuration with read-only calls:

```bash
cast call "$TRIGGER_ADDRESS" "owner()(address)" --rpc-url "$REACTIVE_RPC_URL"
cast call "$TRIGGER_ADDRESS" "approvedReceivers(uint256,address)(bool)" "$DESTINATION_CHAIN_ID" "$RECEIVER_ADDRESS" --rpc-url "$REACTIVE_RPC_URL"
cast call "$TRIGGER_ADDRESS" "supportedOriginChains(uint256)(bool)" "$ORIGIN_CHAIN_ID" --rpc-url "$REACTIVE_RPC_URL"
cast call "$RECEIVER_ADDRESS" "reactiveVmId()(address)" --rpc-url "$DESTINATION_RPC_URL"
cast call "$RECEIVER_ADDRESS" "onRebalanceRequested(address,uint256,uint256,uint256,uint64,uint64)" "$RVM_ID" 1 "$ORIGIN_CHAIN_ID" 1 1 9999999999 --from "$CALLBACK_SENDER_ADDRESS" --rpc-url "$DESTINATION_RPC_URL"
```

Set `TRIGGER_ADDRESS`, `RECEIVER_ADDRESS`, `DESTINATION_CHAIN_ID`, and `ORIGIN_CHAIN_ID` from the deployment receipts and the chain configuration used for the run.

## Intended Workflow

1. The owner deploys `RebalanceCallbackReceiver` on the destination chain and `RebalanceTriggerRSC` on the Reactive Network chain using `DeployRebalancePhase1.s.sol`.
2. The owner configures authorized callback senders, the expected ReactVM ID, supported destination origins, pool configs, oracle feed mappings, sequencer feed mappings, and freshness thresholds.
3. Reactive Network subscribes the RSC to its own control logs and to upstream Chainlink-style `AnswerUpdated` logs for oracle and sequencer feeds.
4. The ReactVM copy ingests control logs to keep pool/oracle/sequencer configuration in sync. It tracks the latest oracle prices and sequencer status by feed, while applying staleness, cooldown, deviation threshold, global emission cap, per-pool daily cap, and pause checks.
5. When a configured pool breaches its threshold and all guards pass, the RSC emits a Reactive callback to `RebalanceCallbackReceiver` on the destination chain.
6. The receiver authenticates the callback sender and ReactVM ID, verifies the source RSC and origin chain, and emits `RebalanceRequested`.
7. The Coinstancy backend consumes `RebalanceRequested` as an intent signal. It performs business-level validation and settlement through normal backend-controlled transactions; the RSC does not rebalance funds directly.

`pauseAll()` is intentionally bounded: it suppresses outbound rebalance emissions while still allowing the ReactVM copy to ingest owner-authenticated control logs and oracle/sequencer updates so state can recover before unpausing.

## Security Scope

The contracts are designed around these boundaries:

- Only owner-controlled control events can mutate pool, oracle, sequencer, and receiver configuration.
- Reactive callbacks are authenticated on the destination receiver by callback sender, ReactVM ID, source RSC, and origin chain.
- Oracle and sequencer data are rejected when stale, unseeded, non-monotonic, zero timestamped, future timestamped, or otherwise invalid.
- Emission controls include per-pool cooldowns, per-pool daily caps, and a global emission cap.
- Removing a pool does not erase a shared oracle's latest price while another configured pool still uses that oracle.

The main remaining publication concern is packaging, not a known contract blocker: keep this repository limited to the files above and keep third-party dependency code out of the public repo.
