// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {PersonalVault, PersonalVaultFactory} from "../src/PersonalVault.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

contract PersonalVaultTest is Test {
    MockUSDC usdc;
    PersonalVault impl;
    PersonalVaultFactory factory;
    PersonalVault vault;

    address owner;
    address treasury = makeAddr("treasury");
    address merchant = makeAddr("merchant");
    address stranger = makeAddr("stranger");

    bytes32 constant WID = keccak256("weself:personal:proof");

    function usd(uint256 whole) internal pure returns (uint256) {
        return whole * 1e6;
    }

    function setUp() public {
        owner = makeAddr("owner");
        usdc = new MockUSDC();
        impl = new PersonalVault();
        factory = new PersonalVaultFactory(address(impl), address(usdc), treasury);

        bytes32 id = factory.bind(WID, owner);
        vault = PersonalVault(factory.ensureVault(id));

        usdc.mint(owner, usd(10_000));
    }

    function _deposit(uint256 amount) internal {
        vm.startPrank(owner);
        usdc.approve(address(vault), amount);
        vault.depositToFlex(amount, bytes32(0));
        vm.stopPrank();
    }

    /* ── deposit ──────────────────────────────────────────────────────────── */

    function test_Deposit_CreditsFlexBalance() public {
        _deposit(usd(500));
        assertEq(vault.flexBalance(), usd(500));
        assertEq(usdc.balanceOf(address(vault)), usd(500));
    }

    function test_Deposit_OnlyOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PersonalVault.NotOwner.selector, stranger));
        vault.depositToFlex(usd(100), bytes32(0));
    }

    function test_Deposit_ZeroReverts() public {
        vm.prank(owner);
        vm.expectRevert(PersonalVault.ZeroAmount.selector);
        vault.depositToFlex(0, bytes32(0));
    }

    function test_Deposit_FeeOnTransferReverts() public {
        usdc.setSkim(true);
        vm.startPrank(owner);
        usdc.approve(address(vault), usd(100));
        vm.expectRevert(PersonalVault.ZeroAmount.selector);
        vault.depositToFlex(usd(100), bytes32(0));
        vm.stopPrank();
        usdc.setSkim(false);
        assertEq(vault.flexBalance(), 0);
    }

    /* ── withdrawFlex (FREE) ──────────────────────────────────────────────── */

    function test_WithdrawFlex_FreeToOwnWallet() public {
        _deposit(usd(500));
        uint256 before = usdc.balanceOf(owner);
        vm.prank(owner);
        vault.withdrawFlex(usd(200), owner);
        // FREE: exactly 200 out, no fee.
        assertEq(usdc.balanceOf(owner) - before, usd(200));
        assertEq(vault.flexBalance(), usd(300));
        assertEq(vault.accruedFees(), 0, "withdraw must never accrue a fee");
    }

    function test_WithdrawFlex_ToFlexAddressIsFree() public {
        // Ruling C2 atomic spend-and-save path: withdraw to a Safemi Flex vault
        // address is free (0% cross-app), batched via Multicall3From with spend().
        address safemiFlex = makeAddr("safemiFlex");
        _deposit(usd(500));
        vm.prank(owner);
        vault.withdrawFlex(usd(150), safemiFlex);
        assertEq(usdc.balanceOf(safemiFlex), usd(150), "spend-and-save move must be exact and free");
        assertEq(vault.accruedFees(), 0);
    }

    function test_WithdrawFlex_SoloJubileEscrowFundingAndRefundRoundTrip() public {
        // Ruling C2: solo Jubile checkout routes via free withdrawFlex (0% cross-app)
        // so the escrow receives exact buyer_total with zero funding shortfall.
        address jubileEscrow = makeAddr("jubileEscrow");
        _deposit(usd(1000));

        vm.prank(owner);
        vault.withdrawFlex(usd(400), jubileEscrow);
        assertEq(usdc.balanceOf(jubileEscrow), usd(400), "escrow must receive exact buyer_total");
        assertEq(vault.accruedFees(), 0, "solo Jubile checkout must charge 0% cross-app");
        assertEq(vault.flexBalance(), usd(600));

        // On cancellation/dispute, Jubile refunds via plain ERC-20 transfer back
        // to the buyer's PersonalVault. _syncFlex makes it immediately usable.
        vm.prank(jubileEscrow);
        usdc.transfer(address(vault), usd(400));
        assertEq(vault.availableFlex(), usd(1000), "refund must be visible immediately");

        uint256 ownerBefore = usdc.balanceOf(owner);
        vm.prank(owner);
        vault.withdrawFlex(usd(1000), owner);
        assertEq(usdc.balanceOf(owner) - ownerBefore, usd(1000), "full refunded balance must be withdrawable");
        assertEq(vault.flexBalance(), 0);
    }

    function test_WithdrawFlex_AtomicSpendAndSaveFlow() public {
        // Ruling C2: models Multicall3From.aggregate3 batching spend() (0.25%) +
        // withdrawFlex() (0% skim into Safemi Flex) in one owner-signed tx.
        address safemiFlex = makeAddr("safemiFlex");
        _deposit(usd(1000));

        vm.startPrank(owner);
        vault.spend(merchant, usd(400), bytes32(uint256(1))); // 0.25% = 1 USDC fee
        vault.withdrawFlex(usd(40), safemiFlex);              // 10% skim, 0% fee
        vm.stopPrank();

        assertEq(usdc.balanceOf(merchant), usd(399));
        assertEq(usdc.balanceOf(safemiFlex), usd(40));
        assertEq(vault.accruedFees(), usd(1));
        assertEq(vault.flexBalance(), usd(560));
        assertEq(vault.availableFlex(), usd(560));
    }

    function test_WithdrawFlex_OnlyOwner() public {
        _deposit(usd(500));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PersonalVault.NotOwner.selector, stranger));
        vault.withdrawFlex(usd(100), stranger);
    }

    function test_WithdrawFlex_ZeroRecipientReverts() public {
        _deposit(usd(500));
        vm.prank(owner);
        vm.expectRevert(PersonalVault.ZeroAddr.selector);
        vault.withdrawFlex(usd(100), address(0));
    }

    function test_WithdrawFlex_ZeroAmountReverts() public {
        _deposit(usd(500));
        vm.prank(owner);
        vm.expectRevert(PersonalVault.ZeroAmount.selector);
        vault.withdrawFlex(0, owner);
    }

    function test_WithdrawFlex_InsufficientReverts() public {
        _deposit(usd(100));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PersonalVault.InsufficientFlex.selector, usd(200), usd(100)));
        vault.withdrawFlex(usd(200), owner);
    }

    /* ── spend (0.25%) ────────────────────────────────────────────────────── */

    function test_Spend_ChargesTwentyFiveBps() public {
        _deposit(usd(1000));
        vm.prank(owner);
        vault.spend(merchant, usd(800), bytes32(0));
        // 800 * 25 / 10000 = 2 USDC fee; payee gets 798.
        assertEq(vault.accruedFees(), usd(2));
        assertEq(usdc.balanceOf(merchant), usd(798));
        assertEq(vault.flexBalance(), usd(200), "full gross debited from flex");
    }

    function test_Spend_FeeRoundsDown() public {
        _deposit(usd(1000));
        vm.prank(owner);
        // 100_000_001 * 25 / 10000 = 250000.0025 -> floors to 250000.
        // The dropped .0025 favours the user, never the treasury.
        vault.spend(merchant, 100_000_001, bytes32(0));
        assertEq(vault.accruedFees(), 250_000, "fee must floor from 250000.0025 to 250000");
        assertEq(usdc.balanceOf(merchant), 100_000_001 - 250_000);
    }

    function test_Spend_OnlyOwner() public {
        _deposit(usd(1000));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PersonalVault.NotOwner.selector, stranger));
        vault.spend(merchant, usd(100), bytes32(0));
    }

    function test_Spend_ZeroPayeeReverts() public {
        _deposit(usd(1000));
        vm.prank(owner);
        vm.expectRevert(PersonalVault.ZeroAddr.selector);
        vault.spend(address(0), usd(100), bytes32(0));
    }

    function test_Spend_ZeroAmountReverts() public {
        _deposit(usd(1000));
        vm.prank(owner);
        vm.expectRevert(PersonalVault.ZeroAmount.selector);
        vault.spend(merchant, 0, bytes32(0));
    }

    function test_Spend_InsufficientReverts() public {
        _deposit(usd(100));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PersonalVault.InsufficientFlex.selector, usd(200), usd(100)));
        vault.spend(merchant, usd(200), bytes32(0));
    }

    function test_Spend_OwnerCannotSpendAccruedFee() public {
        _deposit(usd(1000));
        vm.prank(owner);
        vault.spend(merchant, usd(800), bytes32(0)); // 2 fee accrued, flex now 200
        // flex is 200; the 2 USDC fee is disjoint and not spendable.
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PersonalVault.InsufficientFlex.selector, usd(200) + 1, usd(200)));
        vault.spend(merchant, usd(200) + 1, bytes32(0));
    }

    /* ── fees ─────────────────────────────────────────────────────────────── */

    function test_Fees_OnlyTreasuryPulls() public {
        _deposit(usd(1000));
        vm.prank(owner);
        vault.spend(merchant, usd(800), bytes32(0)); // 2 fee
        vm.prank(stranger);
        vm.expectRevert(PersonalVault.NotTreasury.selector);
        vault.withdrawFees(usd(2));
    }

    function test_Fees_TreasuryPullsExactAmount() public {
        _deposit(usd(1000));
        vm.prank(owner);
        vault.spend(merchant, usd(800), bytes32(0)); // 2 fee
        uint256 before = usdc.balanceOf(treasury);
        vm.prank(treasury);
        vault.withdrawFees(usd(2));
        assertEq(usdc.balanceOf(treasury) - before, usd(2));
        assertEq(vault.accruedFees(), 0);
    }

    function test_Fees_CannotPullMoreThanAccrued() public {
        _deposit(usd(1000));
        vm.prank(owner);
        vault.spend(merchant, usd(800), bytes32(0)); // 2 fee
        vm.prank(treasury);
        vm.expectRevert(PersonalVault.NothingToWithdraw.selector);
        vault.withdrawFees(usd(3));
    }

    function test_Fees_ZeroReverts() public {
        vm.prank(treasury);
        vm.expectRevert(PersonalVault.ZeroAmount.selector);
        vault.withdrawFees(0);
    }

    /* ── plain-ERC20 inflow reconciliation (syncFlex / availableFlex) ─────── */

    function test_Sync_PolicyExecutorInflowVisibleAndSyncable() public {
        address policyExecutor = makeAddr("policyExecutor");
        usdc.mint(policyExecutor, usd(250));

        // Plain ERC-20 transfer (e.g. Permit2 transferFrom via PolicyExecutor).
        vm.prank(policyExecutor);
        usdc.transfer(address(vault), usd(250));

        assertEq(vault.flexBalance(), 0, "storage not yet synced");
        assertEq(vault.availableFlex(), usd(250), "availableFlex must include uncredited inflow");

        // Anyone may trigger accounting sync; emits FlexSynced(delta).
        vm.expectEmit(false, false, false, true, address(vault));
        emit PersonalVault.FlexSynced(usd(250));
        vm.prank(stranger);
        uint256 delta = vault.syncFlex();

        assertEq(delta, usd(250));
        assertEq(vault.flexBalance(), usd(250));
        assertEq(vault.availableFlex(), usd(250));

        // Second sync with no new inflow returns 0 and emits nothing.
        vm.recordLogs();
        uint256 secondDelta = vault.syncFlex();
        assertEq(secondDelta, 0);
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_Sync_PlainInflowAutoSyncedOnSpend() public {
        address policyExecutor = makeAddr("policyExecutor");
        usdc.mint(policyExecutor, usd(400));
        vm.prank(policyExecutor);
        usdc.transfer(address(vault), usd(400));

        // Owner spends directly without calling syncFlex() first.
        vm.expectEmit(false, false, false, true, address(vault));
        emit PersonalVault.FlexSynced(usd(400));
        vm.prank(owner);
        vault.spend(merchant, usd(400), bytes32(0));

        assertEq(usdc.balanceOf(merchant), usd(399));
        assertEq(vault.accruedFees(), usd(1));
        assertEq(vault.flexBalance(), 0);
        assertEq(vault.availableFlex(), 0);
    }

    function test_Sync_PlainInflowAutoSyncedOnDepositToFlex() public {
        address jubileEscrow = makeAddr("jubileEscrow");
        usdc.mint(jubileEscrow, usd(150));
        vm.prank(jubileEscrow);
        usdc.transfer(address(vault), usd(150));

        vm.startPrank(owner);
        usdc.approve(address(vault), usd(100));
        vm.expectEmit(false, false, false, true, address(vault));
        emit PersonalVault.FlexSynced(usd(150));
        vault.depositToFlex(usd(100), bytes32(0));
        vm.stopPrank();

        assertEq(vault.flexBalance(), usd(250));
        assertEq(vault.availableFlex(), usd(250));
        assertEq(usdc.balanceOf(address(vault)), usd(250));
    }

    function test_Sync_AccruedFeesStrictlyIsolated() public {
        _deposit(usd(1000));
        vm.prank(owner);
        vault.spend(merchant, usd(800), bytes32(0)); // 2 USDC fee accrued; flex = 200

        // Sync with no plain inflow must NEVER leak accruedFees into flexBalance.
        assertEq(vault.availableFlex(), usd(200));
        assertEq(vault.syncFlex(), 0);
        assertEq(vault.flexBalance(), usd(200));
        assertEq(vault.accruedFees(), usd(2));

        // Plain inflow arrives alongside accrued fees.
        address sender = makeAddr("sender");
        usdc.mint(sender, usd(50));
        vm.prank(sender);
        usdc.transfer(address(vault), usd(50));

        assertEq(vault.availableFlex(), usd(250));
        assertEq(vault.syncFlex(), usd(50));
        assertEq(vault.flexBalance(), usd(250));
        assertEq(vault.accruedFees(), usd(2));

        // Owner still cannot withdraw or spend even 1 unit of accruedFees.
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PersonalVault.InsufficientFlex.selector, usd(250) + 1, usd(250)));
        vault.withdrawFlex(usd(250) + 1, owner);

        vm.prank(owner);
        vault.withdrawFlex(usd(250), owner);
        assertEq(vault.flexBalance(), 0);
        assertEq(vault.availableFlex(), 0);
        assertEq(usdc.balanceOf(address(vault)), usd(2));

        // Treasury pulls exact accrued fee cleanly.
        uint256 treasuryBefore = usdc.balanceOf(treasury);
        vm.prank(treasury);
        vault.withdrawFees(usd(2));
        assertEq(usdc.balanceOf(treasury) - treasuryBefore, usd(2));
        assertEq(vault.accruedFees(), 0);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function testFuzz_Sync_InflowsAndSpendsPreserveConservation(
        uint256 depositAmt,
        uint256 plainInflow,
        uint256 spendAmt
    ) public {
        depositAmt = bound(depositAmt, 1, usd(5_000));
        plainInflow = bound(plainInflow, 0, usd(5_000));
        uint256 totalIn = depositAmt + plainInflow;
        spendAmt = bound(spendAmt, 1, totalIn);

        _deposit(depositAmt);
        if (plainInflow > 0) {
            usdc.mint(address(vault), plainInflow);
        }

        assertEq(vault.availableFlex(), totalIn);

        vm.prank(owner);
        vault.spend(merchant, spendAmt, bytes32(0));

        uint256 expectedFee = (spendAmt * 25) / 10_000;
        uint256 expectedFlex = totalIn - spendAmt;
        assertEq(vault.accruedFees(), expectedFee);
        assertEq(vault.flexBalance(), expectedFlex);
        assertEq(vault.availableFlex(), expectedFlex);
        assertEq(usdc.balanceOf(address(vault)), expectedFlex + expectedFee);
    }

    /* ── initialise guards ────────────────────────────────────────────────── */

    function test_Init_CloneCannotBeReInitialised() public {
        vm.expectRevert(PersonalVault.AlreadyInitialised.selector);
        vault.initialise(address(usdc), treasury, owner);
    }

    function test_Init_ImplementationCannotBeInitialised() public {
        // Constructor locks the implementation permanently so nobody can hijack
        // it directly or emit spoofed Initialised events from its address.
        assertTrue(impl.initialised(), "implementation must be locked in constructor");
        vm.expectRevert(PersonalVault.AlreadyInitialised.selector);
        impl.initialise(address(usdc), treasury, owner);
    }

    function test_Init_CloneRejectsZeroArgs() public {
        PersonalVault raw1 = PersonalVault(Clones.clone(address(impl)));
        vm.expectRevert(PersonalVault.ZeroAddr.selector);
        raw1.initialise(address(0), treasury, owner);

        PersonalVault raw2 = PersonalVault(Clones.clone(address(impl)));
        vm.expectRevert(PersonalVault.ZeroAddr.selector);
        raw2.initialise(address(usdc), address(0), owner);

        PersonalVault raw3 = PersonalVault(Clones.clone(address(impl)));
        vm.expectRevert(PersonalVault.ZeroAddr.selector);
        raw3.initialise(address(usdc), treasury, address(0));
    }

    /* ── factory ──────────────────────────────────────────────────────────── */

    function test_Factory_PredictMatchesDeployed() public {
        bytes32 id = factory.idFor(keccak256("wid2"), owner);
        address predicted = factory.predictVault(id);
        assertFalse(factory.isDeployed(id));
        factory.bind(keccak256("wid2"), owner);
        address actual = factory.ensureVault(id);
        assertEq(actual, predicted, "CREATE2 mismatch");
        assertTrue(factory.isDeployed(id));
    }

    function test_Factory_EnsureVaultIdempotent() public {
        bytes32 id = factory.bind(keccak256("dup"), owner);
        address a = factory.ensureVault(id);
        address b = factory.ensureVault(id);
        assertEq(a, b, "ensureVault must not redeploy");
    }

    function test_Factory_EnsureVaultRevertsForUnbound() public {
        vm.expectRevert(PersonalVaultFactory.NotBound.selector);
        factory.ensureVault(keccak256("never"));
    }

    function test_Factory_BindRejectsZeroOwner() public {
        vm.expectRevert(PersonalVaultFactory.ZeroOwner.selector);
        factory.bind(keccak256("z"), address(0));
    }

    function test_Factory_BindIsIdempotent() public {
        bytes32 wid = keccak256("idempotent-bind");
        vm.recordLogs();
        bytes32 firstId = factory.bind(wid, owner);
        Vm.Log[] memory firstLogs = vm.getRecordedLogs();
        assertEq(firstLogs.length, 1, "first bind must emit Bound");

        vm.recordLogs();
        bytes32 secondId = factory.bind(wid, owner);
        Vm.Log[] memory secondLogs = vm.getRecordedLogs();
        assertEq(secondId, firstId, "repeated bind must return same id");
        assertEq(secondLogs.length, 0, "repeated bind must not re-emit Bound");
        assertEq(factory.ownerOf(firstId), owner);
    }

    function test_Factory_IdForMatchesSpineChainVector() public view {
        // Canonical @weself/core + Spine + Safemi chain-verified vector:
        // weself_id "00000000-0000-0000-0000-000000000001" under "weself:v1:user:"
        bytes32 layer1 = 0xf776c53c2d36ffac1e6fd2ee1f65dbc47b624e949fe81fcd79aea14694441dc1;
        address testOwner = 0x40C7329C3B39EBece3e0883DaF0dd1Eab6F504b7;
        bytes32 expected = 0x853537b2b565467d15dfeb22b03d80a899d228b0cab2947933b424b677e0fb29;
        assertEq(factory.idFor(layer1, testOwner), expected, "idFor drifted from @weself/core vector");
    }

    function test_Factory_SquatterGetsDifferentAddress() public {
        bytes32 wid = keccak256("contested-personal");
        address mallory = makeAddr("mallory");
        bytes32 honestId = factory.idFor(wid, owner);
        bytes32 squatId = factory.idFor(wid, mallory);
        assertTrue(honestId != squatId, "same id for different owners - squat open");
        assertTrue(
            factory.predictVault(honestId) != factory.predictVault(squatId),
            "same address for different owners - squat open"
        );
    }

    function test_Factory_IsSoleOwnerTrueForOwner() public view {
        // THE divergence from GroupVaultFactory: a personal vault IS sole-owned,
        // so a standing rule may route into it.
        bytes32 id = factory.idFor(WID, owner);
        assertTrue(factory.isSoleOwner(id, owner), "bound owner must read as sole owner");
    }

    function test_Factory_IsSoleOwnerFalseForStranger() public view {
        bytes32 id = factory.idFor(WID, owner);
        assertFalse(factory.isSoleOwner(id, stranger));
    }

    function test_Factory_IsSoleOwnerFalseForUnbound() public view {
        assertFalse(factory.isSoleOwner(keccak256("unbound"), owner));
    }

    function test_Factory_IsSoleOwnerFalseForZero() public view {
        // An unbound id has owner 0; a zero account must not match it.
        assertFalse(factory.isSoleOwner(keccak256("unbound"), address(0)));
    }

    function test_Factory_OwnerOfReturnsBoundOwner() public view {
        assertEq(factory.ownerOf(factory.idFor(WID, owner)), owner);
        assertEq(factory.ownerOf(keccak256("nope")), address(0));
    }

    function test_Factory_VaultCountTracks() public {
        uint256 before = factory.vaultCount();
        bytes32 id = factory.bind(keccak256("counted"), owner);
        factory.ensureVault(id);
        assertEq(factory.vaultCount(), before + 1);
    }

    function test_Factory_ConstructorRejectsZeroImplementation() public {
        vm.expectRevert(PersonalVaultFactory.ZeroOwner.selector);
        new PersonalVaultFactory(address(0), address(usdc), treasury);
    }

    function test_Factory_ConstructorRejectsZeroUsdc() public {
        vm.expectRevert(PersonalVaultFactory.ZeroOwner.selector);
        new PersonalVaultFactory(address(impl), address(0), treasury);
    }

    function test_Factory_ConstructorRejectsZeroTreasury() public {
        vm.expectRevert(PersonalVaultFactory.ZeroOwner.selector);
        new PersonalVaultFactory(address(impl), address(usdc), address(0));
    }

    /// @notice CI GUARD against Circle-Skills / codegen fee tampering. Pins the
    ///         rate (25 bps), the destination (Weself treasury), AND the
    ///         method-based split: spend() charges, withdrawFlex() is free. A
    ///         regeneration that starts charging the free path, changes the
    ///         rate, or reroutes the treasury fails here.
    function test_CI_FeeParametersAndMethodSplit() public {
        // 1. Rate is exactly 25 bps.
        assertEq(vault.FEE_BPS(), 25, "FEE_BPS drifted from 25");

        // 2. Factory treasury is the deploy treasury.
        assertEq(factory.treasury(), treasury, "factory treasury is not the deploy treasury");

        // 3. A vault from the real bind -> ensure path inherits that treasury.
        bytes32 id = factory.bind(keccak256("ci-personal"), owner);
        PersonalVault fresh = PersonalVault(factory.ensureVault(id));
        assertEq(fresh.treasury(), treasury, "cloned vault treasury is not the Weself treasury");

        usdc.mint(owner, usd(1000));
        vm.startPrank(owner);
        usdc.approve(address(fresh), usd(1000));
        fresh.depositToFlex(usd(1000), bytes32(0));
        vm.stopPrank();

        // 4. FREE path: withdrawFlex accrues ZERO fee.
        vm.prank(owner);
        fresh.withdrawFlex(usd(400), owner);
        assertEq(fresh.accruedFees(), 0, "withdrawFlex must never charge a fee");

        // 5. FEE path: spend charges exactly 25 bps and it lands at treasury.
        vm.prank(owner);
        fresh.spend(merchant, usd(400), bytes32(0)); // 400 * 25 / 10000 = 1
        assertEq(fresh.accruedFees(), usd(1), "spend must accrue exactly 1 USDC on 400");

        uint256 before = usdc.balanceOf(treasury);
        vm.prank(treasury);
        fresh.withdrawFees(usd(1));
        assertEq(usdc.balanceOf(treasury) - before, usd(1), "fee did not land at the Weself treasury");
    }
}
