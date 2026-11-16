// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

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
 * @title NoSelfCallPolicy
 * @notice Kernel v3.1 permission policy (ERC-7579 module type 5) for Cut delegate session keys.
 *
 * A delegate may make any plain call, with any value, to any contract, EXCEPT calls that could
 * change who controls the wallet:
 *  - the top-level user operation must be Kernel `execute(bytes32 mode, bytes executionCalldata)`
 *    with call type SINGLE (0x00) or BATCH (0x01) and exec type DEFAULT (0x00) or TRY (0x01).
 *    DELEGATECALL, STATIC, any other mode, `executeUserOp`, `executeFromExecutor`, and every other
 *    wallet function are rejected.
 *  - no execution may target the wallet itself (`installValidations`, `installModule`,
 *    `changeRootValidator`, `upgradeTo`, `uninstallValidation`, `invalidateNonce`, nested
 *    `execute`, fallbacks, ...).
 *  - no execution may target the ERC-4337 EntryPoint v0.7.
 *  - no execution may call `onInstall(bytes)` or `onUninstall(bytes)` on any contract. ERC-7579
 *    modules key their state by `msg.sender`, so a call from the wallet to a module's
 *    `onInstall`/`onUninstall` rewrites that wallet's module state. For example the ZeroDev
 *    ECDSA validator's `onInstall(newOwner)` would replace the wallet owner.
 *
 * `checkSignaturePolicy` always fails, so the delegate key can never produce an ERC-1271
 * signature for the wallet (no `permit`, no off-chain approvals, no enable signatures).
 *
 * The policy holds no per-permission configuration; it only records that it is installed for
 * (permission id, wallet) so Kernel's module lifecycle works.
 */
contract NoSelfCallPolicy {
    error AlreadyInitialized(address smartAccount);
    error NotInitialized(address smartAccount);

    uint256 internal constant MODULE_TYPE_POLICY = 5;
    uint256 internal constant VALIDATION_SUCCESS = 0;
    uint256 internal constant VALIDATION_FAILED = 1;

    /// @dev Kernel v3.1 `execute(bytes32,bytes)`.
    bytes4 internal constant EXECUTE_SELECTOR = 0xe9ae5c53;
    /// @dev ERC-7579 `onInstall(bytes)` / `onUninstall(bytes)`.
    bytes4 internal constant ON_INSTALL_SELECTOR = 0x6d61fe70;
    bytes4 internal constant ON_UNINSTALL_SELECTOR = 0x8a91b0e3;

    bytes1 internal constant CALLTYPE_SINGLE = 0x00;
    bytes1 internal constant CALLTYPE_BATCH = 0x01;
    bytes1 internal constant EXECTYPE_DEFAULT = 0x00;
    bytes1 internal constant EXECTYPE_TRY = 0x01;

    /// @notice ERC-4337 EntryPoint v0.7 (Kernel v3.1).
    address public constant ENTRY_POINT_V07 = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;

    mapping(address wallet => uint256) public usedIds;
    mapping(bytes32 id => mapping(address wallet => bool)) public installed;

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

    function checkUserOpPolicy(bytes32 id, PackedUserOperation calldata userOp) external payable returns (uint256) {
        if (!installed[id][msg.sender]) return VALIDATION_FAILED;
        return isAllowedCallData(msg.sender, userOp.sender, userOp.callData) ? VALIDATION_SUCCESS : VALIDATION_FAILED;
    }

    /// @notice Always fails: a delegate key may not sign ERC-1271 messages for the wallet.
    function checkSignaturePolicy(bytes32, address, bytes32, bytes calldata) external pure returns (uint256) {
        return VALIDATION_FAILED;
    }

    /**
     * @notice The user operation call-data rule, exposed for off-chain checks and tests.
     * @dev Decodes exactly as Kernel v3.1 does: `execute`'s ABI arguments relative to the call
     *      data, `ExecLib.decodeSingle` (packed target | value | callData) for SINGLE, and
     *      `ExecLib.decodeBatch` (abi-encoded `Execution[]`) for BATCH. Anything that does not
     *      decode inside `callData` is rejected (a malformed batch reverts, which also rejects
     *      the user operation).
     */
    function isAllowedCallData(address wallet, address sender, bytes calldata callData) public pure returns (bool) {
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
            address target = address(bytes20(execData[0:20]));
            return _allowedCall(wallet, sender, target, execData[52:]);
        }
        if (callType == CALLTYPE_BATCH) {
            // Strict ABI decode inside `execData`; malformed input reverts (the op is rejected).
            Execution[] memory executions = abi.decode(execData, (Execution[]));
            for (uint256 i = 0; i < executions.length; i++) {
                if (!_allowedCallMemory(wallet, sender, executions[i].target, executions[i].callData)) {
                    return false;
                }
            }
            return true;
        }
        // DELEGATECALL (0xff), STATIC (0xfe) and anything else.
        return false;
    }

    // ---------------------------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------------------------

    function _allowedCall(address wallet, address sender, address target, bytes calldata data)
        internal
        pure
        returns (bool)
    {
        if (target == wallet || target == sender || target == ENTRY_POINT_V07) return false;
        if (data.length >= 4) {
            bytes4 selector = bytes4(data[0:4]);
            if (selector == ON_INSTALL_SELECTOR || selector == ON_UNINSTALL_SELECTOR) return false;
        }
        return true;
    }

    function _allowedCallMemory(address wallet, address sender, address target, bytes memory data)
        internal
        pure
        returns (bool)
    {
        if (target == wallet || target == sender || target == ENTRY_POINT_V07) return false;
        if (data.length >= 4) {
            bytes4 selector;
            assembly {
                selector := mload(add(data, 32))
            }
            if (selector == ON_INSTALL_SELECTOR || selector == ON_UNINSTALL_SELECTOR) return false;
        }
        return true;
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
