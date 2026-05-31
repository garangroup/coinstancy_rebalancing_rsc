# Reactive Encoder Fixture Provenance

These fixtures protect the manual PHP ABI and legacy-transaction RLP encoders in
`tests/Unit/ReactiveConfigBroadcasterTest.php`.

Regenerate expected calldata with Foundry `cast` through the project RTK proxy:

```bash
rtk proxy cast calldata 'setReceiverApproved(uint256,address,bool)' 42161 0x2222222222222222222222222222222222222222 true
rtk proxy cast calldata 'setSupportedOriginChain(uint256,bool)' 42161 true
rtk proxy cast calldata 'seedSequencerStatus(uint256,address,bool,uint64)' 42161 0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb true 1716000000
rtk proxy cast calldata 'publishSignalOutcome(uint256,uint256,uint8,uint8,uint64)' 7 11 3 8 1716000000
rtk proxy cast calldata 'expireSignal(uint256,uint256)' 7 11
```

The `updatePoolConfig(...)` fixtures use this signature:

```bash
rtk proxy cast calldata 'updatePoolConfig(uint256,(uint256,address,uint128,uint64,uint64,uint64,uint64,uint16,uint16,bool,bool),(uint256,address,int256)[],(uint256,address)[])' \
  7 \
  '(42161,0x2222222222222222222222222222222222222222,2500000000,3,86400,900,7200,500,6,true,false)' \
  '[(42161,0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,100000000),(42161,0xcccccccccccccccccccccccccccccccccccccccc,-123456789)]' \
  '[(42161,0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)]'
```

For max-size calldata coverage, use the same `updatePoolConfig(...)` signature
with 16 oracle tuples and 8 sequencer tuples, then hash the emitted calldata:

```bash
rtk proxy cast calldata 'updatePoolConfig(uint256,(uint256,address,uint128,uint64,uint64,uint64,uint64,uint16,uint16,bool,bool),(uint256,address,int256)[],(uint256,address)[])' ... | rtk proxy cast keccak
```

The derived-feed fixture uses the same `updatePoolConfig(...)` signature with
two oracle tuples and one sequencer tuple:

```bash
rtk proxy cast calldata 'updatePoolConfig(uint256,(uint256,address,uint128,uint64,uint64,uint64,uint64,uint16,uint16,bool,bool),(uint256,address,int256)[],(uint256,address)[])' \
  12 \
  '(42161,0x2222222222222222222222222222222222222222,2500000000,5,86400,900,7200,500,6,true,false)' \
  '[(42161,0xdddddddddddddddddddddddddddddddddddddddd,1050000000000000000),(42161,0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee,320000000000)]' \
  '[(42161,0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)]'
```

The EIP-155 unsigned signing payload fixture is generated with:

```bash
rtk proxy cast to-rlp '["0x07","0x3b9aca00","0xea60","0x1111111111111111111111111111111111111111","0x","0x5e3f03c40000000000000000000000000000000000000000000000000000000000000007000000000000000000000000000000000000000000000000000000000000000b","0xa4b1","0x","0x"]'
```

The signed transaction recovery-variant fixtures append the test signature
components `r = 0x01`, `s = 0x02`, and each candidate EIP-155 recovery value to
the same transaction body before asserting the broadcaster retries the alternate
candidate after an `invalid sender` response.
