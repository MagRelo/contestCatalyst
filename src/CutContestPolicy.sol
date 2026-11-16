// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {LibRLP} from "solady/utils/LibRLP.sol";

/// @dev ERC-4337 v0.7 packed user operation (same layout as EntryPoint 0.7 / Kernel v3.1).
struct PackedUserOperation {
    address sender;
    uint256 nonce;
    bytes initCode;
    bytes callData;
    bytes32 accountGasLimits;
    uint256 preVerificationGas;
    bytes32 gasFees;
    bytes paymasterAndData;
    bytes signature;
}

/// @dev ERC-7579 execution (Kernel v3.1 `Execution`).
struct Execution {
    address target;
    uint256 value;
    bytes callData;
}

/**
 * @title CutContestPolicy
 * @notice Kernel v3.1 permission policy (ERC-7579 module type 5) for Cut delegate session keys.
 *         Deployed once by a ContestFactory, in its constructor; `factory` is that factory.
 *
 * A delegate user operation must be Kernel `execute(bytes32 mode, bytes executionCalldata)` with
 * call type SINGLE (0x00) or BATCH (0x01) and exec type DEFAULT (0x00) or TRY (0x01). Every
 * execution must have value 0 and be one of:
 *  (a) a call, with any selector, to a contest created by `factory`;
 *  (b) `approve(spender, amount)` on `paymentToken` where `spender` is a contest created by
 *      `factory` (exactly 68 bytes of call data, clean address word).
 * Nothing else: no other target (so no token `transfer`, no wallet self-call, no EntryPoint,
 * no module `onInstall`/`onUninstall`), no delegatecall/static call, no other Kernel entry
 * (`executeUserOp`, `executeFromExecutor`, ...). `checkSignaturePolicy` always fails, so the key
 * can never produce an ERC-1271 signature (no `permit`).
 *
 * How "created by factory" is checked without reading the factory's storage:
 * ERC-7562 (the ERC-4337 mempool rules) forbids the account's validation from reading storage of
 * another contract unless the slot is associated with the account (STO-021). A lookup like
 * `factory.isContest(target)` is not associated with the wallet, so bundlers would reject it.
 * Instead the factory deploys contests with CREATE, and the address of a CREATE is
 * `keccak256(rlp([factory, nonce]))`. The factory's nonce 1 is this policy; every later nonce is
 * a contest (the factory never creates anything else). So the user operation carries, in this
 * policy's signature slot (Kernel: `0x00 | uint64 length | data` before the `0xff` signer part),
 * one big-endian uint64 factory nonce per execution: the nonce of the target for (a), of the
 * spender for (b). The policy recomputes the address; only `factory` can deploy at it. Pure
 * computation, no storage outside this policy's own wallet-keyed `installed` flag.
 * A nonce the factory has not used yet maps to the address of a future Cut contest; calls to it
 * do nothing (value is 0) and an approval to it only ever benefits that future contest.
 */
contract CutContestPolicy {
    error AlreadyInitialized(address smartAccount);
    error NotInitialized(address smartAccount);

    uint256 internal constant MODULE_TYPE_POLICY = 5;
    uint256 internal constant VALIDATION_SUCCESS = 0;
    uint256 internal constant VALIDATION_FAILED = 1;

    /// @dev Kernel v3.1 `execute(bytes32,bytes)`.
    bytes4 internal constant EXECUTE_SELECTOR = 0xe9ae5c53;
    /// @dev ERC-20 `approve(address,uint256)`.
    bytes4 internal constant APPROVE_SELECTOR = 0x095ea7b3;

    bytes1 internal constant CALLTYPE_SINGLE = 0x00;
    bytes1 internal constant CALLTYPE_BATCH = 0x01;
    bytes1 internal constant EXECTYPE_DEFAULT = 0x00;
    bytes1 internal constant EXECTYPE_TRY = 0x01;

    /// @notice The factory's first contest nonce (nonce 1 deployed this policy).
    uint256 public constant FIRST_CONTEST_NONCE = 2;
    /// @notice Bytes of proof per execution (one big-endian uint64 factory nonce).
    uint256 public constant PROOF_BYTES_PER_EXECUTION = 8;

    /// @notice The ContestFactory that deployed this policy; contests are its CREATE addresses.
    address public immutable factory;
    /// @notice The only token a delegate may call, and only `approve` to a contest.
    address public immutable paymentToken;

    mapping(address wallet => uint256) public usedIds;
    mapping(bytes32 id => mapping(address wallet => bool)) public installed;

    constructor(address paymentToken_) {
        factory = msg.sender;
        paymentToken = paymentToken_;
    }

    // ---------------------------------------------------------------------------------------
    // ERC-7579 module lifecycle (Kernel prefixes the data with the 32-byte permission id)
    // ---------------------------------------------------------------------------------------

    function onInstall(bytes calldata data) external payable {
        bytes32 id = bytes32(data[0:32]);
        if (installed[id][msg.sender]) revert AlreadyInitialized(msg.sender);
        installed[id][msg.sender] = true;
        usedIds[msg.sender]++;
    }

    function onUninstall(bytes calldata data) external payable {
        bytes32 id = bytes32(data[0:32]);
        if (!installed[id][msg.sender]) revert NotInitialized(msg.sender);
        installed[id][msg.sender] = false;
        usedIds[msg.sender]--;
    }

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_POLICY;
    }

    function isInitialized(address wallet) external view returns (bool) {
        return usedIds[wallet] > 0;
    }

    // ---------------------------------------------------------------------------------------
    // Policy checks (called by the wallet; msg.sender is the wallet)
    // ---------------------------------------------------------------------------------------

    /// @dev `userOp.signature` is this policy's slot from the permission signature (the proof).
    function checkUserOpPolicy(bytes32 id, PackedUserOperation calldata userOp) external payable returns (uint256) {
        if (!installed[id][msg.sender]) return VALIDATION_FAILED;
        return isAllowedCallData(userOp.callData, userOp.signature) ? VALIDATION_SUCCESS : VALIDATION_FAILED;
    }

    /// @notice Always fails: a delegate key may not sign ERC-1271 messages for the wallet.
    function checkSignaturePolicy(bytes32, address, bytes32, bytes calldata) external pure returns (uint256) {
        return VALIDATION_FAILED;
    }

    /// @notice Address of the contest the factory created (or will create) at `nonce`.
    function contestAddress(uint256 nonce) public view returns (address) {
        return LibRLP.computeAddress(factory, nonce);
    }

    /**
     * @notice The rule, exposed for off-chain checks and tests.
     * @param callData The user operation call data.
     * @param proof One big-endian uint64 factory nonce per execution, in execution order.
     * @dev Decodes exactly as Kernel v3.1 does: `execute`'s ABI arguments relative to the call
     *      data, `ExecLib.decodeSingle` (packed target | value | callData) for SINGLE, and
     *      `ExecLib.decodeBatch` (abi-encoded `Execution[]`) for BATCH. Anything that does not
     *      decode inside `callData` is rejected (a malformed batch reverts, which also rejects
     *      the user operation).
     */
    function isAllowedCallData(bytes calldata callData, bytes calldata proof) public view returns (bool) {
        if (callData.length < 4 + 64) return false;
        if (bytes4(callData[0:4]) != EXECUTE_SELECTOR) return false;

        bytes calldata args = callData[4:];
        bytes32 mode = bytes32(args[0:32]);
        bytes1 callType = mode[0];
        bytes1 execType = mode[1];
        if (execType != EXECTYPE_DEFAULT && execType != EXECTYPE_TRY) return false;

        (bool ok, bytes calldata execData) = _bytesArg(args, 32);
        if (!ok) return false;

        if (callType == CALLTYPE_SINGLE) {
            if (execData.length < 52) return false;
            if (proof.length != PROOF_BYTES_PER_EXECUTION) return false;
            return _allowedCall(
                address(bytes20(execData[0:20])), uint256(bytes32(execData[20:52])), execData[52:], _nonceAt(proof, 0)
            );
        }
        if (callType == CALLTYPE_BATCH) {
            // Strict ABI decode inside `execData`; malformed input reverts (the op is rejected).
            Execution[] memory executions = abi.decode(execData, (Execution[]));
            if (executions.length == 0) return false;
            if (proof.length != executions.length * PROOF_BYTES_PER_EXECUTION) return false;
            for (uint256 i = 0; i < executions.length; i++) {
                if (!_allowedCallMemory(
                        executions[i].target, executions[i].value, executions[i].callData, _nonceAt(proof, i)
                    )) {
                    return false;
                }
            }
            return true;
        }
        // DELEGATECALL (0xff), STATIC (0xfe) and anything else.
        return false;
    }

    /// @notice One execution against the rule, given its factory nonce.
    function isAllowedCall(address target, uint256 value, bytes calldata data, uint256 nonce)
        external
        view
        returns (bool)
    {
        return _allowedCall(target, value, data, nonce);
    }

    // ---------------------------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------------------------

    function _allowedCall(address target, uint256 value, bytes calldata data, uint256 nonce)
        internal
        view
        returns (bool)
    {
        bytes4 selector;
        uint256 spenderWord;
        if (data.length >= 4) selector = bytes4(data[0:4]);
        if (data.length >= 36) spenderWord = uint256(bytes32(data[4:36]));
        return _allowed(target, value, data.length, selector, spenderWord, nonce);
    }

    function _allowedCallMemory(address target, uint256 value, bytes memory data, uint256 nonce)
        internal
        view
        returns (bool)
    {
        bytes4 selector;
        uint256 spenderWord;
        if (data.length >= 4) {
            assembly {
                selector := mload(add(data, 32))
            }
        }
        if (data.length >= 36) {
            assembly {
                spenderWord := mload(add(data, 36))
            }
        }
        return _allowed(target, value, data.length, selector, spenderWord, nonce);
    }

    function _allowed(
        address target,
        uint256 value,
        uint256 dataLength,
        bytes4 selector,
        uint256 spenderWord,
        uint256 nonce
    ) internal view returns (bool) {
        if (value != 0) return false;
        if (nonce < FIRST_CONTEST_NONCE) return false;
        address contest = contestAddress(nonce);
        // (a) any call to a factory contest.
        if (target == contest) return true;
        // (b) paymentToken.approve(contest, amount), exact length, clean address word.
        if (target != paymentToken) return false;
        if (dataLength != 68 || selector != APPROVE_SELECTOR) return false;
        if (spenderWord >> 160 != 0) return false;
        return address(uint160(spenderWord)) == contest;
    }

    function _nonceAt(bytes calldata proof, uint256 i) internal pure returns (uint256) {
        uint256 start = i * PROOF_BYTES_PER_EXECUTION;
        return uint256(uint64(bytes8(proof[start:start + PROOF_BYTES_PER_EXECUTION])));
    }

    /// @dev ABI `bytes` argument at head position `head` of `args`, bounds-checked inside `args`.
    function _bytesArg(bytes calldata args, uint256 head) internal pure returns (bool, bytes calldata out) {
        out = args[0:0];
        if (args.length < head + 32) return (false, out);
        uint256 offset = uint256(bytes32(args[head:head + 32]));
        if (offset > args.length || args.length - offset < 32) return (false, out);
        uint256 length = uint256(bytes32(args[offset:offset + 32]));
        if (length > args.length - offset - 32) return (false, out);
        return (true, args[offset + 32:offset + 32 + length]);
    }
}
