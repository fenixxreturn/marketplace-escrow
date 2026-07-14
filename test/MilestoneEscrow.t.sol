// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MilestoneEscrow} from "../src/MilestoneEscrow.sol";

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

contract MockERC20 is ERC20 {
    constructor() ERC20("Mock", "MOCK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev ERC20 whose transfer() re-enters the escrow, simulating a hostile
///      token trying to double-withdraw during a release or resolution.
contract ReentrantERC20 is ERC20 {
    MilestoneEscrow public escrow;
    uint256 public attackId;
    uint8 public mode; // 0 = off, 1 = approve, 2 = autoRelease, 3 = resolveDispute

    constructor() ERC20("Evil", "EVIL") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(MilestoneEscrow _escrow, uint256 _id, uint8 _mode) external {
        escrow = _escrow;
        attackId = _id;
        mode = _mode;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (mode == 1) {
            mode = 0;
            escrow.approve(attackId);
        } else if (mode == 2) {
            mode = 0;
            escrow.autoRelease(attackId);
        } else if (mode == 3) {
            mode = 0;
            escrow.resolveDispute(attackId, 10_000);
        }
        return super.transfer(to, amount);
    }
}

/// @dev ERC20 that burns a 10% fee on every ordinary transfer, so the
///      recipient receives less than the sent amount (fee-on-transfer token).
contract FeeOnTransferToken is ERC20 {
    address constant SINK = address(0xdead);

    constructor() ERC20("Fee", "FEE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 10;
            super._update(from, SINK, fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

contract MilestoneEscrowTest is Test {
    MilestoneEscrow escrow;
    MockERC20 token;

    address client = makeAddr("client");
    address freelancer = makeAddr("freelancer");
    address arbiter = makeAddr("arbiter");
    address rando = makeAddr("rando");

    uint256 constant AMOUNT = 1_000e18;
    uint64 constant WINDOW = 3 days;

    function setUp() public {
        escrow = new MilestoneEscrow();
        token = new MockERC20();
        token.mint(client, AMOUNT);
    }

    /// @dev Create a funded agreement as the default client.
    function _create() internal returns (uint256 id) {
        vm.startPrank(client);
        token.approve(address(escrow), AMOUNT);
        id = escrow.createAgreement(freelancer, arbiter, IERC20(address(token)), AMOUNT, WINDOW);
        vm.stopPrank();
    }

    function _state(uint256 id) internal view returns (MilestoneEscrow.State s) {
        (,,,,,,, s) = escrow.agreements(id);
    }

    // 1. Happy path -------------------------------------------------------

    function test_HappyPath_ApprovePaysFreelancer() public {
        uint256 id = _create();
        assertEq(token.balanceOf(address(escrow)), AMOUNT);
        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Funded));

        vm.prank(freelancer);
        escrow.markDelivered(id);
        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Delivered));

        vm.prank(client);
        escrow.approve(id);

        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Released));
        assertEq(token.balanceOf(freelancer), AMOUNT);
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    // 2. Refund path ------------------------------------------------------

    function test_Refund_ClientMadeWhole() public {
        uint256 id = _create();

        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.prank(client);
        escrow.refund(id);

        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Refunded));
        assertEq(token.balanceOf(client), AMOUNT);
        assertEq(token.balanceOf(freelancer), 0);
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    // 3. autoRelease ------------------------------------------------------

    function test_AutoRelease_RevertsBeforeWindow() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        // Exactly at the boundary is still inside the window.
        vm.warp(block.timestamp + WINDOW);
        vm.prank(rando);
        vm.expectRevert(MilestoneEscrow.ReviewWindowActive.selector);
        escrow.autoRelease(id);
    }

    function test_AutoRelease_PaysFreelancerAfterWindow() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.warp(block.timestamp + WINDOW + 1);
        vm.prank(rando); // anyone can call
        escrow.autoRelease(id);

        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Released));
        assertEq(token.balanceOf(freelancer), AMOUNT);
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    // 4. Dispute split ----------------------------------------------------

    function test_DisputeSplit_6000Bps() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.prank(client);
        escrow.raiseDispute(id);
        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Disputed));

        vm.prank(arbiter);
        escrow.resolveDispute(id, 6_000);

        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Resolved));
        assertEq(token.balanceOf(freelancer), (AMOUNT * 6_000) / 10_000);
        assertEq(token.balanceOf(client), (AMOUNT * 4_000) / 10_000);
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    function test_FreelancerCanRaiseDispute() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.prank(freelancer);
        escrow.raiseDispute(id);
        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Disputed));
    }

    // 5. Access control ---------------------------------------------------

    function test_RevertWhen_NonFreelancerMarksDelivered() public {
        uint256 id = _create();
        vm.prank(client);
        vm.expectRevert(MilestoneEscrow.NotFreelancer.selector);
        escrow.markDelivered(id);
    }

    function test_RevertWhen_NonClientApproves() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.prank(freelancer);
        vm.expectRevert(MilestoneEscrow.NotClient.selector);
        escrow.approve(id);
    }

    function test_RevertWhen_NonClientRefunds() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.prank(rando);
        vm.expectRevert(MilestoneEscrow.NotClient.selector);
        escrow.refund(id);
    }

    function test_RevertWhen_NonArbiterResolves() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);
        vm.prank(client);
        escrow.raiseDispute(id);

        vm.prank(client);
        vm.expectRevert(MilestoneEscrow.NotArbiter.selector);
        escrow.resolveDispute(id, 5_000);
    }

    function test_RevertWhen_NonPartyRaisesDispute() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.prank(rando);
        vm.expectRevert(MilestoneEscrow.NotParty.selector);
        escrow.raiseDispute(id);
    }

    // 6. Illegal transitions ----------------------------------------------

    function test_RevertWhen_ApproveBeforeDelivered() public {
        uint256 id = _create();
        vm.prank(client);
        vm.expectRevert(
            abi.encodeWithSelector(MilestoneEscrow.InvalidState.selector, MilestoneEscrow.State.Funded)
        );
        escrow.approve(id);
    }

    function test_RevertWhen_MarkDeliveredTwice() public {
        uint256 id = _create();
        vm.startPrank(freelancer);
        escrow.markDelivered(id);
        vm.expectRevert(
            abi.encodeWithSelector(MilestoneEscrow.InvalidState.selector, MilestoneEscrow.State.Delivered)
        );
        escrow.markDelivered(id);
        vm.stopPrank();
    }

    function test_RevertWhen_ResolveWhenNotDisputed() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.prank(arbiter);
        vm.expectRevert(
            abi.encodeWithSelector(MilestoneEscrow.InvalidState.selector, MilestoneEscrow.State.Delivered)
        );
        escrow.resolveDispute(id, 5_000);
    }

    function test_RevertWhen_DisputeAfterReleased() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);
        vm.prank(client);
        escrow.approve(id);

        vm.prank(client);
        vm.expectRevert(
            abi.encodeWithSelector(MilestoneEscrow.InvalidState.selector, MilestoneEscrow.State.Released)
        );
        escrow.raiseDispute(id);
    }

    function test_RevertWhen_RefundAfterRefund() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.startPrank(client);
        escrow.refund(id);
        vm.expectRevert(
            abi.encodeWithSelector(MilestoneEscrow.InvalidState.selector, MilestoneEscrow.State.Refunded)
        );
        escrow.refund(id);
        vm.stopPrank();
    }

    function test_RevertWhen_ResolveTwice() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);
        vm.prank(client);
        escrow.raiseDispute(id);

        vm.startPrank(arbiter);
        escrow.resolveDispute(id, 5_000);
        vm.expectRevert(
            abi.encodeWithSelector(MilestoneEscrow.InvalidState.selector, MilestoneEscrow.State.Resolved)
        );
        escrow.resolveDispute(id, 5_000);
        vm.stopPrank();
    }

    // 7. Reentrancy -------------------------------------------------------

    function test_Reentrancy_MaliciousTokenCannotDoubleRelease() public {
        ReentrantERC20 evil = new ReentrantERC20();
        evil.mint(client, AMOUNT);

        vm.startPrank(client);
        evil.approve(address(escrow), AMOUNT);
        uint256 id = escrow.createAgreement(freelancer, arbiter, IERC20(address(evil)), AMOUNT, WINDOW);
        vm.stopPrank();

        vm.prank(freelancer);
        escrow.markDelivered(id);

        // Token re-enters approve() during the payout transfer. Even if the
        // reentrancy guard were missing, the state is already Released (CEI),
        // so the inner call must revert and the outer call reverts with it.
        evil.arm(escrow, id, 1);
        vm.prank(client);
        vm.expectRevert();
        escrow.approve(id);

        // Escrow still holds the funds exactly once, state untouched.
        assertEq(evil.balanceOf(address(escrow)), AMOUNT);
        assertEq(evil.balanceOf(freelancer), 0);
        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Delivered));

        // With the attack disarmed the normal path still works and pays once.
        // (The revert above rolled back the token's own mode reset, so disarm.)
        evil.arm(escrow, id, 0);
        vm.prank(client);
        escrow.approve(id);
        assertEq(evil.balanceOf(freelancer), AMOUNT);
        assertEq(evil.balanceOf(address(escrow)), 0);
    }

    function test_Reentrancy_MaliciousTokenCannotDoubleResolve() public {
        ReentrantERC20 evil = new ReentrantERC20();
        evil.mint(client, AMOUNT);

        vm.startPrank(client);
        evil.approve(address(escrow), AMOUNT);
        uint256 id = escrow.createAgreement(freelancer, arbiter, IERC20(address(evil)), AMOUNT, WINDOW);
        vm.stopPrank();

        vm.prank(freelancer);
        escrow.markDelivered(id);
        vm.prank(client);
        escrow.raiseDispute(id);

        // Token re-enters resolveDispute() during the first payout leg,
        // trying to send the full amount to the freelancer again.
        evil.arm(escrow, id, 3);
        vm.prank(arbiter);
        vm.expectRevert();
        escrow.resolveDispute(id, 6_000);

        // Nothing drained.
        assertEq(evil.balanceOf(address(escrow)), AMOUNT);
        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Disputed));
    }

    // 8. Fuzz: funds conservation ------------------------------------------

    function testFuzz_ResolveDispute_ConservesFunds(uint256 bps, uint256 amount) public {
        bps = bound(bps, 0, 10_000);
        amount = bound(amount, 1, 1e30);

        token.mint(client, amount);
        vm.startPrank(client);
        token.approve(address(escrow), amount);
        uint256 id = escrow.createAgreement(freelancer, arbiter, IERC20(address(token)), amount, WINDOW);
        vm.stopPrank();

        vm.prank(freelancer);
        escrow.markDelivered(id);
        vm.prank(client);
        escrow.raiseDispute(id);

        uint256 clientBefore = token.balanceOf(client);
        uint256 freelancerBefore = token.balanceOf(freelancer);
        uint256 escrowBefore = token.balanceOf(address(escrow));

        vm.prank(arbiter);
        escrow.resolveDispute(id, bps);

        uint256 paidFreelancer = token.balanceOf(freelancer) - freelancerBefore;
        uint256 paidClient = token.balanceOf(client) - clientBefore;

        // Every wei of the escrow is paid out, split exactly by bps.
        assertEq(paidFreelancer + paidClient, amount, "payouts must equal escrowed amount");
        assertEq(paidFreelancer, (amount * bps) / 10_000, "freelancer share must match bps");
        assertEq(token.balanceOf(address(escrow)), escrowBefore - amount, "no wei stuck for this agreement");
    }

    function testFuzz_BpsAbove10000Reverts(uint256 bps) public {
        bps = bound(bps, 10_001, type(uint256).max);
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);
        vm.prank(client);
        escrow.raiseDispute(id);

        vm.prank(arbiter);
        vm.expectRevert(MilestoneEscrow.InvalidBps.selector);
        escrow.resolveDispute(id, bps);
    }

    // Cancel from Funded ---------------------------------------------------

    function test_Cancel_ClientRecoversBeforeDelivery() public {
        uint256 id = _create();

        vm.prank(client);
        escrow.cancel(id);

        assertEq(uint8(_state(id)), uint8(MilestoneEscrow.State.Refunded));
        assertEq(token.balanceOf(client), AMOUNT);
        assertEq(token.balanceOf(address(escrow)), 0);
    }

    function test_RevertWhen_CancelAfterDelivered() public {
        uint256 id = _create();
        vm.prank(freelancer);
        escrow.markDelivered(id);

        vm.prank(client);
        vm.expectRevert(
            abi.encodeWithSelector(MilestoneEscrow.InvalidState.selector, MilestoneEscrow.State.Delivered)
        );
        escrow.cancel(id);
    }

    function test_RevertWhen_NonClientCancels() public {
        uint256 id = _create();
        vm.prank(rando);
        vm.expectRevert(MilestoneEscrow.NotClient.selector);
        escrow.cancel(id);
    }

    // Distinct-party guards ------------------------------------------------

    function test_RevertWhen_FreelancerIsClient() public {
        vm.startPrank(client);
        token.approve(address(escrow), AMOUNT);
        vm.expectRevert(MilestoneEscrow.InvalidParams.selector);
        escrow.createAgreement(client, arbiter, IERC20(address(token)), AMOUNT, WINDOW);
        vm.stopPrank();
    }

    function test_RevertWhen_ArbiterIsParty() public {
        vm.startPrank(client);
        token.approve(address(escrow), AMOUNT);
        vm.expectRevert(MilestoneEscrow.InvalidParams.selector);
        escrow.createAgreement(freelancer, freelancer, IERC20(address(token)), AMOUNT, WINDOW);
        vm.stopPrank();
    }

    // Fee-on-transfer accounting -------------------------------------------

    function test_FeeOnTransferToken_EscrowsReceivedNotRequested() public {
        FeeOnTransferToken fee = new FeeOnTransferToken();
        fee.mint(client, AMOUNT);
        uint256 expectedReceived = AMOUNT - AMOUNT / 10; // 10% fee burned inbound

        vm.startPrank(client);
        fee.approve(address(escrow), AMOUNT);
        uint256 id = escrow.createAgreement(freelancer, arbiter, IERC20(address(fee)), AMOUNT, WINDOW);
        vm.stopPrank();

        // The agreement records what actually landed, and the pool holds exactly that.
        (,,,, uint256 storedAmount,,,) = escrow.agreements(id);
        assertEq(storedAmount, expectedReceived);
        assertEq(fee.balanceOf(address(escrow)), expectedReceived);

        // Releasing drains the escrow to zero with no cross-agreement shortfall.
        vm.prank(freelancer);
        escrow.markDelivered(id);
        vm.prank(client);
        escrow.approve(id);
        assertEq(fee.balanceOf(address(escrow)), 0);
    }
}
