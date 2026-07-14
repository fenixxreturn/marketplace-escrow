// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title MilestoneEscrow
/// @notice ERC20 escrow registry for freelance agreements with a strict
///         delivery state machine:
///
///         Funded -> Delivered -> (Released | Refunded | Disputed)
///         Disputed -> Resolved
///
///         The client funds the agreement up front. The freelancer marks the
///         work delivered, which starts a review window. The client can then
///         approve (pay the freelancer) or refund (take the funds back). If
///         the client goes silent, anyone can trigger auto-release after the
///         review window, so the freelancer's money can never be frozen
///         forever. Either party can escalate to the arbiter, who splits the
///         escrow by basis points.
contract MilestoneEscrow is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    enum State {
        None, // sentinel: agreement id does not exist
        Funded, // client escrowed the funds, work in progress
        Delivered, // freelancer submitted the work, review window running
        Released, // funds paid to the freelancer (terminal)
        Refunded, // funds returned to the client (terminal)
        Disputed, // escalated, waiting for the arbiter
        Resolved // arbiter split the funds (terminal)
    }

    struct Agreement {
        address client;
        address freelancer;
        address arbiter;
        IERC20 token;
        uint256 amount;
        uint64 reviewWindow; // seconds the client has to review a delivery
        uint64 deliveredAt; // timestamp of markDelivered
        State state;
    }

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    uint256 public nextAgreementId;
    mapping(uint256 => Agreement) public agreements;

    uint256 private constant BPS_DENOMINATOR = 10_000;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event AgreementCreated(
        uint256 indexed id,
        address indexed client,
        address indexed freelancer,
        address arbiter,
        address token,
        uint256 amount,
        uint64 reviewWindow
    );
    event Delivered(uint256 indexed id, uint64 deliveredAt);
    event Released(uint256 indexed id, uint256 amount);
    event Refunded(uint256 indexed id, uint256 amount);
    event Disputed(uint256 indexed id, address raisedBy);
    event Resolved(uint256 indexed id, uint256 freelancerAmount, uint256 clientAmount);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error InvalidState(State current);
    error NotClient();
    error NotFreelancer();
    error NotArbiter();
    error NotParty();
    error ReviewWindowActive();
    error InvalidBps();
    error InvalidParams();

    // ---------------------------------------------------------------------
    // Agreement lifecycle
    // ---------------------------------------------------------------------

    /// @notice Create and fund a new agreement. Caller becomes the client
    ///         and must have approved `amount` of `token` beforehand.
    function createAgreement(
        address freelancer,
        address arbiter,
        IERC20 token,
        uint256 amount,
        uint64 reviewWindow
    ) external nonReentrant returns (uint256 id) {
        // The arbiter must be neutral, so it cannot be either party, and the
        // client cannot also be the freelancer.
        if (
            freelancer == address(0) || arbiter == address(0) || amount == 0
                || freelancer == msg.sender || arbiter == msg.sender || arbiter == freelancer
        ) {
            revert InvalidParams();
        }

        // Escrow whatever actually lands in the contract, not the requested
        // amount. Fee-on-transfer or rebasing tokens deliver less than `amount`;
        // recording the true received value keeps each agreement's payout from
        // dipping into the pooled balance of other agreements.
        uint256 balanceBefore = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = token.balanceOf(address(this)) - balanceBefore;
        if (received == 0) revert InvalidParams();

        id = nextAgreementId++;
        agreements[id] = Agreement({
            client: msg.sender,
            freelancer: freelancer,
            arbiter: arbiter,
            token: token,
            amount: received,
            reviewWindow: reviewWindow,
            deliveredAt: 0,
            state: State.Funded
        });

        emit AgreementCreated(id, msg.sender, freelancer, arbiter, address(token), received, reviewWindow);
    }

    /// @notice Freelancer marks the work as delivered, starting the review window.
    function markDelivered(uint256 id) external {
        Agreement storage a = agreements[id];
        if (msg.sender != a.freelancer) revert NotFreelancer();
        if (a.state != State.Funded) revert InvalidState(a.state);

        a.state = State.Delivered;
        a.deliveredAt = uint64(block.timestamp);

        emit Delivered(id, a.deliveredAt);
    }

    /// @notice Client accepts the delivery and pays the freelancer.
    function approve(uint256 id) external nonReentrant {
        Agreement storage a = agreements[id];
        if (msg.sender != a.client) revert NotClient();
        if (a.state != State.Delivered) revert InvalidState(a.state);

        _release(id, a);
    }

    /// @notice Client declines the delivery and takes the funds back.
    function refund(uint256 id) external nonReentrant {
        Agreement storage a = agreements[id];
        if (msg.sender != a.client) revert NotClient();
        if (a.state != State.Delivered) revert InvalidState(a.state);

        a.state = State.Refunded;
        emit Refunded(id, a.amount);

        a.token.safeTransfer(a.client, a.amount);
    }

    /// @notice Client cancels a still-funded agreement before any delivery and
    ///         takes the funds back. Mirror of autoRelease: it protects the
    ///         client from a freelancer who never delivers, just as autoRelease
    ///         protects the freelancer from a passive client.
    function cancel(uint256 id) external nonReentrant {
        Agreement storage a = agreements[id];
        if (msg.sender != a.client) revert NotClient();
        if (a.state != State.Funded) revert InvalidState(a.state);

        a.state = State.Refunded;
        emit Refunded(id, a.amount);

        a.token.safeTransfer(a.client, a.amount);
    }

    /// @notice Anyone can release the funds to the freelancer once the client
    ///         let the review window lapse without approving, refunding, or
    ///         disputing. Protects the freelancer from a passive client.
    function autoRelease(uint256 id) external nonReentrant {
        Agreement storage a = agreements[id];
        if (a.state != State.Delivered) revert InvalidState(a.state);
        if (block.timestamp <= uint256(a.deliveredAt) + a.reviewWindow) {
            revert ReviewWindowActive();
        }

        _release(id, a);
    }

    /// @notice Client or freelancer escalates a delivered agreement to the arbiter.
    function raiseDispute(uint256 id) external {
        Agreement storage a = agreements[id];
        if (msg.sender != a.client && msg.sender != a.freelancer) revert NotParty();
        if (a.state != State.Delivered) revert InvalidState(a.state);

        a.state = State.Disputed;
        emit Disputed(id, msg.sender);
    }

    /// @notice Arbiter settles a dispute, sending `freelancerBps` of the
    ///         escrow to the freelancer and the remainder to the client.
    function resolveDispute(uint256 id, uint256 freelancerBps) external nonReentrant {
        Agreement storage a = agreements[id];
        if (msg.sender != a.arbiter) revert NotArbiter();
        if (a.state != State.Disputed) revert InvalidState(a.state);
        if (freelancerBps > BPS_DENOMINATOR) revert InvalidBps();

        // Effects before interactions.
        a.state = State.Resolved;

        uint256 freelancerAmount = (a.amount * freelancerBps) / BPS_DENOMINATOR;
        uint256 clientAmount = a.amount - freelancerAmount;

        emit Resolved(id, freelancerAmount, clientAmount);

        if (freelancerAmount > 0) a.token.safeTransfer(a.freelancer, freelancerAmount);
        if (clientAmount > 0) a.token.safeTransfer(a.client, clientAmount);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    /// @dev Shared release path for approve() and autoRelease().
    ///      Sets the terminal state before transferring (CEI).
    function _release(uint256 id, Agreement storage a) private {
        a.state = State.Released;
        emit Released(id, a.amount);

        a.token.safeTransfer(a.freelancer, a.amount);
    }
}
