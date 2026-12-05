// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {ClaimReceiver, ClaimReceiverFactory} from "../src/ClaimReceiver.sol";
import {PersonalVault, PersonalVaultFactory} from "../src/PersonalVault.sol";
import {PullPayment} from "../src/primitives/PullPayment.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

contract ClaimReceiverTest is Test {
    MockUSDC usdc;
    ClaimReceiver impl;
    ClaimReceiverFactory factory;
    ClaimReceiver receiver;

    address beneficiary = makeAddr("beneficiary");
    address debtor = makeAddr("debtor");
    address treasury = makeAddr("treasury");
    address relayer = makeAddr("relayer");
    address stranger = makeAddr("stranger");

    bytes32 constant CLAIM_ID = keccak256("weself:v1:claim:00000000-0000-0000-0000-000000000001");

    function usd(uint256 whole) internal pure returns (uint256) {
        return whole * 1e6;
    }

    function setUp() public {
        usdc = new MockUSDC();
        impl = new ClaimReceiver();
        factory = new ClaimReceiverFactory(address(impl), address(usdc), treasury);

        bytes32 id = factory.bind(CLAIM_ID, beneficiary);
        receiver = ClaimReceiver(factory.ensureReceiver(id));

        usdc.mint(debtor, usd(10_000));
    }

    function _fund(address target, uint256 amount) internal {
        vm.prank(debtor);
        usdc.transfer(target, amount);
    }

    /* ── initialise guards ────────────────────────────────────────────────── */

    function test_Init_ImplementationCannotBeInitialised() public {
        assertTrue(impl.initialised(), "implementation must be locked in constructor");
        vm.expectRevert(ClaimReceiver.AlreadyInitialised.selector);
        impl.initialise(address(usdc), treasury, beneficiary, CLAIM_ID);
    }

    function test_Init_CloneCannotBeReInitialised() public {
        vm.expectRevert(ClaimReceiver.AlreadyInitialised.selector);
        receiver.initialise(address(usdc), treasury, beneficiary, CLAIM_ID);
    }

    function test_Init_CloneRejectsZeroArgs() public {
        ClaimReceiver raw1 = ClaimReceiver(Clones.clone(address(impl)));
        vm.expectRevert(ClaimReceiver.ZeroAddr.selector);
        raw1.initialise(address(0), treasury, beneficiary, CLAIM_ID);

        ClaimReceiver raw2 = ClaimReceiver(Clones.clone(address(impl)));
        vm.expectRevert(ClaimReceiver.ZeroAddr.selector);
        raw2.initialise(address(usdc), address(0), beneficiary, CLAIM_ID);

        ClaimReceiver raw3 = ClaimReceiver(Clones.clone(address(impl)));
        vm.expectRevert(ClaimReceiver.ZeroAddr.selector);
        raw3.initialise(address(usdc), treasury, address(0), CLAIM_ID);
    }

    /* ── factory: bind, predict, squat fix, ensureAndSweep ────────────────── */

    function test_Factory_ConstructorRejectsZeroArgs() public {
        vm.expectRevert(ClaimReceiverFactory.ZeroOwner.selector);
        new ClaimReceiverFactory(address(0), address(usdc), treasury);

        vm.expectRevert(ClaimReceiverFactory.ZeroOwner.selector);
        new ClaimReceiverFactory(address(impl), address(0), treasury);

        vm.expectRevert(ClaimReceiverFactory.ZeroOwner.selector);
        new ClaimReceiverFactory(address(impl), address(usdc), address(0));
    }

    function test_Factory_BindRejectsZeroBeneficiary() public {
        vm.expectRevert(ClaimReceiverFactory.ZeroOwner.selector);
        factory.bind(keccak256("claim-zero"), address(0));
    }

    function test_Factory_BindIsIdempotent() public {
        bytes32 cid = keccak256("claim-idempotent");
        vm.recordLogs();
        bytes32 id1 = factory.bind(cid, beneficiary);
        Vm.Log[] memory logs1 = vm.getRecordedLogs();
        assertEq(logs1.length, 1, "first bind must emit Bound");

        vm.recordLogs();
        bytes32 id2 = factory.bind(cid, beneficiary);
        Vm.Log[] memory logs2 = vm.getRecordedLogs();
        assertEq(id2, id1, "repeated bind must return same id");
        assertEq(logs2.length, 0, "repeated bind must not re-emit Bound");
        assertEq(factory.beneficiaryOf(id1), beneficiary);
    }

    function test_Factory_SquatterGetsDifferentAddress() public {
        bytes32 cid = keccak256("contested-claim");
        address mallory = makeAddr("mallory");

        bytes32 honestId = factory.idFor(cid, beneficiary);
        bytes32 squatId = factory.idFor(cid, mallory);

        assertTrue(honestId != squatId, "same id for different beneficiaries - squat open");
        assertTrue(
            factory.predictReceiver(honestId) != factory.predictReceiver(squatId),
            "same address for different beneficiaries - squat open"
        );
    }

    function test_Factory_EnsureReceiverRevertsForUnbound() public {
        vm.expectRevert(ClaimReceiverFactory.NotBound.selector);
        factory.ensureReceiver(keccak256("never-bound"));
    }

    function test_Factory_EnsureReceiverIsIdempotent() public {
        bytes32 cid = keccak256("dup-ensure");
        bytes32 id = factory.bind(cid, beneficiary);
        address predicted = factory.predictReceiver(id);
        assertFalse(factory.isDeployed(id));

        address a = factory.ensureReceiver(id);
        address b = factory.ensureReceiver(id);
        assertEq(a, predicted, "CREATE2 mismatch");
        assertEq(a, b, "ensureReceiver must not redeploy");
        assertTrue(factory.isDeployed(id));
        assertEq(factory.receiverOf(id), a);
        assertEq(factory.beneficiaryOf(id), beneficiary);
        assertEq(factory.receiverCount(), 2); // setUp + this
    }

    function test_Factory_PreDeployPaymentSettledByEnsureAndSweep() public {
        // Core Parte moat: debtor pays a predicted address BEFORE the clone exists.
        bytes32 cid = keccak256("pre-deploy-claim");
        bytes32 id = factory.bind(cid, beneficiary);
        address predicted = factory.predictReceiver(id);
        assertFalse(factory.isDeployed(id));

        // Ghost debtor sends 400 USDC directly from any wallet.
        _fund(predicted, usd(400));
        assertEq(usdc.balanceOf(predicted), usd(400));

        // Relayer deploys and sweeps in ONE tx.
        vm.prank(relayer);
        (address deployed, uint256 gross, uint256 fee, bool pushed) = factory.ensureAndSweep(id);

        assertEq(deployed, predicted);
        assertTrue(factory.isDeployed(id));
        assertEq(gross, usd(400));
        assertEq(fee, usd(1)); // 400 * 25 / 10000 = 1
        assertTrue(pushed);
        assertEq(usdc.balanceOf(beneficiary), usd(399));
        assertEq(ClaimReceiver(deployed).accruedFees(), usd(1));
        assertEq(ClaimReceiver(deployed).totalSwept(), usd(400));
        assertEq(ClaimReceiver(deployed).availableToSweep(), 0);
    }

    /* ── sweep (0.25% on exit) ────────────────────────────────────────────── */

    function test_Sweep_ChargesTwentyFiveBpsAndFavoursUserOnRounding() public {
        // 100_000_001 * 25 / 10000 = 250000.0025 -> floors to 250000.
        _fund(address(receiver), 100_000_001);
        assertEq(receiver.availableToSweep(), 100_000_001);

        vm.prank(relayer);
        (uint256 gross, uint256 fee, bool pushed) = receiver.sweep();

        assertEq(gross, 100_000_001);
        assertEq(fee, 250_000);
        assertTrue(pushed);
        assertEq(usdc.balanceOf(beneficiary), 100_000_001 - 250_000);
        assertEq(receiver.accruedFees(), 250_000);
        assertEq(receiver.availableToSweep(), 0);
    }

    function test_Sweep_RevertsWhenNothingAvailable() public {
        vm.expectRevert(ClaimReceiver.NothingToSweep.selector);
        receiver.sweep();
    }

    function test_Sweep_MultiplePartialPaymentsAccumulateCleanly() public {
        _fund(address(receiver), usd(200));
        receiver.sweep(); // fee 0.50, net 199.50

        // Second partial payment arrives later; accruedFees stays isolated.
        _fund(address(receiver), usd(200));
        assertEq(receiver.availableToSweep(), usd(200));
        receiver.sweep(); // fee 0.50, net 199.50

        assertEq(usdc.balanceOf(beneficiary), usd(399));
        assertEq(receiver.accruedFees(), usd(1));
        assertEq(receiver.totalSwept(), usd(400));
        assertEq(receiver.availableToSweep(), 0);
    }

    function test_Sweep_IntoPersonalVaultV2AutoReconciles() public {
        // End-to-end cross-contract proof: ClaimReceiver sweeps into a PersonalVault v2.
        PersonalVault pvImpl = new PersonalVault();
        PersonalVaultFactory pvFactory = new PersonalVaultFactory(address(pvImpl), address(usdc), treasury);
        bytes32 pvId = pvFactory.bind(keccak256("weself:v1:user:creditor"), beneficiary);
        PersonalVault pv = PersonalVault(pvFactory.ensureVault(pvId));

        bytes32 cid = keccak256("claim-to-personal-vault");
        bytes32 rid = factory.bind(cid, address(pv));
        address predicted = factory.predictReceiver(rid);

        _fund(predicted, usd(400));
        factory.ensureAndSweep(rid);

        // PersonalVault v2 sees the plain ERC-20 transfer immediately via availableFlex().
        assertEq(pv.availableFlex(), usd(399));
        vm.prank(beneficiary);
        pv.withdrawFlex(usd(399), beneficiary);
        assertEq(usdc.balanceOf(beneficiary), usd(399));
    }

    /* ── blocklist isolation (PullPayment) ────────────────────────────────── */

    function test_Blocklist_SweepIsolatesBlockedBeneficiaryAndPreservesFunds() public {
        _fund(address(receiver), usd(400));
        usdc.setBlocked(beneficiary, true);

        // Sweep MUST NOT revert when beneficiary is blocklisted.
        vm.prank(relayer);
        (uint256 gross, uint256 fee, bool pushed) = receiver.sweep();

        assertEq(gross, usd(400));
        assertEq(fee, usd(1));
        assertFalse(pushed, "push must fail gracefully into PullPayment");
        assertEq(receiver.claimable(beneficiary), usd(399));
        assertEq(receiver.totalClaimable(), usd(399));
        assertEq(receiver.accruedFees(), usd(1));
        assertEq(receiver.availableToSweep(), 0, "claimable + accruedFees must not be re-swept");

        // Treasury can STILL pull its fee unaffected by the blocked beneficiary.
        vm.prank(treasury);
        receiver.withdrawFees(usd(1));
        assertEq(usdc.balanceOf(treasury), usd(1));
        assertEq(receiver.claimable(beneficiary), usd(399));

        // Once the block lifts, beneficiary pulls full preserved funds.
        // (Never prank a blocked address as msg.sender - impossible on Arc.)
        usdc.setBlocked(beneficiary, false);
        address alternate = makeAddr("alternate");
        vm.prank(beneficiary);
        uint256 claimed = receiver.withdrawClaimableTo(alternate);
        assertEq(claimed, usd(399));
        assertEq(usdc.balanceOf(alternate), usd(399));
        assertEq(receiver.claimable(beneficiary), 0);
        assertEq(receiver.totalClaimable(), 0);
    }

    function test_Blocklist_PullPaymentWithdrawGuards() public {
        // NothingClaimable when caller has no claimable balance.
        vm.prank(stranger);
        vm.expectRevert(PullPayment.NothingClaimable.selector);
        receiver.withdrawClaimableTo(stranger);

        // ZeroAddress recipient reverts.
        vm.prank(beneficiary);
        vm.expectRevert(PullPayment.ZeroAddress.selector);
        receiver.withdrawClaimableTo(address(0));

        // TransferFailed when withdrawing to a blocked destination (caller is NOT blocked).
        _fund(address(receiver), usd(400));
        usdc.setBlocked(beneficiary, true);
        receiver.sweep();
        usdc.setBlocked(beneficiary, false);

        address blockedDest = makeAddr("blockedDest");
        usdc.setBlocked(blockedDest, true);
        vm.prank(beneficiary);
        vm.expectRevert(PullPayment.TransferFailed.selector);
        receiver.withdrawClaimableTo(blockedDest);
        // State unwound cleanly by revert.
        assertEq(receiver.claimable(beneficiary), usd(399));
    }

    /* ── refund / return (0% fee, beneficiary-only) ───────────────────────── */

    function test_Refund_FreeReturnToPayerByBeneficiary() public {
        _fund(address(receiver), usd(500));
        uint256 debtorBefore = usdc.balanceOf(debtor);

        // Beneficiary returns 100 USDC overpayment at 0% fee.
        vm.prank(beneficiary);
        bool pushed = receiver.refund(debtor, usd(100), keccak256("overpayment"));

        assertTrue(pushed);
        assertEq(usdc.balanceOf(debtor) - debtorBefore, usd(100), "refund must be exact and 0% fee");
        assertEq(receiver.accruedFees(), 0, "refund must never accrue a fee");
        assertEq(receiver.totalRefunded(), usd(100));
        assertEq(receiver.availableToSweep(), usd(400));

        // Remaining 400 USDC sweeps normally at 0.25%.
        receiver.sweep();
        assertEq(usdc.balanceOf(beneficiary), usd(399));
        assertEq(receiver.accruedFees(), usd(1));
    }

    function test_Refund_BlockedPayerCreditsClaimableAtZeroFee() public {
        _fund(address(receiver), usd(100));
        usdc.setBlocked(debtor, true);

        vm.prank(beneficiary);
        bool pushed = receiver.refund(debtor, usd(100), keccak256("cancelled"));

        assertFalse(pushed);
        assertEq(receiver.claimable(debtor), usd(100));
        assertEq(receiver.totalClaimable(), usd(100));
        assertEq(receiver.accruedFees(), 0);
        assertEq(receiver.availableToSweep(), 0);
    }

    function test_Refund_Guards() public {
        _fund(address(receiver), usd(100));

        // Only beneficiary may refund (non-custodial: Weself/strangers cannot redirect).
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ClaimReceiver.NotBeneficiary.selector, stranger));
        receiver.refund(stranger, usd(50), bytes32(0));

        vm.prank(treasury);
        vm.expectRevert(abi.encodeWithSelector(ClaimReceiver.NotBeneficiary.selector, treasury));
        receiver.refund(treasury, usd(50), bytes32(0));

        vm.prank(beneficiary);
        vm.expectRevert(ClaimReceiver.ZeroAddr.selector);
        receiver.refund(address(0), usd(50), bytes32(0));

        vm.prank(beneficiary);
        vm.expectRevert(ClaimReceiver.ZeroAmount.selector);
        receiver.refund(debtor, 0, bytes32(0));

        vm.prank(beneficiary);
        vm.expectRevert(abi.encodeWithSelector(ClaimReceiver.InsufficientAvailable.selector, usd(101), usd(100)));
        receiver.refund(debtor, usd(101), bytes32(0));
    }

    /* ── fees ─────────────────────────────────────────────────────────────── */

    function test_Fees_OnlyTreasuryAndAmountGuards() public {
        _fund(address(receiver), usd(400));
        receiver.sweep(); // 1 USDC fee

        vm.prank(stranger);
        vm.expectRevert(ClaimReceiver.NotTreasury.selector);
        receiver.withdrawFees(usd(1));

        vm.prank(treasury);
        vm.expectRevert(ClaimReceiver.ZeroAmount.selector);
        receiver.withdrawFees(0);

        vm.prank(treasury);
        vm.expectRevert(ClaimReceiver.NothingToWithdraw.selector);
        receiver.withdrawFees(usd(2));

        uint256 before = usdc.balanceOf(treasury);
        vm.prank(treasury);
        receiver.withdrawFees(usd(1));
        assertEq(usdc.balanceOf(treasury) - before, usd(1));
        assertEq(receiver.accruedFees(), 0);
    }

    /* ── fuzz conservation ────────────────────────────────────────────────── */

    function testFuzz_Conservation_SweepAndRefund(uint256 paidIn, uint256 refundAmt) public {
        paidIn = bound(paidIn, 1, usd(5_000));
        refundAmt = bound(refundAmt, 0, paidIn);

        usdc.mint(address(receiver), paidIn);

        uint256 debtorBefore = usdc.balanceOf(debtor);
        uint256 benBefore = usdc.balanceOf(beneficiary);

        if (refundAmt > 0) {
            vm.prank(beneficiary);
            receiver.refund(debtor, refundAmt, bytes32(0));
        }

        uint256 remaining = paidIn - refundAmt;
        uint256 expectedFee = 0;
        if (remaining > 0) {
            (, uint256 fee,) = receiver.sweep();
            expectedFee = (remaining * 25) / 10_000;
            assertEq(fee, expectedFee);
        }

        uint256 returnedToDebtor = usdc.balanceOf(debtor) - debtorBefore;
        uint256 paidToBen = usdc.balanceOf(beneficiary) - benBefore;
        uint256 heldFees = receiver.accruedFees();

        assertEq(returnedToDebtor + paidToBen + heldFees, paidIn, "conservation violated");
        assertEq(usdc.balanceOf(address(receiver)), heldFees, "stray balance mismatch");
    }

    /* ── CI GUARD (Circle Skills / codegen fee tampering) ─────────────────── */

    /// @notice CI GUARD: pins rate (25 bps), Weself treasury wiring, 0.25% on
    ///         sweep(), and 0% on refund().
    function test_CI_FeeParameters() public {
        assertEq(receiver.FEE_BPS(), 25, "FEE_BPS drifted from 25");
        assertEq(factory.treasury(), treasury, "factory treasury drifted");

        bytes32 cid = keccak256("ci-claim-receiver");
        bytes32 id = factory.bind(cid, beneficiary);
        ClaimReceiver fresh = ClaimReceiver(factory.ensureReceiver(id));
        assertEq(fresh.treasury(), treasury, "clone treasury is not Weself treasury");

        // 0% refund check.
        _fund(address(fresh), usd(500));
        vm.prank(beneficiary);
        fresh.refund(debtor, usd(100), bytes32(0));
        assertEq(fresh.accruedFees(), 0, "refund must never charge a fee");

        // 0.25% sweep check: 400 * 25 / 10000 = 1 USDC.
        fresh.sweep();
        assertEq(fresh.accruedFees(), usd(1), "sweep must accrue exactly 1 USDC on 400");

        uint256 before = usdc.balanceOf(treasury);
        vm.prank(treasury);
        fresh.withdrawFees(usd(1));
        assertEq(usdc.balanceOf(treasury) - before, usd(1), "fee did not land at Weself treasury");
    }
}
