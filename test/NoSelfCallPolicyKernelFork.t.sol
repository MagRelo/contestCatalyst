// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {NoSelfCallPolicy, PackedUserOperation, Execution} from "../src/NoSelfCallPolicy.sol";

interface IEntryPointV07 {
    function handleOps(PackedUserOperation[] calldata ops, address payable beneficiary) external;
    function getUserOpHash(PackedUserOperation calldata userOp) external view returns (bytes32);
    function getNonce(address sender, uint192 key) external view returns (uint256);
}

interface IKernelFactory {
    function createAccount(bytes calldata data, bytes32 salt) external payable returns (address);
}

struct ValidationConfig {
    uint32 nonce;
    address hook;
}

struct PermissionConfig {
    bytes2 permissionFlag;
    address signer;
    bytes22[] policyData;
}

interface IKernel {
    function initialize(
        bytes21 rootValidator,
        address hook,
        bytes calldata validatorData,
        bytes calldata hookData,
        bytes[] calldata initConfig
    ) external;
    function installValidations(
        bytes21[] calldata vIds,
        ValidationConfig[] memory configs,
        bytes[] calldata validationData,
        bytes[] calldata hookData
    ) external payable;
    function installModule(uint256 moduleType, address module, bytes calldata initData) external payable;
    function changeRootValidator(
        bytes21 rootValidator,
        address hook,
        bytes calldata validatorData,
        bytes calldata hookData
    ) external payable;
    function upgradeTo(address impl) external payable;
    function execute(bytes32 mode, bytes calldata executionCalldata) external payable;
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
    function eip712Domain()
        external
        view
        returns (bytes1, string memory, string memory, uint256, address, bytes32, uint256[] memory);
    function permissionConfig(bytes4 pId) external view returns (PermissionConfig memory);
    function rootValidator() external view returns (bytes21);
    function currentNonce() external view returns (uint32);
}

interface IECDSAValidator {
    function ecdsaValidatorStorage(address wallet) external view returns (address owner);
}

contract FreeToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract Counter {
    uint256 public count;
    uint256 public received;

    function bump() external payable {
        count++;
        received += msg.value;
    }
}

/// @dev Tries to drive the wallet from outside: Kernel only accepts EntryPoint, self, or a root hook.
contract CallBack {
    function go(address wallet, bytes calldata data) external {
        (bool ok,) = wallet.call(data);
        require(ok, "callback rejected");
    }
}

/**
 * @dev Fork test against the real Kernel v3.1 deployment (Base Sepolia): Kernel factory and
 *      implementation, ZeroDev ECDSA validator (root), ZeroDev ECDSA signer (session key) and
 *      EntryPoint 0.7. The delegate key is enabled exactly like the ZeroDev SDK does it (enable
 *      mode, owner-signed Enable digest) with NoSelfCallPolicy as its only policy.
 *
 *      Skipped unless BASE_SEPOLIA_RPC_URL is set, e.g.
 *      BASE_SEPOLIA_RPC_URL=https://sepolia.base.org forge test --match-contract NoSelfCallPolicyKernelFork
 */
contract NoSelfCallPolicyKernelForkTest is Test {
    IEntryPointV07 internal constant EP = IEntryPointV07(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    IKernelFactory internal constant FACTORY = IKernelFactory(0xaac5D4240AF87249B3f71BC8E4A2cae074A3E419);
    address internal constant ECDSA_VALIDATOR = 0x845ADb2C711129d4f3966735eD98a9F09fC4cE57;
    address internal constant ECDSA_SIGNER = 0x6A6F069E2a08c2468e7724Ab3250CdBFBA14D4FF;
    bytes4 internal constant PID = 0xc0ffee01;
    bytes32 internal constant ENABLE_TYPE_HASH = 0xb17ab1224aca0d4255ef8161acaf2ac121b8faa32a4b2258c912cc5f8308c505;

    uint256 internal ownerKey = 0xA11CE;
    uint256 internal delegateKey = 0xB0B;
    address internal owner;
    address internal delegate;
    address payable internal bundler = payable(address(0xBEEF));

    IKernel internal wallet;
    NoSelfCallPolicy internal policy;
    FreeToken internal token;
    Counter internal counter;
    CallBack internal callback;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_SEPOLIA_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        owner = vm.addr(ownerKey);
        delegate = vm.addr(delegateKey);

        policy = new NoSelfCallPolicy();
        token = new FreeToken();
        counter = new Counter();
        callback = new CallBack();

        bytes memory init = abi.encodeCall(
            IKernel.initialize,
            (
                bytes21(abi.encodePacked(bytes1(0x01), ECDSA_VALIDATOR)),
                address(0),
                abi.encodePacked(owner),
                "",
                new bytes[](0)
            )
        );
        wallet = IKernel(FACTORY.createAccount(init, keccak256("no-self-call-policy-test")));
        vm.deal(address(wallet), 10 ether);
        token.mint(address(wallet), 1_000e6);

        // First user operation enables the delegate (enable mode) and makes an allowed call.
        _enableAndRun(_single(address(counter), 0, abi.encodeCall(Counter.bump, ())));
        assertEq(counter.count(), 1, "enable-mode op ran");
        PermissionConfig memory cfg = wallet.permissionConfig(PID);
        assertEq(cfg.signer, ECDSA_SIGNER);
        assertEq(cfg.policyData.length, 1);
        assertEq(address(uint160(bytes20(cfg.policyData[0] << 16))), address(policy));
    }

    // --- encoding helpers ------------------------------------------------------------------

    function _single(address target, uint256 value, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(IKernel.execute, (bytes32(0), abi.encodePacked(target, value, data)));
    }

    function _batch(Execution[] memory execs) internal pure returns (bytes memory) {
        return abi.encodeCall(IKernel.execute, (bytes32(bytes1(0x01)), abi.encode(execs)));
    }

    function _vId() internal pure returns (bytes21) {
        return bytes21(abi.encodePacked(bytes1(0x02), PID, bytes16(0)));
    }

    function _nonce(bytes1 mode) internal view returns (uint256) {
        uint192 key = uint192(bytes24(abi.encodePacked(mode, bytes1(0x02), PID, bytes16(0), bytes2(0))));
        return EP.getNonce(address(wallet), key);
    }

    function _enableData() internal view returns (bytes memory) {
        bytes[] memory entries = new bytes[](2);
        entries[0] = abi.encodePacked(bytes2(0), address(policy));
        entries[1] = abi.encodePacked(bytes2(0), ECDSA_SIGNER, delegate);
        return abi.encode(entries);
    }

    function _baseOp(uint256 nonce, bytes memory callData) internal view returns (PackedUserOperation memory op) {
        op.sender = address(wallet);
        op.nonce = nonce;
        op.callData = callData;
        op.accountGasLimits = bytes32((uint256(2_000_000) << 128) | uint256(2_000_000));
        op.preVerificationGas = 100_000;
        op.gasFees = bytes32((uint256(1 gwei) << 128) | uint256(1 gwei));
    }

    function _delegateSig(PackedUserOperation memory op) internal view returns (bytes memory) {
        bytes32 hash = EP.getUserOpHash(op);
        bytes32 ethHash = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", hash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(delegateKey, ethHash);
        return abi.encodePacked(bytes1(0xff), r, s, v);
    }

    function _enableDigest(bytes memory validatorData, bytes memory selectorData) internal view returns (bytes32) {
        (, string memory name, string memory version, uint256 chainId, address verifying,,) = wallet.eip712Domain();
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifying
            )
        );
        // Kernel signs over its currentNonce.
        uint32 currentNonce = wallet.currentNonce();
        bytes32 structHash = keccak256(
            abi.encode(
                ENABLE_TYPE_HASH,
                _vId(),
                currentNonce,
                address(0),
                keccak256(validatorData),
                keccak256(""),
                keccak256(selectorData)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _enableAndRun(bytes memory callData) internal {
        PackedUserOperation memory op = _baseOp(_nonce(0x01), callData);
        bytes memory validatorData = _enableData();
        bytes memory selectorData = abi.encodePacked(IKernel.execute.selector);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerKey, _enableDigest(validatorData, selectorData));
        bytes memory enableSig = abi.encodePacked(r, s, v);
        // The userOpHash covers the signature-less op, so sign before packing.
        bytes memory userOpSig = _delegateSig(op);
        op.signature =
            abi.encodePacked(address(0), abi.encode(validatorData, bytes(""), selectorData, enableSig, userOpSig));
        _handle(op);
    }

    function _handle(PackedUserOperation memory op) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        EP.handleOps(ops, bundler);
    }

    function _delegateOp(bytes memory callData) internal view returns (PackedUserOperation memory op) {
        op = _baseOp(_nonce(0x00), callData);
        op.signature = _delegateSig(op);
    }

    function _expectRejected(bytes memory callData) internal {
        PackedUserOperation memory op = _delegateOp(callData);
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        vm.expectRevert(); // EntryPoint FailedOpWithRevert(0, "AA23 reverted", PolicyFailed(0))
        EP.handleOps(ops, bundler);
    }

    // --- allowed ---------------------------------------------------------------------------

    function test_delegateCanCallAnyContractWithValue() public {
        _handle(_delegateOp(_single(address(counter), 1 ether, abi.encodeCall(Counter.bump, ()))));
        assertEq(counter.count(), 2);
        assertEq(counter.received(), 1 ether);
    }

    function test_delegateCanMoveFunds() public {
        address to = address(0xD00D);
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(address(token), 0, abi.encodeCall(FreeToken.transfer, (to, 250e6)));
        execs[1] = Execution(to, 0.5 ether, "");
        _handle(_delegateOp(_batch(execs)));
        assertEq(token.balanceOf(to), 250e6);
        assertEq(to.balance, 0.5 ether);
    }

    // --- rejected at validation ------------------------------------------------------------

    function test_cannotInstallAnotherDelegate() public {
        bytes21[] memory vIds = new bytes21[](1);
        vIds[0] = bytes21(abi.encodePacked(bytes1(0x02), bytes4(0xbadbad00), bytes16(0)));
        ValidationConfig[] memory configs = new ValidationConfig[](1);
        configs[0] = ValidationConfig(2, address(0));
        bytes[] memory data = new bytes[](1);
        data[0] = _enableData();
        bytes[] memory hooks = new bytes[](1);
        _expectRejected(
            _single(address(wallet), 0, abi.encodeCall(IKernel.installValidations, (vIds, configs, data, hooks)))
        );
    }

    function test_cannotInstallModuleChangeRootOrUpgrade() public {
        _expectRejected(_single(address(wallet), 0, abi.encodeCall(IKernel.installModule, (1, ECDSA_VALIDATOR, ""))));
        _expectRejected(
            _single(
                address(wallet),
                0,
                abi.encodeCall(
                    IKernel.changeRootValidator,
                    (
                        bytes21(abi.encodePacked(bytes1(0x01), ECDSA_VALIDATOR)),
                        address(0),
                        abi.encodePacked(delegate),
                        ""
                    )
                )
            )
        );
        _expectRejected(_single(address(wallet), 0, abi.encodeCall(IKernel.upgradeTo, (address(counter)))));
    }

    function test_cannotHideSelfCallInBatch() public {
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(address(counter), 0, abi.encodeCall(Counter.bump, ()));
        execs[1] = Execution(address(wallet), 0, abi.encodeCall(IKernel.upgradeTo, (address(counter))));
        _expectRejected(_batch(execs));
    }

    function test_cannotDelegatecall() public {
        _expectRejected(
            abi.encodeCall(
                IKernel.execute,
                (bytes32(bytes1(0xff)), abi.encodePacked(address(counter), abi.encodeCall(Counter.bump, ())))
            )
        );
    }

    function test_cannotRewriteRootValidatorOwner() public {
        // From the wallet, ECDSAValidator.onUninstall() then onInstall(newOwner) replaces the
        // owner (the deployed validator refuses onInstall while initialized): a takeover.
        uint256 snap = vm.snapshotState();
        vm.startPrank(address(wallet));
        (bool ok1,) = ECDSA_VALIDATOR.call(abi.encodeWithSignature("onUninstall(bytes)", ""));
        (bool ok2,) = ECDSA_VALIDATOR.call(abi.encodeWithSignature("onInstall(bytes)", abi.encodePacked(delegate)));
        vm.stopPrank();
        assertTrue(ok1 && ok2);
        assertEq(IECDSAValidator(ECDSA_VALIDATOR).ecdsaValidatorStorage(address(wallet)), delegate, "vector is real");
        vm.revertToState(snap);
        // The policy refuses it.
        _expectRejected(
            _single(ECDSA_VALIDATOR, 0, abi.encodeWithSignature("onInstall(bytes)", abi.encodePacked(delegate)))
        );
        _expectRejected(_single(ECDSA_VALIDATOR, 0, abi.encodeWithSignature("onUninstall(bytes)", "")));
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(ECDSA_VALIDATOR, 0, abi.encodeWithSignature("onUninstall(bytes)", ""));
        execs[1] =
            Execution(ECDSA_VALIDATOR, 0, abi.encodeWithSignature("onInstall(bytes)", abi.encodePacked(delegate)));
        _expectRejected(_batch(execs));
        assertEq(IECDSAValidator(ECDSA_VALIDATOR).ecdsaValidatorStorage(address(wallet)), owner);
    }

    function test_cannotUninstallItsOwnPolicyOrRewriteSigner() public {
        _expectRejected(
            _single(address(policy), 0, abi.encodeWithSignature("onUninstall(bytes)", abi.encodePacked(bytes32(PID))))
        );
        _expectRejected(
            _single(ECDSA_SIGNER, 0, abi.encodeWithSignature("onUninstall(bytes)", abi.encodePacked(bytes32(PID))))
        );
    }

    function test_cannotCallEntryPoint() public {
        _expectRejected(_single(address(EP), 0, abi.encodeWithSignature("withdrawTo(address,uint256)", delegate, 1)));
    }

    // --- allowed by the policy, stopped by Kernel ------------------------------------------

    function test_callbackIntoWalletIsRejectedByKernel() public {
        bytes21[] memory vIds = new bytes21[](1);
        vIds[0] = bytes21(abi.encodePacked(bytes1(0x02), bytes4(0xbadbad00), bytes16(0)));
        ValidationConfig[] memory configs = new ValidationConfig[](1);
        configs[0] = ValidationConfig(2, address(0));
        bytes[] memory data = new bytes[](1);
        data[0] = _enableData();
        bytes[] memory hooks = new bytes[](1);
        bytes memory install = abi.encodeCall(IKernel.installValidations, (vIds, configs, data, hooks));
        // Validation passes (target is CallBack), execution reverts: Kernel rejects the caller.
        _handle(_delegateOp(_single(address(callback), 0, abi.encodeCall(CallBack.go, (address(wallet), install)))));
        assertEq(wallet.permissionConfig(bytes4(0xbadbad00)).signer, address(0), "no new delegate");
        assertEq(IECDSAValidator(ECDSA_VALIDATOR).ecdsaValidatorStorage(address(wallet)), owner);
    }

    // --- signatures ------------------------------------------------------------------------

    function test_cannotSignErc1271() public {
        bytes32 hash = keccak256("permit");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(delegateKey, hash);
        bytes memory sig = abi.encodePacked(bytes1(0x02), PID, bytes1(0xff), r, s, v);
        vm.expectRevert(); // PolicyFailed(0)
        wallet.isValidSignature(hash, sig);
    }

    function test_rootValidatorUnchanged() public view {
        // Sanity: the owner (ECDSA validator) is still the root validator.
        assertEq(wallet.rootValidator(), bytes21(abi.encodePacked(bytes1(0x01), ECDSA_VALIDATOR)));
    }
}
