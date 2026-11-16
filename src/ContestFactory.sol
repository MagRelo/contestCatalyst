// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./ContestController.sol";
import {CutContestPolicy} from "./CutContestPolicy.sol";

/**
 * @title ContestFactory
 * @dev Factory for creating ContestController instances.
 *      `paymentToken`, `operator`, `referralGraph`, `rewardCalculator`, and `referralGroupId`
 *      are factory-level immutables so permissionless `createContest` callers cannot choose
 *      the trust surface or payment asset.
 *
 *      The factory also deploys the delegate session-key policy (`CutContestPolicy`) once, in its
 *      constructor, and exposes it as `delegatePolicy`. Apps read the policy address from the
 *      factory they create contests with, so the policy and the factory are always deployed and
 *      versioned together. The policy is a separate contract because Kernel calls it as an
 *      ERC-7579 policy module; the factory never calls it.
 *
 *      INVARIANT the policy relies on: the factory's CREATE nonce 1 is the policy, and every later
 *      CREATE is a ContestController from `createContest` (contests[i] is nonce i + 2). The policy
 *      recognises contests by recomputing CREATE addresses, so this contract must never deploy
 *      anything else.
 */
contract ContestFactory {
    address public immutable paymentToken;
    address public immutable operator;
    address public immutable referralGraph;
    address public immutable rewardCalculator;
    bytes32 public immutable referralGroupId;
    /// @notice Kernel v3.1 permission policy for delegate session keys (see CutContestPolicy).
    address public immutable delegatePolicy;

    address[] public contests;
    mapping(address => address) public contestHost;

    event ContestCreated(
        address indexed contest,
        address indexed host,
        uint256 contestantDepositAmount,
        address paymentToken,
        address operator,
        address referralGraph,
        address rewardCalculator,
        bytes32 referralGroupId,
        uint256 referralNetworkBps,
        uint256 expiry,
        uint256 primaryDepositSecondarySubsidyBps
    );

    event DelegatePolicyDeployed(address indexed policy);

    constructor(
        address _paymentToken,
        address _operator,
        address _referralGraph,
        address _rewardCalculator,
        bytes32 _referralGroupId
    ) {
        require(_paymentToken != address(0), "Invalid payment token");
        require(_operator != address(0), "Invalid operator");
        require(_referralGraph != address(0), "Invalid referral graph");
        require(_rewardCalculator != address(0), "Invalid reward calculator");
        paymentToken = _paymentToken;
        operator = _operator;
        referralGraph = _referralGraph;
        rewardCalculator = _rewardCalculator;
        referralGroupId = _referralGroupId;
        address policy = address(new CutContestPolicy(_paymentToken));
        delegatePolicy = policy;
        emit DelegatePolicyDeployed(policy);
    }

    function createContest(
        uint256 contestantDepositAmount,
        uint256 referralNetworkBps,
        uint256 expiry,
        uint256 primaryDepositSecondarySubsidyBps
    ) external returns (address) {
        require(contestantDepositAmount > 0, "Deposit amount required");
        ContestController contest = new ContestController(
            paymentToken,
            operator,
            contestantDepositAmount,
            referralNetworkBps,
            expiry,
            primaryDepositSecondarySubsidyBps,
            referralGraph,
            rewardCalculator,
            referralGroupId
        );

        address contestAddress = address(contest);
        contests.push(contestAddress);
        contestHost[contestAddress] = msg.sender;

        emit ContestCreated(
            contestAddress,
            msg.sender,
            contestantDepositAmount,
            paymentToken,
            operator,
            referralGraph,
            rewardCalculator,
            referralGroupId,
            referralNetworkBps,
            expiry,
            primaryDepositSecondarySubsidyBps
        );

        return contestAddress;
    }

    /// @notice True for contests created by this factory.
    function isContest(address contest) external view returns (bool) {
        return contestHost[contest] != address(0);
    }

    /// @notice The CREATE nonce this factory used for `contests[index]` (the proof the delegate
    ///         policy takes for that contest).
    function contestNonce(uint256 index) external view returns (uint256) {
        require(index < contests.length, "No such contest");
        return index + 2;
    }

    function getContests() external view returns (address[] memory) {
        return contests;
    }

    function getContestCount() external view returns (uint256) {
        return contests.length;
    }
}
