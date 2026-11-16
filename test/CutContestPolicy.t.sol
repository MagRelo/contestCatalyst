// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "solmate/tokens/ERC20.sol";
import "./helpers/ReferralTestHarness.sol";
import {CutContestPolicy, PackedUserOperation, Execution} from "../src/CutContestPolicy.sol";

contract PolicyTestToken is ERC20 {
    constructor() ERC20("Test USDC", "tUSDC", 6) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Unit tests: the rule, proofs, lifecycle, signatures, and the factory wiring. No chain.
contract CutContestPolicyTest is ReferralTestHarness {
    PolicyTestToken internal token;
    CutContestPolicy internal policy;
    address internal contestA;
    address internal contestB;
    address internal wallet = address(0xA11CE);
    address internal attacker = address(0xBAD);
    address internal constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    bytes32 internal constant ID = bytes32(bytes4(0x12345678));

    bytes32 internal constant MODE_SINGLE = bytes32(0);
    bytes32 internal constant MODE_BATCH = bytes32(bytes1(0x01));
    bytes32 internal constant MODE_SINGLE_TRY = bytes32(bytes2(0x0001));
    bytes32 internal constant MODE_BATCH_TRY = bytes32(bytes2(0x0101));
    bytes32 internal constant MODE_DELEGATECALL = bytes32(bytes1(0xff));
    bytes32 internal constant MODE_STATIC = bytes32(bytes1(0xfe));

    uint64 internal constant NONCE_A = 2;
    uint64 internal constant NONCE_B = 3;

    function setUp() public {
        token = new PolicyTestToken();
        _initReferralInfra(address(token), address(0x0FE));
        policy = CutContestPolicy(factory.delegatePolicy());
        contestA = factory.createContest(1e6, REFERRAL_NETWORK_BPS, block.timestamp + 30 days, 0);
        contestB = factory.createContest(2e6, REFERRAL_NETWORK_BPS, block.timestamp + 30 days, 0);
        vm.prank(wallet);
        policy.onInstall(abi.encodePacked(ID));
    }

    // --- helpers ---------------------------------------------------------------------------

    function _single(bytes32 mode, address target, uint256 value, bytes memory data)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeWithSelector(0xe9ae5c53, mode, abi.encodePacked(target, value, data));
    }

    function _batch(bytes32 mode, Execution[] memory execs) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(0xe9ae5c53, mode, abi.encode(execs));
    }

    function _check(bytes memory callData, bytes memory proof) internal returns (uint256) {
        PackedUserOperation memory op;
        op.sender = wallet;
        op.callData = callData;
        op.signature = proof;
        vm.prank(wallet);
        return policy.checkUserOpPolicy(ID, op);
    }

    function _approve(address spender, uint256 amount) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("approve(address,uint256)", spender, amount);
    }

    function _join() internal pure returns (bytes memory) {
        return abi.encodeWithSignature("addPrimaryPosition(uint256,bytes32[])", uint256(7), new bytes32[](0));
    }

    function _p(uint64 n) internal pure returns (bytes memory) {
        return abi.encodePacked(n);
    }

    // --- factory wiring --------------------------------------------------------------------

    function test_factoryDeploysPolicyAtNonce1AndContestsFrom2() public view {
        assertEq(policy.factory(), address(factory));
        assertEq(policy.paymentToken(), address(token));
        assertEq(policy.contestAddress(1), address(policy));
        assertEq(policy.contestAddress(NONCE_A), contestA);
        assertEq(policy.contestAddress(NONCE_B), contestB);
        assertEq(factory.contestNonce(0), NONCE_A);
        assertEq(factory.contestNonce(1), NONCE_B);
        assertTrue(factory.isContest(contestA));
        assertTrue(factory.isContest(contestB));
        assertFalse(factory.isContest(address(policy)));
        assertFalse(factory.isContest(attacker));
    }

    function test_contestNonceRevertsPastEnd() public {
        vm.expectRevert("No such contest");
        factory.contestNonce(2);
    }

    // --- allowed ---------------------------------------------------------------------------

    function test_allowsAnyCallToAFactoryContest() public {
        assertEq(_check(_single(MODE_SINGLE, contestA, 0, _join()), _p(NONCE_A)), 0);
        assertEq(_check(_single(MODE_SINGLE, contestB, 0, abi.encodeWithSignature("anything()")), _p(NONCE_B)), 0);
        assertEq(_check(_single(MODE_SINGLE_TRY, contestA, 0, ""), _p(NONCE_A)), 0);
    }

    function test_allowsApproveToAFactoryContest() public {
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, _approve(contestA, 5e6)), _p(NONCE_A)), 0);
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, _approve(contestB, 0)), _p(NONCE_B)), 0);
    }

    function test_allowsJoinBatch() public {
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(address(token), 0, _approve(contestA, 1e6));
        execs[1] = Execution(contestA, 0, _join());
        bytes memory proof = abi.encodePacked(NONCE_A, NONCE_A);
        assertEq(_check(_batch(MODE_BATCH, execs), proof), 0);
        assertEq(_check(_batch(MODE_BATCH_TRY, execs), proof), 0);
    }

    function test_allowsContestCreatedAfterTheGrant() public {
        address later = factory.createContest(3e6, REFERRAL_NETWORK_BPS, block.timestamp + 30 days, 0);
        assertEq(policy.contestAddress(4), later);
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(address(token), 0, _approve(later, 3e6));
        execs[1] = Execution(later, 0, _join());
        assertEq(_check(_batch(MODE_BATCH, execs), abi.encodePacked(uint64(4), uint64(4))), 0);
    }

    // --- rejected: funds elsewhere -----------------------------------------------------------

    function test_rejectsTokenTransferAndOtherTokenCalls() public {
        bytes[] memory bad = new bytes[](5);
        bad[0] = abi.encodeWithSignature("transfer(address,uint256)", attacker, 1);
        bad[1] = abi.encodeWithSignature("transfer(address,uint256)", contestA, 1);
        bad[2] = abi.encodeWithSignature("transferFrom(address,address,uint256)", wallet, attacker, 1);
        bad[3] = abi.encodeWithSignature("increaseAllowance(address,uint256)", contestA, 1);
        bad[4] = abi.encodeWithSignature(
            "permit(address,address,uint256,uint256,uint8,bytes32,bytes32)", wallet, contestA, 1, 1, 27, 0, 0
        );
        for (uint256 i = 0; i < bad.length; i++) {
            assertEq(_check(_single(MODE_SINGLE, address(token), 0, bad[i]), _p(NONCE_A)), 1);
        }
    }

    function test_rejectsApproveToNonContest() public {
        // The proof names contest A but the spender is someone else.
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, _approve(attacker, 1)), _p(NONCE_A)), 1);
        // The policy itself (nonce 1) is not a contest.
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, _approve(address(policy), 1)), _p(1)), 1);
        // Contest B with contest A's proof.
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, _approve(contestB, 1)), _p(NONCE_A)), 1);
    }

    function test_rejectsMalformedApprove() public {
        bytes memory dirty =
            abi.encodePacked(bytes4(0x095ea7b3), bytes32(uint256(uint160(contestA)) | (1 << 200)), uint256(1));
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, dirty), _p(NONCE_A)), 1);
        bytes memory longer = abi.encodePacked(_approve(contestA, 1), bytes32(0));
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, longer), _p(NONCE_A)), 1);
        bytes memory shorter = abi.encodePacked(bytes4(0x095ea7b3), bytes32(uint256(uint160(contestA))));
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, shorter), _p(NONCE_A)), 1);
    }

    function test_rejectsNonContestTargets() public {
        bytes memory install =
            abi.encodeWithSignature("installValidations(bytes21[],(uint32,address)[],bytes[],bytes[])");
        assertEq(_check(_single(MODE_SINGLE, wallet, 0, install), _p(NONCE_A)), 1);
        assertEq(_check(_single(MODE_SINGLE, ENTRY_POINT, 0, ""), _p(NONCE_A)), 1);
        assertEq(_check(_single(MODE_SINGLE, attacker, 0, ""), _p(NONCE_A)), 1);
        assertEq(_check(_single(MODE_SINGLE, address(factory), 0, ""), _p(NONCE_A)), 1);
        // The policy itself, even with its own nonce: nonce 1 is not a contest.
        assertEq(
            _check(_single(MODE_SINGLE, address(policy), 0, abi.encodeWithSignature("onUninstall(bytes)", "")), _p(1)),
            1
        );
        assertEq(_check(_single(MODE_SINGLE, address(policy), 0, ""), _p(0)), 1);
    }

    function test_rejectsContestFromAnotherFactory() public {
        ContestFactory otherFactory = new ContestFactory(
            address(token), address(0x0FE), address(referralGraph), address(rewardCalculator), REFERRAL_GROUP_ID
        );
        address foreign = otherFactory.createContest(1e6, REFERRAL_NETWORK_BPS, block.timestamp + 30 days, 0);
        assertEq(_check(_single(MODE_SINGLE, foreign, 0, _join()), _p(NONCE_A)), 1);
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, _approve(foreign, 1)), _p(NONCE_A)), 1);
    }

    function test_rejectsValue() public {
        assertEq(_check(_single(MODE_SINGLE, contestA, 1, _join()), _p(NONCE_A)), 1);
        assertEq(_check(_single(MODE_SINGLE, address(token), 1, _approve(contestA, 1)), _p(NONCE_A)), 1);
    }

    function test_rejectsBatchWithOneBadCall() public {
        Execution[] memory execs = new Execution[](3);
        execs[0] = Execution(address(token), 0, _approve(contestA, 1e6));
        execs[1] = Execution(contestA, 0, _join());
        execs[2] = Execution(address(token), 0, abi.encodeWithSignature("transfer(address,uint256)", attacker, 1));
        assertEq(_check(_batch(MODE_BATCH, execs), abi.encodePacked(NONCE_A, NONCE_A, NONCE_A)), 1);
    }

    // --- rejected: proof shape ---------------------------------------------------------------

    function test_rejectsMissingOrWrongLengthProof() public {
        bytes memory call = _single(MODE_SINGLE, contestA, 0, _join());
        assertEq(_check(call, ""), 1);
        assertEq(_check(call, abi.encodePacked(uint32(NONCE_A))), 1);
        assertEq(_check(call, abi.encodePacked(NONCE_A, NONCE_A)), 1);
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(address(token), 0, _approve(contestA, 1e6));
        execs[1] = Execution(contestA, 0, _join());
        assertEq(_check(_batch(MODE_BATCH, execs), _p(NONCE_A)), 1);
        assertEq(_check(_batch(MODE_BATCH, execs), abi.encodePacked(NONCE_A, NONCE_A, NONCE_A)), 1);
    }

    function test_rejectsEmptyBatch() public {
        assertEq(_check(_batch(MODE_BATCH, new Execution[](0)), ""), 1);
    }

    // --- rejected: modes and entries -----------------------------------------------------------

    function test_rejectsDelegatecallStaticAndUnknownModes() public {
        bytes memory exec = abi.encodePacked(contestA, uint256(0), _join());
        assertEq(_check(abi.encodeWithSelector(0xe9ae5c53, MODE_DELEGATECALL, exec), _p(NONCE_A)), 1);
        assertEq(_check(abi.encodeWithSelector(0xe9ae5c53, MODE_STATIC, exec), _p(NONCE_A)), 1);
        assertEq(_check(abi.encodeWithSelector(0xe9ae5c53, bytes32(bytes1(0x02)), exec), _p(NONCE_A)), 1);
        assertEq(_check(abi.encodeWithSelector(0xe9ae5c53, bytes32(bytes2(0x0002)), exec), _p(NONCE_A)), 1);
    }

    function test_rejectsOtherTopLevelSelectors() public {
        bytes memory exec = abi.encodePacked(contestA, uint256(0), _join());
        assertEq(
            _check(abi.encodeWithSignature("executeFromExecutor(bytes32,bytes)", MODE_SINGLE, exec), _p(NONCE_A)), 1
        );
        assertEq(_check(abi.encodePacked(bytes4(0x8dd7712f), _single(MODE_SINGLE, contestA, 0, "")), _p(NONCE_A)), 1);
        assertEq(_check("", _p(NONCE_A)), 1);
        assertEq(_check(hex"e9ae5c53", _p(NONCE_A)), 1);
    }

    function test_rejectsOutOfBoundsExecutionBytes() public {
        bytes memory bad = abi.encodePacked(bytes4(0xe9ae5c53), MODE_SINGLE, uint256(0x40), uint256(1000));
        assertEq(_check(bad, _p(NONCE_A)), 1);
        bytes memory shortSingle = abi.encodeWithSelector(0xe9ae5c53, MODE_SINGLE, abi.encodePacked(contestA));
        assertEq(_check(shortSingle, _p(NONCE_A)), 1);
    }

    function test_malformedBatchReverts() public {
        bytes memory bad = abi.encodeWithSelector(
            0xe9ae5c53, MODE_BATCH, hex"0000000000000000000000000000000000000000000000000000000000000020ffff"
        );
        PackedUserOperation memory op;
        op.callData = bad;
        vm.prank(wallet);
        vm.expectRevert();
        policy.checkUserOpPolicy(ID, op);
    }

    // --- lifecycle and signatures --------------------------------------------------------------

    function test_failsWhenNotInstalled() public {
        PackedUserOperation memory op;
        op.callData = _single(MODE_SINGLE, contestA, 0, _join());
        op.signature = _p(NONCE_A);
        vm.prank(attacker);
        assertEq(policy.checkUserOpPolicy(ID, op), 1);
        vm.prank(wallet);
        assertEq(policy.checkUserOpPolicy(bytes32(uint256(1)), op), 1);
    }

    function test_signaturesAlwaysFail() public view {
        assertEq(policy.checkSignaturePolicy(ID, address(token), keccak256("x"), ""), 1);
    }

    function test_lifecycle() public {
        assertTrue(policy.isModuleType(5));
        assertFalse(policy.isModuleType(1));
        assertTrue(policy.isInitialized(wallet));
        vm.startPrank(wallet);
        vm.expectRevert();
        policy.onInstall(abi.encodePacked(ID));
        policy.onUninstall(abi.encodePacked(ID));
        assertFalse(policy.isInitialized(wallet));
        vm.expectRevert();
        policy.onUninstall(abi.encodePacked(ID));
        vm.stopPrank();
    }

    // --- fuzz ----------------------------------------------------------------------------------

    function testFuzz_onlyTheProvenContestIsAllowed(address target, uint64 nonce, bytes calldata data) public {
        vm.assume(target != address(token));
        bool expected = nonce >= 2 && target == policy.contestAddress(nonce);
        assertEq(_check(_single(MODE_SINGLE, target, 0, data), _p(nonce)) == 0, expected);
    }

    function testFuzz_approveOnlyToProvenContest(address spender, uint64 nonce, uint256 amount) public {
        bool expected = nonce >= 2 && spender == policy.contestAddress(nonce);
        assertEq(_check(_single(MODE_SINGLE, address(token), 0, _approve(spender, amount)), _p(nonce)) == 0, expected);
    }
}
