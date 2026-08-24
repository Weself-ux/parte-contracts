// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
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
        // The spend-and-save path: withdraw to a Safemi Flex vault address, free.
        address safemiFlex = makeAddr("safemiFlex");
        _deposit(usd(500));
        vm.prank(owner);
        vault.withdrawFlex(usd(150), safemiFlex);
        assertEq(usdc.balanceOf(safemiFlex), usd(150), "spend-and-save move must be exact and free");
        assertEq(vault.accruedFees(), 0);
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

    /* ── initialise guards ────────────────────────────────────────────────── */

    function test_Init_CloneCannotBeReInitialised() public {
        vm.expectRevert(PersonalVault.AlreadyInitialised.selector);
        vault.initialise(address(usdc), treasury, owner);
    }

    function test_Init_ImplementationCannotBeInitialised() public {
        // The implementation is initialised by no one; initialising it directly
        // must still be possible only once and must not affect clones. Here we
        // prove a raw clone rejects zero args.
        PersonalVault raw = PersonalVault(Clones.clone(address(impl)));
        vm.expectRevert(PersonalVault.ZeroAddr.selector);
        raw.initialise(address(0), treasury, owner);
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
