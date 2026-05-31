// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Test } from "forge-std/Test.sol";
import { RebalanceCallbackReceiver } from "../src/RebalanceCallbackReceiver.sol";

contract RebalanceCallbackReceiverTest is Test {
    event RebalanceRequested(
        address indexed rvmId,
        uint256 indexed poolId,
        uint256 indexed originChainId,
        uint256 signalNonce,
        uint64 configGeneration,
        uint64 expiresAt,
        uint64 blockTimestamp
    );

    address private constant CALLBACK_SENDER = address(0xCA11BAC1);

    RebalanceCallbackReceiver private receiver;
    address private rvmId;

    function setUp() public {
        rvmId = makeAddr("rvmId");
        receiver = new RebalanceCallbackReceiver(CALLBACK_SENDER, rvmId);
    }

    function test_accepts_authorized_callback_with_matching_rvm_id() public {
        vm.expectEmit(address(receiver));
        emit RebalanceRequested(rvmId, 7, 42161, 11, 3, 900, uint64(block.timestamp));

        vm.prank(CALLBACK_SENDER);
        receiver.onRebalanceRequested(rvmId, 7, 42161, 11, 3, 900);
    }

    function test_rejects_unauthorized_sender() public {
        vm.expectRevert("Authorized sender only");

        vm.prank(makeAddr("unauthorized"));
        receiver.onRebalanceRequested(rvmId, 7, 42161, 11, 3, 900);
    }

    function test_rejects_mismatched_rvm_id() public {
        vm.expectRevert("Authorized RVM ID only");

        vm.prank(CALLBACK_SENDER);
        receiver.onRebalanceRequested(makeAddr("otherRvm"), 7, 42161, 11, 3, 900);
    }

    function test_rejects_zero_callback_sender_during_deploy() public {
        vm.expectRevert(RebalanceCallbackReceiver.InvalidCallbackSender.selector);
        new RebalanceCallbackReceiver(address(0), rvmId);
    }

    function test_rejects_zero_rvm_id_during_deploy() public {
        vm.expectRevert(RebalanceCallbackReceiver.InvalidReactiveVmId.selector);
        new RebalanceCallbackReceiver(CALLBACK_SENDER, address(0));
    }

    function test_rvm_id_does_not_depend_on_deployer() public {
        address deployer = makeAddr("destinationDeployer");

        vm.prank(deployer);
        RebalanceCallbackReceiver deployedReceiver =
            new RebalanceCallbackReceiver(CALLBACK_SENDER, rvmId);

        assertEq(deployedReceiver.reactiveVmId(), rvmId);
    }

    function test_accepts_initial_funding_during_deploy() public {
        address deployer = makeAddr("destinationDeployer");

        vm.deal(deployer, 0.01 ether);
        vm.prank(deployer);
        RebalanceCallbackReceiver fundedReceiver =
            new RebalanceCallbackReceiver{ value: 0.01 ether }(CALLBACK_SENDER, rvmId);

        assertEq(address(fundedReceiver).balance, 0.01 ether);
    }
}
