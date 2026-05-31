// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

contract AnswerUpdatedEmitter {
    event AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt);

    function emitAnswer(int256 current, uint256 roundId, uint256 updatedAt) external {
        emit AnswerUpdated(current, roundId, updatedAt);
    }
}
