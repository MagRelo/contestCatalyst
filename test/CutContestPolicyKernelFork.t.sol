// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "forge-std/Vm.sol";
import "solmate/tokens/ERC20.sol";
import "./helpers/ReferralTestHarness.sol";
import {CutContestPolicy, PackedUserOperation, Execution} from "../src/CutContestPolicy.sol";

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
    function validateUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash, uint256 missingAccountFunds)
        external
        payable
        returns (uint256);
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

contract ForkUSDC is ERC20 {
    constructor() ERC20("Fork USDC", "fUSDC", 6) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract Counter {
    uint256 public count;

    function bump() external payable {
        count++;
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
 *      EntryPoint 0.7, with a fresh ContestFactory (which deploys CutContestPolicy) on the fork.
 *      The delegate key is enabled exactly like the ZeroDev SDK does it (enable mode, owner-signed
 *      Enable digest) with CutContestPolicy as its only policy. The policy's proof (one uint64
 *      factory nonce per execution) rides in the policy's signature slot:
 *      `0x00 | uint64 length | proof | 0xff | ecdsa signature`.
 *
 *      Also checks the validation phase against the ERC-7562 storage and opcode rules for an
 *      unstaked account, by tracing `validateUserOp` opcode by opcode.
 *
 *      Skipped unless BASE_SEPOLIA_RPC_URL is set, e.g.
 *      BASE_SEPOLIA_RPC_URL=https://sepolia.base.org forge test --match-contract CutContestPolicyKernelFork -vvv
 *      (the `test_erc7562_*` tests need -vvv: Foundry only records debug traces with a tracer on).
 */
contract CutContestPolicyKernelForkTest is ReferralTestHarness {
    IEntryPointV07 internal constant EP = IEntryPointV07(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    IKernelFactory internal constant KERNEL_FACTORY = IKernelFactory(0xaac5D4240AF87249B3f71BC8E4A2cae074A3E419);
    address internal constant ECDSA_VALIDATOR = 0x845ADb2C711129d4f3966735eD98a9F09fC4cE57;
    address internal constant ECDSA_SIGNER = 0x6A6F069E2a08c2468e7724Ab3250CdBFBA14D4FF;
    bytes4 internal constant PID = 0xc0ffee01;
    bytes32 internal constant ENABLE_TYPE_HASH = 0xb17ab1224aca0d4255ef8161acaf2ac121b8faa32a4b2258c912cc5f8308c505;
    uint256 internal constant DEPOSIT = 10e6;

    uint256 internal ownerKey = 0xA11CE;
    uint256 internal delegateKey = 0xB0B;
    address internal owner;
    address internal delegate;
    address internal attacker = address(0xBAD);
    address payable internal bundler = payable(address(0xBEEF));

    IKernel internal wallet;
    CutContestPolicy internal policy;
    ForkUSDC internal usdc;
    address internal contestA; // factory nonce 2
    uint64 internal constant NONCE_A = 2;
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

        usdc = new ForkUSDC();
        _initReferralInfra(address(usdc), address(0x0FE));
        policy = CutContestPolicy(factory.delegatePolicy());
        contestA = factory.createContest(DEPOSIT, REFERRAL_NETWORK_BPS, block.timestamp + 30 days, 0);
        assertEq(policy.contestAddress(NONCE_A), contestA);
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
        wallet = IKernel(KERNEL_FACTORY.createAccount(init, keccak256("cut-contest-policy-test")));
        vm.deal(address(wallet), 10 ether);
        usdc.mint(address(wallet), 1_000e6);

        // First user operation enables the delegate (enable mode) and approves contest A.
        _handle(_enableOp(_single(address(usdc), 0, _approve(contestA, DEPOSIT)), _p(NONCE_A)));
        assertEq(usdc.allowance(address(wallet), contestA), DEPOSIT, "enable-mode op ran");
        PermissionConfig memory cfg = wallet.permissionConfig(PID);
        assertEq(cfg.signer, ECDSA_SIGNER);
        assertEq(cfg.policyData.length, 1);
        assertEq(address(uint160(bytes20(cfg.policyData[0] << 16))), address(policy));
        assertEq(bytes2(cfg.policyData[0]), bytes2(0), "policy flag 0x0000");
    }

    // --- encoding helpers ------------------------------------------------------------------

    function _single(address target, uint256 value, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(IKernel.execute, (bytes32(0), abi.encodePacked(target, value, data)));
    }

    function _batch(Execution[] memory execs) internal pure returns (bytes memory) {
        return abi.encodeCall(IKernel.execute, (bytes32(bytes1(0x01)), abi.encode(execs)));
    }

    function _approve(address spender, uint256 amount) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("approve(address,uint256)", spender, amount);
    }

    function _join(uint256 entryId) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("addPrimaryPosition(uint256,bytes32[])", entryId, new bytes32[](0));
    }

    function _p(uint64 n) internal pure returns (bytes memory) {
        return abi.encodePacked(n);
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

    /// @dev Permission signature: policy 0's slot (the proof), then `0xff | ecdsa`.
    function _permissionSig(PackedUserOperation memory op, bytes memory proof) internal view returns (bytes memory) {
        bytes32 hash = EP.getUserOpHash(op);
        bytes32 ethHash = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", hash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(delegateKey, ethHash);
        bytes memory signerPart = abi.encodePacked(bytes1(0xff), r, s, v);
        if (proof.length == 0) return signerPart;
        return abi.encodePacked(bytes1(0x00), uint64(proof.length), proof, signerPart);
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
        bytes32 structHash = keccak256(
            abi.encode(
                ENABLE_TYPE_HASH,
                _vId(),
                wallet.currentNonce(),
                address(0),
                keccak256(validatorData),
                keccak256(""),
                keccak256(selectorData)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _enableOp(bytes memory callData, bytes memory proof)
        internal
        view
        returns (PackedUserOperation memory op)
    {
        op = _baseOp(_nonce(0x01), callData);
        bytes memory validatorData = _enableData();
        bytes memory selectorData = abi.encodePacked(IKernel.execute.selector);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerKey, _enableDigest(validatorData, selectorData));
        bytes memory enableSig = abi.encodePacked(r, s, v);
        // The userOpHash covers the signature-less op, so sign before packing.
        bytes memory userOpSig = _permissionSig(op, proof);
        op.signature =
            abi.encodePacked(address(0), abi.encode(validatorData, bytes(""), selectorData, enableSig, userOpSig));
    }

    function _handle(PackedUserOperation memory op) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        EP.handleOps(ops, bundler);
    }

    function _delegateOp(bytes memory callData, bytes memory proof)
        internal
        view
        returns (PackedUserOperation memory op)
    {
        op = _baseOp(_nonce(0x00), callData);
        op.signature = _permissionSig(op, proof);
    }

    function _expectRejected(bytes memory callData, bytes memory proof) internal {
        PackedUserOperation memory op = _delegateOp(callData, proof);
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        vm.expectRevert(); // EntryPoint FailedOpWithRevert(0, "AA23 reverted", PolicyFailed(0))
        EP.handleOps(ops, bundler);
    }

    // --- allowed ---------------------------------------------------------------------------

    function test_delegateJoinsAndLeavesAContest() public {
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(address(usdc), 0, _approve(contestA, DEPOSIT));
        execs[1] = Execution(contestA, 0, _join(42));
        uint256 before = usdc.balanceOf(address(wallet));
        _handle(_delegateOp(_batch(execs), abi.encodePacked(NONCE_A, NONCE_A)));
        assertEq(usdc.balanceOf(address(wallet)), before - DEPOSIT, "joined");
        assertEq(usdc.balanceOf(contestA), DEPOSIT);
        _handle(
            _delegateOp(
                _single(contestA, 0, abi.encodeWithSignature("removePrimaryPosition(uint256)", 42)), _p(NONCE_A)
            )
        );
        assertEq(usdc.balanceOf(address(wallet)), before, "left, refunded");
    }

    function test_delegateCanUseAContestCreatedAfterTheGrant() public {
        address later = factory.createContest(DEPOSIT, REFERRAL_NETWORK_BPS, block.timestamp + 30 days, 0);
        uint64 nonceLater = uint64(factory.contestNonce(1));
        assertEq(policy.contestAddress(nonceLater), later);
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(address(usdc), 0, _approve(later, DEPOSIT));
        execs[1] = Execution(later, 0, _join(7));
        _handle(_delegateOp(_batch(execs), abi.encodePacked(nonceLater, nonceLater)));
        assertEq(usdc.balanceOf(later), DEPOSIT);
    }

    // --- rejected at validation ------------------------------------------------------------

    function test_cannotTransferTokens() public {
        _expectRejected(
            _single(address(usdc), 0, abi.encodeWithSignature("transfer(address,uint256)", attacker, 1)), _p(NONCE_A)
        );
        _expectRejected(
            _single(address(usdc), 0, abi.encodeWithSignature("transfer(address,uint256)", contestA, 1)), _p(NONCE_A)
        );
        _expectRejected(_single(attacker, 0, ""), _p(NONCE_A));
        assertEq(usdc.balanceOf(attacker), 0);
    }

    function test_cannotApproveANonContest() public {
        _expectRejected(_single(address(usdc), 0, _approve(attacker, type(uint256).max)), _p(NONCE_A));
        _expectRejected(_single(address(usdc), 0, _approve(address(policy), 1)), _p(1));
        assertEq(usdc.allowance(address(wallet), attacker), 0);
    }

    function test_cannotSendEthEvenToAContest() public {
        _expectRejected(_single(contestA, 1, ""), _p(NONCE_A));
        _expectRejected(_single(attacker, 1 ether, ""), _p(NONCE_A));
    }

    function test_needsTheProof() public {
        _expectRejected(_single(contestA, 0, _join(1)), "");
        _expectRejected(_single(contestA, 0, _join(1)), _p(NONCE_A + 1));
    }

    function test_cannotInstallAnotherDelegate() public {
        bytes21[] memory vIds = new bytes21[](1);
        vIds[0] = bytes21(abi.encodePacked(bytes1(0x02), bytes4(0xbadbad00), bytes16(0)));
        ValidationConfig[] memory configs = new ValidationConfig[](1);
        configs[0] = ValidationConfig(2, address(0));
        bytes[] memory data = new bytes[](1);
        data[0] = _enableData();
        bytes[] memory hooks = new bytes[](1);
        _expectRejected(
            _single(address(wallet), 0, abi.encodeCall(IKernel.installValidations, (vIds, configs, data, hooks))),
            _p(NONCE_A)
        );
    }

    function test_cannotInstallModuleChangeRootOrUpgrade() public {
        _expectRejected(
            _single(address(wallet), 0, abi.encodeCall(IKernel.installModule, (1, ECDSA_VALIDATOR, ""))), _p(NONCE_A)
        );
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
            ),
            _p(NONCE_A)
        );
        _expectRejected(_single(address(wallet), 0, abi.encodeCall(IKernel.upgradeTo, (address(counter)))), _p(NONCE_A));
    }

    function test_cannotHideABadCallInABatch() public {
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(contestA, 0, _join(3));
        execs[1] = Execution(address(wallet), 0, abi.encodeCall(IKernel.upgradeTo, (address(counter))));
        _expectRejected(_batch(execs), abi.encodePacked(NONCE_A, NONCE_A));
    }

    function test_cannotDelegatecall() public {
        _expectRejected(
            abi.encodeCall(IKernel.execute, (bytes32(bytes1(0xff)), abi.encodePacked(contestA, _join(1)))), _p(NONCE_A)
        );
    }

    function test_cannotRewriteRootValidatorOwner() public {
        // From the wallet, ECDSAValidator.onUninstall() then onInstall(newOwner) replaces the owner.
        uint256 snap = vm.snapshotState();
        vm.startPrank(address(wallet));
        (bool ok1,) = ECDSA_VALIDATOR.call(abi.encodeWithSignature("onUninstall(bytes)", ""));
        (bool ok2,) = ECDSA_VALIDATOR.call(abi.encodeWithSignature("onInstall(bytes)", abi.encodePacked(delegate)));
        vm.stopPrank();
        assertTrue(ok1 && ok2);
        assertEq(IECDSAValidator(ECDSA_VALIDATOR).ecdsaValidatorStorage(address(wallet)), delegate, "vector is real");
        vm.revertToState(snap);
        _expectRejected(_single(ECDSA_VALIDATOR, 0, abi.encodeWithSignature("onUninstall(bytes)", "")), _p(NONCE_A));
        _expectRejected(
            _single(address(policy), 0, abi.encodeWithSignature("onUninstall(bytes)", abi.encodePacked(bytes32(PID)))),
            _p(1)
        );
        assertEq(IECDSAValidator(ECDSA_VALIDATOR).ecdsaValidatorStorage(address(wallet)), owner);
    }

    function test_cannotCallEntryPointOrCallback() public {
        _expectRejected(
            _single(address(EP), 0, abi.encodeWithSignature("withdrawTo(address,uint256)", delegate, 1)), _p(NONCE_A)
        );
        _expectRejected(_single(address(callback), 0, abi.encodeCall(CallBack.go, (address(wallet), ""))), _p(NONCE_A));
    }

    function test_cannotSignErc1271() public {
        bytes32 hash = keccak256("permit");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(delegateKey, hash);
        bytes memory sig = abi.encodePacked(bytes1(0x02), PID, bytes1(0xff), r, s, v);
        vm.expectRevert(); // PolicyFailed(0)
        wallet.isValidSignature(hash, sig);
    }

    // --- ERC-7562 validation rules -----------------------------------------------------------

    struct Violation {
        uint8 opcode;
        address where;
        uint256 slot;
    }

    /// @dev Trace `validateUserOp` and check ERC-7562 for an unstaked, already-deployed account:
    ///      STO-010 own storage; STO-021 associated storage (slot == A, or keccak(A||x)+n, n<=128)
    ///      elsewhere; OP-011 banned opcodes; OP-012 GAS only before *CALL; OP-080 no BALANCE.
    function _validationViolations(PackedUserOperation memory op) internal returns (uint256 count, uint256 sloads) {
        bytes32 hash = EP.getUserOpHash(op);
        vm.startDebugTraceRecording();
        vm.prank(address(EP));
        uint256 vd = wallet.validateUserOp(op, hash, 0);
        Vm.DebugStep[] memory steps = vm.stopAndReturnDebugTraceRecording();
        assertEq(uint160(vd), 0, "validation succeeded");
        return _classify(steps, address(wallet));
    }

    function _classify(Vm.DebugStep[] memory steps, address account) internal returns (uint256 count, uint256 sloads) {
        bytes32 a = bytes32(uint256(uint160(account)));
        bytes32[] memory bases = new bytes32[](steps.length);
        uint256 nBases;
        for (uint256 i = 0; i < steps.length; i++) {
            Vm.DebugStep memory st = steps[i];
            // Only the traced call itself, not this test contract around it.
            if (st.contractAddr == address(this)) continue;
            uint8 opc = st.opcode;
            if (opc == 0x20 && st.memoryInput.length >= 32) {
                bytes memory m = st.memoryInput;
                bytes32 first;
                assembly {
                    first := mload(add(m, 32))
                }
                if (first == a) bases[nBases++] = keccak256(m);
                continue;
            }
            if (opc == 0x54 || opc == 0x55 || opc == 0x5c || opc == 0x5d) {
                uint256 slot = st.stack[0];
                sloads++;
                if (st.contractAddr == account) {
                    emit log_named_uint("account storage slot", slot); // STO-010
                    continue;
                }
                if (bytes32(slot) == a) continue;
                bool assoc;
                for (uint256 j = 0; j < nBases; j++) {
                    uint256 b = uint256(bases[j]);
                    if (slot >= b && slot - b <= 128) {
                        assoc = true;
                        break;
                    }
                }
                if (assoc) {
                    emit log_named_address("associated storage of the account read in", st.contractAddr);
                } else {
                    count++;
                    emit log_named_address("ERC-7562 storage violation at", st.contractAddr);
                    emit log_named_uint("  slot", slot);
                }
                continue;
            }
            bool banned = opc == 0x32 || opc == 0x3A || (opc >= 0x40 && opc <= 0x45) || opc == 0x48 || opc == 0x49
                || opc == 0x4A || opc == 0xF0 || opc == 0xFF || opc == 0x31 || opc == 0x47;
            if (opc == 0x5A) {
                uint8 next = i + 1 < steps.length ? steps[i + 1].opcode : 0;
                banned = !(next == 0xF1 || next == 0xF2 || next == 0xF4 || next == 0xFA);
            }
            if (banned) {
                count++;
                emit log_named_uint("ERC-7562 opcode violation", opc);
                emit log_named_address("  in", st.contractAddr);
            }
        }
    }

    function test_erc7562_validationOfADelegateJoinIsCompliant() public {
        Execution[] memory execs = new Execution[](2);
        execs[0] = Execution(address(usdc), 0, _approve(contestA, DEPOSIT));
        execs[1] = Execution(contestA, 0, _join(42));
        PackedUserOperation memory op = _delegateOp(_batch(execs), abi.encodePacked(NONCE_A, NONCE_A));
        (uint256 violations, uint256 sloads) = _validationViolations(op);
        assertGt(sloads, 0, "trace captured storage access");
        assertEq(violations, 0, "ERC-7562 compliant");
    }

    function test_erc7562_enableModeValidationIsCompliant() public {
        // A second permission id, enabled in the same way as setUp, traced this time.
        PackedUserOperation memory op = _baseOp(0, _single(contestA, 0, _join(5)));
        uint192 key =
            uint192(bytes24(abi.encodePacked(bytes1(0x01), bytes1(0x02), bytes4(0xc0ffee02), bytes16(0), bytes2(0))));
        op.nonce = EP.getNonce(address(wallet), key);
        bytes[] memory entries = new bytes[](2);
        entries[0] = abi.encodePacked(bytes2(0), address(policy));
        entries[1] = abi.encodePacked(bytes2(0), ECDSA_SIGNER, delegate);
        bytes memory validatorData = abi.encode(entries);
        bytes memory selectorData = abi.encodePacked(IKernel.execute.selector);
        bytes32 digest = _enableDigestFor(
            bytes21(abi.encodePacked(bytes1(0x02), bytes4(0xc0ffee02), bytes16(0))), validatorData, selectorData
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerKey, digest);
        op.signature = abi.encodePacked(
            address(0),
            abi.encode(
                validatorData, bytes(""), selectorData, abi.encodePacked(r, s, v), _permissionSig(op, _p(NONCE_A))
            )
        );
        (uint256 violations, uint256 sloads) = _validationViolations(op);
        assertGt(sloads, 0);
        assertEq(violations, 0, "ERC-7562 compliant (enable mode, deployed account)");
    }

    function _enableDigestFor(bytes21 vId, bytes memory validatorData, bytes memory selectorData)
        internal
        view
        returns (bytes32)
    {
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
        bytes32 structHash = keccak256(
            abi.encode(
                ENABLE_TYPE_HASH,
                vId,
                wallet.currentNonce(),
                address(0),
                keccak256(validatorData),
                keccak256(""),
                keccak256(selectorData)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    /// @dev The design we did not use: asking the factory `isContest(target)` during validation
    ///      reads the factory's storage at keccak(target||slot), which is not associated with the
    ///      account, so a spec-compliant bundler rejects the user operation (STO-021).
    function test_erc7562_factoryLookupWouldBeRejected() public {
        vm.startDebugTraceRecording();
        vm.prank(address(wallet));
        bool isC = factory.isContest(contestA);
        Vm.DebugStep[] memory steps = vm.stopAndReturnDebugTraceRecording();
        assertTrue(isC);
        (uint256 violations,) = _classify(steps, address(wallet));
        assertGt(violations, 0, "non-associated storage read");
    }
}
