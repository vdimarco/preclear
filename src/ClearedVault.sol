// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

interface IERC20Like {
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title ClearedVault
/// @notice Holds an owner's tokens on one chain for an AI agent. The agent cannot move
///         funds. It can only *request* a spend. Tokens leave when the Clearinghouse on
///         Reactive Network sends back a `release` for that request, about a second later.
/// @dev    Fail-closed: no clearance, no payment. A request the network never answers
///         can be expired by anyone after `REQUEST_TTL` and the funds simply stay put.
contract ClearedVault is AbstractCallback {
    error NotOwner();
    error NotAgent();
    error VaultLocked();
    error NotPending(uint256 id);
    error NotExpired(uint256 id);
    error TokenTransferFailed();

    enum Status { None, Pending, Released, Denied, Expired }

    struct Request {
        address token;
        address to;
        uint256 amount;
        uint64 requestedAt;
        Status status;
    }

    /// @dev Three indexed fields so the Clearinghouse reads id, token and recipient from topics.
    event SpendRequested(uint256 indexed id, address indexed token, address indexed to, uint256 amount);
    event Released(uint256 indexed id, address indexed to, uint256 amount, uint256 waitedSeconds);
    event Denied(uint256 indexed id, uint256 reason, uint256 waitedSeconds);
    event Expired(uint256 indexed id);
    event Locked(address indexed clearinghouse, uint256 originChainId, uint256 reason);
    event Unlocked();
    event AgentChanged(address indexed agent);

    uint256 public constant REQUEST_TTL = 120;

    address public immutable owner;
    address public agent;
    bool public locked;
    uint256 public nextId = 1;
    mapping(uint256 id => Request) public requests;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(IPayable callbackProxy_, address clearinghouse_, address agent_)
        payable
        AbstractCallback(callbackProxy_, clearinghouse_)
    {
        owner = msg.sender;
        agent = agent_;
        emit AgentChanged(agent_);
    }

    // ---- agent -------------------------------------------------------------

    /// @notice The agent's only power: ask. Nothing moves in this transaction.
    function request(address token_, address to_, uint256 amount_) external returns (uint256 id) {
        if (msg.sender != agent) revert NotAgent();
        if (locked) revert VaultLocked();
        id = nextId++;
        requests[id] = Request(token_, to_, amount_, uint64(block.timestamp), Status.Pending);
        emit SpendRequested(id, token_, to_, amount_);
    }

    // ---- callbacks from the Clearinghouse ---------------------------------
    // Reactive Network overwrites each first argument with the address of the reactive
    // contract that requested the callback; both modifiers together authenticate it.

    function release(address reactive_, uint256 id_)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        Request storage r = requests[id_];
        if (r.status != Status.Pending) revert NotPending(id_);
        r.status = Status.Released;
        _send(r.token, r.to, r.amount);
        emit Released(id_, r.to, r.amount, block.timestamp - r.requestedAt);
    }

    function deny(address reactive_, uint256 id_, uint256 reason_)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        Request storage r = requests[id_];
        if (r.status != Status.Pending) revert NotPending(id_);
        r.status = Status.Denied;
        emit Denied(id_, reason_, block.timestamp - r.requestedAt);
    }

    /// @notice Stop taking new requests. Sent to every vault when any vault sees a denied spend.
    function lock(address reactive_, uint256 originChainId_, uint256 reason_)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        if (locked) return;
        locked = true;
        emit Locked(reactive_, originChainId_, reason_);
    }

    // ---- anyone ------------------------------------------------------------

    /// @notice Clear out a request the network never answered. Funds do not move.
    function expire(uint256 id_) external {
        Request storage r = requests[id_];
        if (r.status != Status.Pending) revert NotPending(id_);
        if (block.timestamp < r.requestedAt + REQUEST_TTL) revert NotExpired(id_);
        r.status = Status.Expired;
        emit Expired(id_);
    }

    function coverDebt() external {
        _coverDebt();
    }

    // ---- owner -------------------------------------------------------------

    function unlock() external onlyOwner {
        locked = false;
        emit Unlocked();
    }

    function setAgent(address agent_) external onlyOwner {
        agent = agent_;
        emit AgentChanged(agent_);
    }

    /// @notice Owner can always pull funds, locked or not.
    function withdraw(address token_, address to_, uint256 amount_) external onlyOwner {
        _send(token_, to_, amount_);
    }

    function _send(address token_, address to_, uint256 amount_) internal {
        (bool ok, bytes memory ret) = token_.call(abi.encodeCall(IERC20Like.transfer, (to_, amount_)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TokenTransferFailed();
    }
}
