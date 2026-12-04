// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/// @title Clearinghouse
/// @notice Reactive contract that approves or refuses every spend an AI agent requests,
///         on any chain, before the money moves.
/// @dev    It holds the one thing no single-chain vault can hold: the agent's policy and
///         running total across all chains. Each `SpendRequested` log is checked against
///           1. a shared recipient allowlist, and
///           2. a rolling budget summed over every chain.
///         Pass: a `release` callback goes back to the requesting vault.
///         Fail: that request is denied and every vault on every chain is locked.
///         Because clearance is in the payment path, its latency is the product: at ~1s
///         blocks an agent waits about as long as for a card authorisation.
contract Clearinghouse is AbstractReactive {
    error NotOwner();
    error AlreadyRegistered();

    event VaultRegistered(uint256 indexed chainId, address indexed vault);
    event Cleared(uint256 indexed chainId, address indexed vault, uint256 indexed id, address to, uint256 amount, uint256 windowSpent);
    event Refused(uint256 indexed chainId, address indexed vault, uint256 indexed id, address to, uint256 amount, uint256 reason);
    event Rearmed();

    struct Vault {
        uint256 chainId;
        address addr;
    }

    uint256 public constant REASON_RECIPIENT = 1;
    uint256 public constant REASON_BUDGET = 2;
    uint256 public constant REASON_LOCKED = 3;

    /// @dev keccak256("SpendRequested(uint256,address,address,uint256)")
    uint256 public constant REQUEST_TOPIC_0 = uint256(keccak256("SpendRequested(uint256,address,address,uint256)"));
    uint64 private constant CALLBACK_GAS_LIMIT = 300000;

    address public immutable owner;

    Vault[] public vaults;
    mapping(uint256 chainId => mapping(address vault => bool)) public isVault;
    mapping(address recipient => bool) public allowed;

    /// @notice Rolling budget in token base units, summed across every token and chain.
    ///         A production version would price tokens; the demo uses same-decimals test tokens.
    uint256 public budget;
    uint256 public windowSeconds;
    uint256 public windowStart;
    uint256 public windowSpent;

    /// @notice Set on the first refusal. While set, every request is refused.
    bool public locked;
    uint256 public clearedCount;
    uint256 public refusedCount;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(uint256 budget_, uint256 windowSeconds_, address[] memory allowed_) payable {
        owner = msg.sender;
        budget = budget_;
        windowSeconds = windowSeconds_;
        for (uint256 i = 0; i < allowed_.length; i++) {
            allowed[allowed_[i]] = true;
        }
    }

    // ---- owner setup -------------------------------------------------------

    /// @notice Start clearing for a vault. Deploy the vault with this contract as its callback sender.
    function addVault(uint256 chainId_, address vault_) external onlyOwner {
        if (isVault[chainId_][vault_]) revert AlreadyRegistered();
        isVault[chainId_][vault_] = true;
        vaults.push(Vault(chainId_, vault_));
        SYSTEM.subscribe(chainId_, vault_, REQUEST_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit VaultRegistered(chainId_, vault_);
    }

    function setAllowed(address recipient_, bool ok_) external onlyOwner {
        allowed[recipient_] = ok_;
    }

    function setBudget(uint256 budget_, uint256 windowSeconds_) external onlyOwner {
        budget = budget_;
        windowSeconds = windowSeconds_;
    }

    /// @notice Resume clearing after the owner has investigated. Vaults are unlocked on their own chains.
    function rearm() external payable onlyOwner {
        locked = false;
        windowStart = block.timestamp;
        windowSpent = 0;
        _coverDebt();
        emit Rearmed();
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }

    // ---- reactive entry point ----------------------------------------------

    /// @inheritdoc IReactive
    function react(LogRecord memory log_) external onlySystem {
        // Ignore anything that is not a 4-topic SpendRequested log from a registered vault.
        if (log_.topic0 != REQUEST_TOPIC_0 || log_.opCode != 4) return;
        if (!isVault[log_.chainId][log_.contractAddress]) return;

        uint256 id = log_.topic1;
        address to = address(uint160(log_.topic3));
        uint256 amount = abi.decode(log_.data, (uint256));

        if (block.timestamp >= windowStart + windowSeconds) {
            windowStart = block.timestamp;
            windowSpent = 0;
        }

        uint256 reason;
        if (locked) {
            reason = REASON_LOCKED;
        } else if (!allowed[to]) {
            reason = REASON_RECIPIENT;
        } else if (windowSpent + amount > budget) {
            reason = REASON_BUDGET;
        }

        if (reason == 0) {
            windowSpent += amount;
            clearedCount++;
            emit Cleared(log_.chainId, log_.contractAddress, id, to, amount, windowSpent);
            // First payload argument is a placeholder: Reactive Network overwrites it with this contract's address.
            _callback(log_.chainId, log_.contractAddress, abi.encodeWithSignature("release(address,uint256)", address(0), id));
            return;
        }

        refusedCount++;
        emit Refused(log_.chainId, log_.contractAddress, id, to, amount, reason);
        _callback(
            log_.chainId,
            log_.contractAddress,
            abi.encodeWithSignature("deny(address,uint256,uint256)", address(0), id, reason)
        );

        if (locked) return;
        locked = true;
        // One refusal anywhere closes the agent's window everywhere.
        bytes memory lockPayload =
            abi.encodeWithSignature("lock(address,uint256,uint256)", address(0), log_.chainId, reason);
        uint256 n = vaults.length;
        for (uint256 i = 0; i < n; i++) {
            _callback(vaults[i].chainId, vaults[i].addr, lockPayload);
        }
    }

    function _callback(uint256 chainId_, address recipient_, bytes memory payload_) internal {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: chainId_,
                recipient: recipient_,
                gasLimit: CALLBACK_GAS_LIMIT,
                payload: payload_
            })
        );
    }
}
