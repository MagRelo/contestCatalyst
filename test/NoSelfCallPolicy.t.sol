// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/ContestFactory.sol";
import {NoSelfCallPolicy, PackedUserOperation, Execution} from "../src/NoSelfCallPolicy.sol";

contract Target {
    uint256 public hits;

    function poke() external payable {
        hits++;
    }
}

/// @dev Unit tests: call-data rule, lifecycle, signatures, and the factory wiring. No chain needed.
contract NoSelfCallPolicyTest is Test {
    NoSelfCallPolicy internal policy;
    address internal wallet = address(0xA11CE);
    address internal other = address(0xB0B);
    address internal constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    bytes32 internal constant ID = bytes32(bytes4(0x12345678));

    bytes32 internal constant MODE_SINGLE = bytes32(0);
    bytes32 internal constant MODE_BATCH = bytes32(bytes1(0x01));
    bytes32 internal constant MODE_SINGLE_TRY = bytes32(bytes2(0x0001));
    bytes32 internal constant MODE_BATCH_TRY = bytes32(bytes2(0x0101));
    bytes32 internal constant MODE_DELEGATECALL = bytes32(bytes1(0xff));
    bytes32 internal constant MODE_STATIC = bytes32(bytes1(0xfe));

    function setUp() public {
        policy = new NoSelfCallPolicy();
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

    function _op(bytes memory callData) internal view returns (PackedUserOperation memory op) {
        op.sender = wallet;
        op.callData = callData;
    }

    function _check(bytes memory callData) internal returns (uint256) {
        vm.prank(wallet);
        return policy.checkUserOpPolicy(ID, _op(callData));
    }

    // --- allowed ---------------------------------------------------------------------------

    function test_allowsAnySingleCallWithValue() public {
        assertEq(
            _check(
                _single(MODE_SINGLE, other, 1 ether, abi.encodeWithSignature("transfer(address,uint256)", other, 5))
            ),
            0
        );
        assertEq(_check(_single(MODE_SINGLE, other, 0, "")), 0);
        assertEq(_check(_single(MODE_SINGLE_TRY, other, 0, hex"deadbeef")), 0);
    }

    function test_allowsBatchOfExternalCalls() public {
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(other, 0, abi.encodeWithSignature("approve(address,uint256)", address(7), 1));
        execs[1] = Execution(address(0xC0FFEE), 3, abi.encodeWithSignature("anything()"));
        assertEq(_check(_batch(MODE_BATCH, execs)), 0);
        assertEq(_check(_batch(MODE_BATCH_TRY, execs)), 0);
    }

    // --- rejected --------------------------------------------------------------------------

    function test_rejectsSelfCall() public {
        bytes memory install =
            abi.encodeWithSignature("installValidations(bytes21[],(uint32,address)[],bytes[],bytes[])");
        assertEq(_check(_single(MODE_SINGLE, wallet, 0, install)), 1);
        assertEq(_check(_single(MODE_SINGLE, wallet, 0, "")), 1);
        assertEq(_check(_single(MODE_SINGLE_TRY, wallet, 0, install)), 1);
    }

    function test_rejectsSenderEvenIfDifferentFromCaller() public {
        PackedUserOperation memory op = _op(_single(MODE_SINGLE, address(0xD00D), 0, ""));
        op.sender = address(0xD00D);
        vm.prank(wallet);
        assertEq(policy.checkUserOpPolicy(ID, op), 1);
    }

    function test_rejectsBatchContainingSelfCall() public {
        Execution[] memory execs = new Execution[](3);
        execs[0] = Execution(other, 0, "");
        execs[1] = Execution(wallet, 0, abi.encodeWithSignature("upgradeTo(address)", address(1)));
        execs[2] = Execution(other, 0, "");
        assertEq(_check(_batch(MODE_BATCH, execs)), 1);
    }

    function test_rejectsEntryPoint() public {
        assertEq(
            _check(
                _single(MODE_SINGLE, ENTRY_POINT, 0, abi.encodeWithSignature("withdrawTo(address,uint256)", other, 1))
            ),
            1
        );
    }

    function test_rejectsModuleLifecycleCallsOnAnyTarget() public {
        bytes memory install = abi.encodeWithSignature("onInstall(bytes)", abi.encodePacked(other));
        bytes memory uninstall = abi.encodeWithSignature("onUninstall(bytes)", "");
        assertEq(_check(_single(MODE_SINGLE, address(0x845ADb2C711129d4f3966735eD98a9F09fC4cE57), 0, install)), 1);
        assertEq(_check(_single(MODE_SINGLE, other, 0, uninstall)), 1);
        Execution[] memory execs = new Execution[](1);
        execs[0] = Execution(address(policy), 0, abi.encodeWithSignature("onUninstall(bytes)", abi.encodePacked(ID)));
        assertEq(_check(_batch(MODE_BATCH, execs)), 1);
    }

    function test_rejectsDelegatecallStaticAndUnknownModes() public {
        bytes memory dc = abi.encodeWithSelector(0xe9ae5c53, MODE_DELEGATECALL, abi.encodePacked(other, hex"1234"));
        assertEq(_check(dc), 1);
        assertEq(_check(_single(MODE_STATIC, other, 0, "")), 1);
        assertEq(_check(_single(bytes32(bytes1(0x02)), other, 0, "")), 1);
        assertEq(_check(_single(bytes32(bytes2(0x0002)), other, 0, "")), 1);
    }

    function test_rejectsOtherTopLevelSelectors() public {
        bytes memory inner = abi.encodePacked(other, uint256(0));
        assertEq(_check(abi.encodeWithSignature("executeFromExecutor(bytes32,bytes)", MODE_SINGLE, inner)), 1);
        assertEq(_check(abi.encodePacked(bytes4(0x8dd7712f), _single(MODE_SINGLE, other, 0, ""))), 1); // executeUserOp
        assertEq(_check(abi.encodeWithSignature("installModule(uint256,address,bytes)", 1, other, "")), 1);
        assertEq(_check(""), 1);
        assertEq(_check(hex"e9ae5c53"), 1);
    }

    function test_rejectsOutOfBoundsExecutionBytes() public {
        // `execute` whose bytes argument claims more data than the call data holds.
        bytes memory bad = abi.encodePacked(bytes4(0xe9ae5c53), MODE_SINGLE, uint256(64), uint256(1000), other);
        assertEq(_check(bad), 1);
        // single execution shorter than target + value
        assertEq(_check(abi.encodeWithSelector(0xe9ae5c53, MODE_SINGLE, abi.encodePacked(other))), 1);
    }

    function test_malformedBatchReverts() public {
        bytes memory bad = abi.encodeWithSelector(0xe9ae5c53, MODE_BATCH, abi.encodePacked(uint256(32), uint256(5)));
        vm.prank(wallet);
        vm.expectRevert();
        policy.checkUserOpPolicy(ID, _op(bad));
    }

    function test_failsWhenNotInstalledForThatPermission() public {
        vm.prank(wallet);
        assertEq(policy.checkUserOpPolicy(bytes32(uint256(99)), _op(_single(MODE_SINGLE, other, 0, ""))), 1);
        vm.prank(other);
        assertEq(policy.checkUserOpPolicy(ID, _op(_single(MODE_SINGLE, address(0xC0FFEE), 0, ""))), 1);
    }

    function test_signaturesAlwaysFail() public view {
        assertEq(policy.checkSignaturePolicy(ID, other, keccak256("x"), ""), 1);
    }

    function test_lifecycle() public {
        assertTrue(policy.isModuleType(5));
        assertFalse(policy.isModuleType(1));
        assertTrue(policy.isInitialized(wallet));
        vm.prank(wallet);
        vm.expectRevert(abi.encodeWithSelector(NoSelfCallPolicy.AlreadyInitialized.selector, wallet));
        policy.onInstall(abi.encodePacked(ID));
        vm.prank(wallet);
        policy.onUninstall(abi.encodePacked(ID));
        assertFalse(policy.isInitialized(wallet));
        vm.prank(wallet);
        vm.expectRevert(abi.encodeWithSelector(NoSelfCallPolicy.NotInitialized.selector, wallet));
        policy.onUninstall(abi.encodePacked(ID));
    }

    function testFuzz_selfTargetAlwaysRejected(uint256 value, bytes calldata data, bool batch) public {
        bytes memory callData;
        if (batch) {
            Execution[] memory execs = new Execution[](1);
            execs[0] = Execution(wallet, value, data);
            callData = _batch(MODE_BATCH, execs);
        } else {
            callData = _single(MODE_SINGLE, wallet, value, data);
        }
        assertEq(_check(callData), 1);
    }

    function testFuzz_externalTargetAllowed(address target, uint256 value, bytes calldata data) public {
        vm.assume(target != wallet && target != ENTRY_POINT);
        vm.assume(data.length < 4 || (bytes4(data[0:4]) != 0x6d61fe70 && bytes4(data[0:4]) != 0x8a91b0e3));
        assertEq(_check(_single(MODE_SINGLE, target, value, data)), 0);
    }

    // --- factory ---------------------------------------------------------------------------

    function test_factoryDeploysAndExposesPolicy() public {
        ContestFactory factory = new ContestFactory(address(1), address(2), address(3), address(4), bytes32(0));
        address deployed = factory.delegatePolicy();
        assertTrue(deployed.code.length > 0);
        assertTrue(NoSelfCallPolicy(deployed).isModuleType(5));
        // One policy per factory; a second factory has its own.
        ContestFactory factory2 = new ContestFactory(address(1), address(2), address(3), address(4), bytes32(0));
        assertTrue(factory2.delegatePolicy() != deployed);
    }
}
