// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

contract MockSystemContract {
    struct CallRecord {
        uint256 chainId;
        address contractAddress;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    uint256 public debtValue;
    CallRecord[] public subscribeCalls;
    CallRecord[] public unsubscribeCalls;
    mapping(bytes32 => uint256) public activeSubscriptionCount;

    receive() external payable { }

    function debt(address) external view returns (uint256) {
        return debtValue;
    }

    function subscribe(
        uint256 chainId,
        address contractAddress,
        uint256 topic0,
        uint256 topic1,
        uint256 topic2,
        uint256 topic3
    ) external {
        subscribeCalls.push(
            CallRecord({
                chainId: chainId,
                contractAddress: contractAddress,
                topic0: topic0,
                topic1: topic1,
                topic2: topic2,
                topic3: topic3
            })
        );

        activeSubscriptionCount[_key(chainId, contractAddress, topic0, topic1, topic2, topic3)]++;
    }

    function unsubscribe(
        uint256 chainId,
        address contractAddress,
        uint256 topic0,
        uint256 topic1,
        uint256 topic2,
        uint256 topic3
    ) external {
        unsubscribeCalls.push(
            CallRecord({
                chainId: chainId,
                contractAddress: contractAddress,
                topic0: topic0,
                topic1: topic1,
                topic2: topic2,
                topic3: topic3
            })
        );

        bytes32 key = _key(chainId, contractAddress, topic0, topic1, topic2, topic3);
        uint256 count = activeSubscriptionCount[key];
        if (count > 0) {
            activeSubscriptionCount[key] = count - 1;
        }
    }

    function subscribeCallCount() external view returns (uint256) {
        return subscribeCalls.length;
    }

    function unsubscribeCallCount() external view returns (uint256) {
        return unsubscribeCalls.length;
    }

    function _key(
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
