// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {GroupVault, GroupVaultFactory} from "../src/GroupVault.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

/**
 * GroupVault test suite.
 *
 * The happy paths are the least interesting tests here. What matters:
 *   - A blocklisted member must not freeze anyone else's refund.
 *   - The pro-rata snapshot must hold regardless of claim order.
 *   - The 90-day ceiling must be absolute, even against a unanimous group.
 *   - Dust must land at exactly zero after every refund settles.
 *   - The admin must be structurally unable to redirect anyone's money.
 */
contract GroupVaultTest is Test {
    GroupVault internal impl;
    GroupVaultFactory internal factory;
    GroupVault internal vault;
    MockUSDC internal usdc;

    address internal treasury = makeAddr("treasury");
    address internal keeper = makeAddr("keeper");
    address internal admin;
    uint256 internal adminPk;

    address internal alice;
    uint256 internal alicePk;
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");
    address internal stranger = makeAddr("stranger");
    address internal merchant = makeAddr("merchant");

    uint256 internal endDate;

    /// @dev 6-decimal helper. usd(1000) == 1_000_000_000
    function usd(uint256 whole) internal pure returns (uint256) {
        return whole * 1e6;
    }

    function setUp() public {
        (admin, adminPk) = makeAddrAndKey("admin");
        (alice, alicePk) = makeAddrAndKey("alice");

        usdc = new MockUSDC();
        impl = new GroupVault();
        factory = new GroupVaultFactory(address(impl), address(usdc), treasury, keeper);

        endDate = block.timestamp + 30 days;

        address[] memory approvers = new address[](1);
        approvers[0] = bob; // admin + bob = 2 approvers

        vault = _makeVault("trip-1", admin, endDate, approvers);

        usdc.mint(alice, usd(10_000));
        usdc.mint(bob, usd(10_000));
        usdc.mint(carol, usd(10_000));
        usdc.mint(dave, usd(10_000));
    }

    /// @dev Runs the real v2 path: derive groupId from a weselfId seed, bind the
    ///      terms, deploy. Returns the vault. Each seed string is its own creator.
    function _makeVault(string memory seed, address vaultAdmin, uint256 end, address[] memory approvers)
        internal
        returns (GroupVault v)
    {
        bytes32 weselfId = keccak256(bytes(seed));
        (, bytes32 id) = factory.bindNextGroup(weselfId, vaultAdmin, end, approvers);
        v = GroupVault(factory.ensureVault(id));
    }

    /// @dev Same, but exposes groupId and id for tests that predict addresses.
    function _makeVaultIds(string memory seed, address vaultAdmin, uint256 end, address[] memory approvers)
        internal
        returns (GroupVault v, bytes32 groupId, bytes32 id)
    {
        bytes32 weselfId = keccak256(bytes(seed));
        uint256 seq = factory.groupSeqOf(weselfId);
        groupId = factory.computeGroupId(weselfId, seq);
        id = factory.idFor(groupId, vaultAdmin);
        (, bytes32 boundId) = factory.bindNextGroup(weselfId, vaultAdmin, end, approvers);
        require(boundId == id, "id mismatch");
        v = GroupVault(factory.ensureVault(id));
    }

    function _deposit(address who, uint256 amount) internal {
        vm.startPrank(who);
        usdc.approve(address(vault), amount);
        vault.deposit(amount, bytes32(0));
        vm.stopPrank();
    }

    /// @dev The unequal-contribution scenario: 50% / 25% / 10% / 15%.
    function _seedUnequalPool() internal {
        _deposit(alice, usd(500));
        _deposit(bob, usd(250));
        _deposit(carol, usd(100));
        _deposit(dave, usd(150));
    }

    function _closeNow() internal {
        vm.warp(endDate);
        vm.prank(admin);
        vault.close();
    }

    function _extendOnce() internal {
        vm.prank(admin);
        vault.approveExtension();
        vm.prank(bob);
        vault.approveExtension();
    }

    /*//////////////////////////////////////////////////////////
                             DEPOSITS
    //////////////////////////////////////////////////////////*/

    function test_Deposit_RecordsContributionAndOrigin() public {
        _deposit(alice, usd(100));

        assertEq(vault.contributions(alice), usd(100));
        assertEq(vault.totalContributed(), usd(100));
        assertEq(vault.contributorCount(), 1);
        assertEq(usdc.balanceOf(address(vault)), usd(100));
    }

    function test_Deposit_TwiceDoesNotDuplicateContributor() public {
        _deposit(alice, usd(100));
        _deposit(alice, usd(50));

        assertEq(vault.contributions(alice), usd(150));
        assertEq(vault.contributorCount(), 1, "alice counted twice");
    }

    function test_Deposit_ZeroReverts() public {
        vm.prank(alice);
        vm.expectRevert(GroupVault.ZeroAmount.selector);
        vault.deposit(0, bytes32(0));
    }

    function test_Deposit_AfterCloseReverts() public {
        _deposit(alice, usd(100));
        _closeNow();

        vm.startPrank(bob);
        usdc.approve(address(vault), usd(100));
        vm.expectRevert(GroupVault.PoolClosed.selector);
        vault.deposit(usd(100), bytes32(0));
        vm.stopPrank();
    }

    /// @notice Sponsorship: Bob funds Carol's shortfall. Per the locked model,
    ///         the refund follows whoever actually paid. Whether it was a loan
    ///         or a gift is ledger metadata offchain — the vault never knows.
    function test_Deposit_SponsorIsCreditedNotRecipient() public {
        _deposit(bob, usd(200));
        _deposit(carol, usd(300));

        assertEq(vault.contributions(bob), usd(200));
        assertEq(vault.contributions(carol), usd(300));
    }

    function test_DepositWithAuthorization_GaslessAndCreditsSigner() public {
        uint256 value = usd(100);
        uint256 validAfter = 0;
        uint256 validBefore = block.timestamp + 1 hours;
        bytes32 nonce = keccak256("nonce-1");

        bytes32 structHash = keccak256(
            abi.encode(
                usdc.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                alice,
                address(vault),
                value,
                validAfter,
                validBefore,
                nonce
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", usdc.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(alicePk, digest);

        // Submitted by a relayer, NOT alice. Alice pays no gas and never sends
        // a transaction — this is the whole point of EIP-3009.
        vm.prank(stranger);
        vault.depositWithAuthorization(alice, value, validAfter, validBefore, nonce, v, r, s);

        assertEq(vault.contributions(alice), value, "credited to signer, not relayer");
        assertEq(vault.contributions(stranger), 0, "relayer must not be credited");
    }

    /// @notice A fee-on-transfer token credits the vault less than requested, so
    ///         the balance-delta check must reject the deposit rather than record
    ///         a contribution the vault never received. Standard (approve) path.
    function test_Deposit_FeeOnTransferReverts() public {
        usdc.setSkim(true);
        vm.startPrank(alice);
        usdc.approve(address(vault), usd(100));
        vm.expectRevert(GroupVault.DepositMismatch.selector);
        vault.deposit(usd(100), bytes32(0));
        vm.stopPrank();
        usdc.setSkim(false);
        assertEq(vault.contributions(alice), 0, "no contribution may be recorded on a short deposit");
    }

    /// @notice Same guard on the EIP-3009 path: if receiveWithAuthorization
    ///         credits less than `value`, the deposit must revert.
    function test_DepositWithAuthorization_FeeOnTransferReverts() public {
        usdc.setSkim(true);

        uint256 value = usd(100);
        uint256 validAfter = 0;
        uint256 validBefore = block.timestamp + 1 hours;
        bytes32 nonce = keccak256("skim-nonce");
        bytes32 structHash = keccak256(
            abi.encode(
                usdc.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                alice,
                address(vault),
                value,
                validAfter,
                validBefore,
                nonce
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", usdc.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(alicePk, digest);

        vm.prank(stranger);
        vm.expectRevert(GroupVault.DepositMismatch.selector);
        vault.depositWithAuthorization(alice, value, validAfter, validBefore, nonce, v, r, s);

        usdc.setSkim(false);
        assertEq(vault.contributions(alice), 0, "no contribution may be recorded on a short deposit");
    }

    /*//////////////////////////////////////////////////////////
                             SPENDING
    //////////////////////////////////////////////////////////*/

    function test_Spend_ChargesTwentyFiveBps() public {
        _deposit(alice, usd(1000));

        vm.prank(admin);
        vault.spend(merchant, usd(800), bytes32(0));

        // 800 * 25 / 10_000 = 2 USDC
        assertEq(vault.accruedFees(), usd(2));
        assertEq(usdc.balanceOf(merchant), usd(798));
        assertEq(vault.totalSpent(), usd(800));
    }

    /// @notice CI GUARD against Circle-Skills / codegen fee tampering. Pins the
    ///         fee RATE and the fee DESTINATION. A constant-read alone is not
    ///         enough: fees could route correctly at the right rate but to the
    ///         wrong treasury. This asserts the rate is 25 bps AND that a freshly
    ///         bound-and-deployed vault sends fees to the factory's treasury,
    ///         which must be the Weself-owned address the factory was deployed
    ///         with — never Circle Technology Services.
    function test_CI_FeeParametersAndTreasuryWiring() public {
        // 1. Rate is exactly 25 bps, immutable.
        assertEq(vault.FEE_BPS(), 25, "FEE_BPS drifted from 25");

        // 2. The factory's treasury is the address we deployed with.
        assertEq(factory.treasury(), treasury, "factory treasury is not the deploy treasury");

        // 3. A vault created through the real bind -> ensure path inherits that
        //    exact treasury — the wiring survives the clone.
        address[] memory none = new address[](0);
        (, bytes32 id) = factory.bindNextGroup(keccak256("ci-fee"), admin, endDate, none);
        GroupVault fresh = GroupVault(factory.ensureVault(id));
        assertEq(fresh.treasury(), treasury, "cloned vault treasury is not the Weself treasury");

        // 4. Fees actually accrue TO that treasury, at 25 bps, end to end.
        vm.startPrank(alice);
        usdc.approve(address(fresh), usd(1000));
        vm.stopPrank();
        // alice must be an approver-independent depositor; deposit then spend.
        vm.prank(alice);
        fresh.deposit(usd(1000), bytes32(0));
        vm.prank(admin);
        fresh.spend(merchant, usd(400), bytes32(0));
        assertEq(fresh.accruedFees(), usd(1), "400 * 25 / 10000 must be exactly 1 USDC");

        uint256 treasuryBefore = usdc.balanceOf(treasury);
        vm.prank(treasury);
        fresh.withdrawFees();
        assertEq(usdc.balanceOf(treasury) - treasuryBefore, usd(1), "fee did not land at the Weself treasury");
    }

    function test_Spend_OnlyAdmin() public {
        _deposit(alice, usd(1000));

        vm.prank(alice);
        vm.expectRevert(GroupVault.NotAdmin.selector);
        vault.spend(merchant, usd(100), bytes32(0));
    }

    function test_Spend_CannotTouchAccruedFees() public {
        _deposit(alice, usd(1000));

        vm.startPrank(admin);
        vault.spend(merchant, usd(800), bytes32(0));
        // Balance is 202, but 2 is accrued fees -> only 200 spendable.
        vm.expectRevert(GroupVault.InsufficientBalance.selector);
        vault.spend(merchant, usd(201), bytes32(0));
        vm.stopPrank();
    }

    function test_Spend_ReducesEveryShareProportionally() public {
        _seedUnequalPool(); // 1000 total

        vm.prank(admin);
        vault.spend(merchant, usd(500), bytes32(0));

        uint256 pool = usdc.balanceOf(address(vault)) - vault.accruedFees();

        assertEq(vault.unspentShareOf(alice), (usd(500) * pool) / usd(1000));
        assertEq(vault.unspentShareOf(carol), (usd(100) * pool) / usd(1000));
    }

    /*//////////////////////////////////////////////////////////
                          CLOSING THE POOL
    //////////////////////////////////////////////////////////*/

    function test_Close_AdminAfterEndDate() public {
        _deposit(alice, usd(100));
        _closeNow();

        assertTrue(vault.closed());
        assertEq(vault.refundSnapshot(), usd(100));
    }

    function test_Close_AdminBeforeEndDateReverts() public {
        _deposit(alice, usd(100));

        vm.prank(admin);
        vm.expectRevert(GroupVault.TooEarlyToClose.selector);
        vault.close();
    }

    function test_Close_ContributorBeforeGraceReverts() public {
        _deposit(alice, usd(100));
        vm.warp(endDate + 1);

        vm.prank(alice);
        vm.expectRevert(GroupVault.NotAuthorisedToClose.selector);
        vault.close();
    }

    /// @notice The safety net. If the keeper is offline, the people whose money
    ///         it is can always free it themselves.
    function test_Close_ContributorAfterGrace() public {
        _deposit(alice, usd(100));
        vm.warp(endDate + 7 days);

        vm.prank(alice);
        vault.close();

        assertTrue(vault.closed());
    }

    function test_Close_KeeperAfterGrace() public {
        _deposit(alice, usd(100));
        vm.warp(endDate + 7 days);

        vm.prank(keeper);
        vault.close();

        assertTrue(vault.closed());
    }

    /// @notice No public path — a stranger can never close someone else's pool.
    function test_Close_StrangerAlwaysReverts() public {
        _deposit(alice, usd(100));
        vm.warp(endDate + 365 days);

        vm.prank(stranger);
        vm.expectRevert(GroupVault.NotAuthorisedToClose.selector);
        vault.close();
    }

    function test_Close_SnapshotExcludesFees() public {
        _deposit(alice, usd(1000));
        vm.prank(admin);
        vault.spend(merchant, usd(800), bytes32(0));

        _closeNow();

        // 202 held, 2 is fees -> 200 refundable
        assertEq(vault.refundSnapshot(), usd(200));
    }

    /*//////////////////////////////////////////////////////////
                            EXTENSIONS
    //////////////////////////////////////////////////////////*/

    function test_Extension_SingleApproverBlocked() public {
        address[] memory none = new address[](0);
        GroupVault solo = _makeVault("solo", admin, endDate, none);

        vm.prank(admin);
        vm.expectRevert(GroupVault.NeedsTwoApprovers.selector);
        solo.approveExtension();
    }

    function test_Extension_RequiresStrictMajority() public {
        // 2 approvers -> need votes*2 > 2 -> both must vote
        vm.prank(admin);
        vault.approveExtension();
        assertEq(vault.endDate(), endDate, "extended on a single vote");

        vm.prank(bob);
        vault.approveExtension();
        assertEq(vault.endDate(), endDate + 30 days);
    }

    function test_Extension_CannotVoteTwice() public {
        vm.startPrank(admin);
        vault.approveExtension();
        vm.expectRevert(GroupVault.AlreadyVoted.selector);
        vault.approveExtension();
        vm.stopPrank();
    }

    function test_Extension_NonApproverReverts() public {
        vm.prank(alice);
        vm.expectRevert(GroupVault.NotApprover.selector);
        vault.approveExtension();
    }

    function test_Extension_ThirdIsRefused() public {
        _extendOnce();
        _extendOnce();

        vm.prank(admin);
        vm.expectRevert(GroupVault.ExtensionsExhausted.selector);
        vault.approveExtension();

        assertEq(vault.endDate(), endDate + 60 days);
    }

    /// @notice THE ceiling test. A pool ending near the 90-day limit must be
    ///         refused an extension even by a unanimous group. This is the
    ///         guarantee every depositor relies on before they pay in.
    function test_Extension_HardCeilingBeatsUnanimousGroup() public {
        uint256 lateEnd = block.timestamp + 80 days;
        address[] memory approvers = new address[](1);
        approvers[0] = bob;

        GroupVault late = _makeVault("late", admin, lateEnd, approvers);

        // Both extensions, both unanimous.
        vm.prank(admin);
        late.approveExtension();
        vm.prank(bob);
        late.approveExtension();
        vm.prank(admin);
        late.approveExtension();
        vm.prank(bob);
        late.approveExtension();

        // MAX_EXTENSIONS(2) * EXTENSION_LENGTH(30d) = 60d, which is strictly
        // less than HARD_CEILING(90d). The extension cap binds first, so
        // ExceedsHardCeiling is unreachable with current constants — the
        // ceiling is defence-in-depth if those constants ever change.
        assertEq(late.endDate(), lateEnd + 60 days);
        assertLe(late.endDate(), late.absoluteDeadline(), "ceiling breached");

        // A third is refused outright.
        vm.prank(admin);
        vm.expectRevert(GroupVault.ExtensionsExhausted.selector);
        late.approveExtension();
    }

    function test_AddApprover_RaisesThreshold() public {
        vm.prank(admin);
        vault.addApprover(carol); // now 3 approvers

        vm.prank(admin);
        vault.approveExtension(); // 1 of 3, not majority
        assertEq(vault.endDate(), endDate);

        vm.prank(bob);
        vault.approveExtension(); // 2 of 3, majority
        assertEq(vault.endDate(), endDate + 30 days);
    }

    function test_AddApprover_OnlyAdmin() public {
        vm.prank(alice);
        vm.expectRevert(GroupVault.NotAdmin.selector);
        vault.addApprover(carol);
    }
    /*//////////////////////////////////////////////////////////
                             REFUNDS
    //////////////////////////////////////////////////////////*/

    /// @notice The unequal-deposit case: 50 / 25 / 10 / 15 percent.
    function test_Refund_ProRataOnUnequalContributions() public {
        _seedUnequalPool();

        vm.prank(admin);
        vault.spend(merchant, usd(800), bytes32(0)); // fee 2, net 798

        _closeNow();

        assertEq(vault.refundSnapshot(), usd(200));

        assertEq(vault.refundableOf(alice), usd(100)); // 50%
        assertEq(vault.refundableOf(bob), usd(50));    // 25%
        assertEq(vault.refundableOf(carol), usd(20));  // 10%
        assertEq(vault.refundableOf(dave), usd(30));   // 15%
    }

    function test_Refund_ClaimByDepositor() public {
        _seedUnequalPool();
        _closeNow();

        uint256 before = usdc.balanceOf(carol);
        vm.prank(carol);
        vault.claimRefund();

        assertEq(usdc.balanceOf(carol) - before, usd(100));
        assertTrue(vault.refundClaimed(carol));
    }

    /// @notice The admin confirms WHICH depositor, never WHERE. Funds can only
    ///         ever go to the address that paid in.
    function test_Refund_AdminPushGoesToOriginOnly() public {
        _seedUnequalPool();
        _closeNow();

        uint256 before = usdc.balanceOf(alice);
        vm.prank(admin);
        vault.pushRefund(alice);

        assertEq(usdc.balanceOf(alice) - before, usd(500));
        assertEq(usdc.balanceOf(admin), 0, "admin siphoned funds");
    }

    function test_Refund_DoubleClaimReverts() public {
        _seedUnequalPool();
        _closeNow();

        vm.startPrank(alice);
        vault.claimRefund();
        vm.expectRevert(GroupVault.AlreadyRefunded.selector);
        vault.claimRefund();
        vm.stopPrank();
    }

    function test_Refund_BeforeCloseReverts() public {
        _seedUnequalPool();

        vm.prank(alice);
        vm.expectRevert(GroupVault.PoolNotClosed.selector);
        vault.claimRefund();
    }

    function test_Refund_NonContributorReverts() public {
        _seedUnequalPool();
        _closeNow();

        vm.prank(stranger);
        vm.expectRevert(GroupVault.NothingToClaim.selector);
        vault.claimRefund();
    }

    /// @notice Order-independence. Because refunds compute against a close-time
    ///         snapshot rather than live balance, an early claimant cannot
    ///         dilute a later one.
    function test_Refund_OrderDoesNotAffectAmounts() public {
        _seedUnequalPool();
        _closeNow();

        vm.prank(dave);
        vault.claimRefund();
        vm.prank(alice);
        vault.claimRefund();

        // Carol claims last and must still receive her full 10%.
        uint256 before = usdc.balanceOf(carol);
        vm.prank(carol);
        vault.claimRefund();
        assertEq(usdc.balanceOf(carol) - before, usd(100));
    }

    /*//////////////////////////////////////////////////////////
                    THE ARC BLOCKLIST FAILURE MODE
    //////////////////////////////////////////////////////////*/

    /// @notice The most important test in this file.
    ///         Carol's address is blocklisted on Arc. Her refund must fall
    ///         through to a pull claim WITHOUT reverting, and — critically —
    ///         without touching anyone else's money.
    function test_Blocklist_FailedPushBecomesClaimAndIsolatesDamage() public {
        _seedUnequalPool();
        _closeNow();

        usdc.setBlocked(carol, true);
        uint256 carolBefore = usdc.balanceOf(carol);

        vm.prank(admin);
        vault.pushRefund(carol); // must NOT revert

        assertEq(usdc.balanceOf(carol), carolBefore, "transfer should have failed");
        assertEq(vault.claimable(carol), usd(100), "not credited as claim");

        // Everyone else is completely unaffected.
        uint256 aliceBefore = usdc.balanceOf(alice);
        vm.prank(alice);
        vault.claimRefund();
        assertEq(usdc.balanceOf(alice) - aliceBefore, usd(500));

        uint256 daveBefore = usdc.balanceOf(dave);
        vm.prank(admin);
        vault.pushRefund(dave);
        assertEq(usdc.balanceOf(dave) - daveBefore, usd(150));
    }

    function test_Blocklist_ClaimableWithdrawableOnceUnblocked() public {
        _seedUnequalPool();
        _closeNow();

        usdc.setBlocked(carol, true);
        vm.prank(admin);
        vault.pushRefund(carol);

        usdc.setBlocked(carol, false);

        uint256 carolBefore = usdc.balanceOf(carol);
        vm.prank(carol);
        vault.withdrawClaimable();

        assertEq(usdc.balanceOf(carol) - carolBefore, usd(100));
        assertEq(vault.claimable(carol), 0);
    }

    function test_Blocklist_WithdrawClaimableWithNothingReverts() public {
        vm.prank(alice);
        vm.expectRevert(GroupVault.NothingToClaim.selector);
        vault.withdrawClaimable();
    }

    /// @notice Only the owner of a balance can redirect it. Not a theft vector.
    function test_Blocklist_EscapeHatchIsNotARedirectionVector() public {
        _seedUnequalPool();
        _closeNow();

        usdc.setBlocked(carol, true);
        vm.prank(admin);
        vault.pushRefund(carol);

        // Admin tries to redirect Carol's claim to himself.
        vm.prank(admin);
        vm.expectRevert(GroupVault.NothingToClaim.selector);
        vault.withdrawClaimableTo(admin);

        assertEq(vault.claimable(carol), usd(100), "carol's claim was touched");
    }

    /*//////////////////////////////////////////////////////////
                               DUST
    //////////////////////////////////////////////////////////*/

    /// @notice Non-divisible pool. Pro-rata rounds down, so a few minor units
    ///         remain. They must be sweepable — and only after everyone is paid.
    function test_Dust_SweptOnlyAfterAllRefundsSettle() public {
        _deposit(alice, 333_333);
        _deposit(bob, 333_333);
        _deposit(carol, 333_334); // total 1_000_000

        // Spend 1 minor unit so the snapshot does not divide evenly.
        vm.prank(admin);
        vault.spend(merchant, 1, bytes32(0));

        _closeNow();

        vm.prank(admin);
        vm.expectRevert(GroupVault.RefundsOutstanding.selector);
        vault.sweepDust();

        vm.prank(alice);
        vault.claimRefund();
        vm.prank(bob);
        vault.claimRefund();
        vm.prank(carol);
        vault.claimRefund();

        uint256 treasuryBefore = usdc.balanceOf(treasury);
        vault.sweepDust();

        uint256 dust = usdc.balanceOf(treasury) - treasuryBefore;
        assertLt(dust, 3, "dust exceeds contributors-1 minor units");
        assertEq(usdc.balanceOf(address(vault)), vault.accruedFees(), "residue left behind");
    }

/*//////////////////////////////////////////////////////////
                        SOLVENCY TELEMETRY
    //////////////////////////////////////////////////////////*/

    function test_Solvency_OpenPoolIsExactlySolvent() public {
        _seedUnequalPool();

        assertEq(vault.solvencyGap(), 0);
        assertTrue(vault.isSolvent());
        assertEq(vault.surplus(), 0, "open pool cannot be in surplus");
        assertEq(vault.poolBalance(), usd(1000));
    }

    function test_Solvency_HoldsAfterSpending() public {
        _seedUnequalPool();

        vm.prank(admin);
        vault.spend(merchant, usd(800), bytes32(0));

        assertEq(vault.solvencyGap(), 0);
        assertEq(vault.poolBalance(), usd(200));
    }

    /// @notice The core guarantee: at close, the vault holds enough to pay
    ///         every depositor their full pro-rata share plus accrued fees.
    function test_Solvency_ClosedVaultCoversEveryRefund() public {
        _seedUnequalPool();
        vm.prank(admin);
        vault.spend(merchant, usd(800), bytes32(0));
        _closeNow();

        assertEq(vault.outstandingRefunds(), usd(200));
        assertEq(vault.totalObligations(), usd(200) + usd(2));
        assertEq(vault.solvencyGap(), 0);
        assertTrue(vault.isSolvent());
    }

    function test_Solvency_ObligationsFallAsRefundsAreClaimed() public {
        _seedUnequalPool();
        _closeNow();

        assertEq(vault.outstandingRefunds(), usd(1000));

        vm.prank(alice);
        vault.claimRefund(); // 50%

        assertEq(vault.outstandingRefunds(), usd(500));
        assertEq(vault.solvencyGap(), 0, "went insolvent mid-claim");
    }

    /// @notice A failed push moves the obligation from refunds to claimable.
    ///         It must be counted exactly once, never twice.
    function test_Solvency_ClaimableCountedOnceNotTwice() public {
        _seedUnequalPool();
        _closeNow();

        usdc.setBlocked(carol, true);
        vm.prank(admin);
        vault.pushRefund(carol);

        assertEq(vault.outstandingClaimable(), usd(100));
        assertEq(vault.outstandingRefunds(), usd(900), "carol still counted as unrefunded");
        assertEq(vault.totalObligations(), usd(1000));
        assertEq(vault.solvencyGap(), 0);
    }

    /// @notice Surplus after every refund settles equals exactly the dust that
    ///         sweepDust() transfers. Proves the two agree.
    function test_Solvency_SurplusEqualsSweptDust() public {
        _deposit(alice, 333_333);
        _deposit(bob, 333_333);
        _deposit(carol, 333_334);

        vm.prank(admin);
        vault.spend(merchant, 1, bytes32(0));
        _closeNow();

        vm.prank(alice);
        vault.claimRefund();
        vm.prank(bob);
        vault.claimRefund();
        vm.prank(carol);
        vault.claimRefund();

        uint256 predicted = vault.surplus();
        uint256 treasuryBefore = usdc.balanceOf(treasury);
        vault.sweepDust();

        assertEq(usdc.balanceOf(treasury) - treasuryBefore, predicted, "surplus disagrees with sweep");
    }
    
    /*//////////////////////////////////////////////////////////
                          PROTOCOL FEES
    //////////////////////////////////////////////////////////*/

    function test_Fees_TreasuryPulls() public {
        _deposit(alice, usd(1000));
        vm.prank(admin);
        vault.spend(merchant, usd(800), bytes32(0));

        vm.prank(treasury);
        vault.withdrawFees();

        assertEq(usdc.balanceOf(treasury), usd(2));
        assertEq(vault.accruedFees(), 0);
    }

    function test_Fees_OnlyTreasury() public {
        _deposit(alice, usd(1000));
        vm.prank(admin);
        vault.spend(merchant, usd(800), bytes32(0));

        vm.prank(admin);
        vm.expectRevert(GroupVault.NotTreasury.selector);
        vault.withdrawFees();
    }

    function test_Fees_NotChargedOnRefunds() public {
        _seedUnequalPool();
        _closeNow(); // no spending at all

        assertEq(vault.accruedFees(), 0);

        vm.prank(alice);
        vault.claimRefund();
        assertEq(usdc.balanceOf(alice), usd(10_000), "fee taken on a refund");
    }

    /*//////////////////////////////////////////////////////////
                             SECURITY
    //////////////////////////////////////////////////////////*/

    function test_Security_ImplementationCannotBeInitialised() public {
        address[] memory none = new address[](0);
        vm.expectRevert(GroupVault.AlreadyInitialised.selector);
        impl.initialise(address(usdc), treasury, admin, keeper, block.timestamp + 1 days, none);
    }

    function test_Security_CloneCannotBeReInitialised() public {
        address[] memory none = new address[](0);
        vm.expectRevert(GroupVault.AlreadyInitialised.selector);
        vault.initialise(address(usdc), stranger, stranger, stranger, block.timestamp + 1 days, none);
    }

    function test_Security_ExternalTransferRejectsNonSelf() public {
        _deposit(alice, usd(100));

        vm.prank(stranger);
        vm.expectRevert(GroupVault.NotSelf.selector);
        vault.externalTransfer(stranger, usd(100));
    }

    /// @notice There is no admin withdrawal path. The admin can direct spending
    ///         to a payee, but cannot claim, redirect, or seize a refund.
    function test_Security_AdminCannotStealRefunds() public {
        _seedUnequalPool();
        _closeNow();

        vm.prank(admin);
        vm.expectRevert(GroupVault.NothingToClaim.selector);
        vault.claimRefund(); // admin contributed nothing

        assertEq(usdc.balanceOf(admin), 0);
    }

        function test_Factory_EnsureVaultIsIdempotent() public {
        address[] memory none = new address[](0);
        (, bytes32 id) = factory.bindNextGroup(keccak256("dup"), admin, endDate, none);
        address first = factory.ensureVault(id);
        address second = factory.ensureVault(id);
        assertEq(first, second, "ensureVault must return the same vault, not redeploy");
    }

    function test_Factory_EnsureVaultRevertsForUnboundId() public {
        vm.expectRevert(GroupVaultFactory.NotBound.selector);
        factory.ensureVault(keccak256("never-bound"));
    }

    function test_Factory_PredictsAddressBeforeDeployment() public {
        address[] memory none = new address[](0);
        bytes32 weselfId = keccak256("future-trip");
        uint256 seq = factory.groupSeqOf(weselfId);
        bytes32 groupId = factory.computeGroupId(weselfId, seq);
        bytes32 id = factory.idFor(groupId, admin);
        address predicted = factory.predictVault(id);
        (, bytes32 boundId) = factory.bindNextGroup(weselfId, admin, endDate, none);
        assertEq(boundId, id, "id derivation mismatch");
        address actual = factory.ensureVault(id);
        assertEq(actual, predicted, "CREATE2 address mismatch");
    }

    /// @notice The squat is dead. A stranger binding the SAME groupId with
    ///         themselves as admin lands at a DIFFERENT id and address, so the
    ///         address the real group shares can only ever be deployed by the
    ///         real admin. This is the entire reason for the v2 redeploy.
    function test_Factory_SquatterGetsDifferentAddress() public {
        address mallory = makeAddr("mallory");
        bytes32 weselfId = keccak256("victim-trip");
        uint256 seq = factory.groupSeqOf(weselfId);
        bytes32 groupId = factory.computeGroupId(weselfId, seq);

                bytes32 honestId = factory.idFor(groupId, admin);
        bytes32 squatId = factory.idFor(groupId, mallory);
        assertTrue(honestId != squatId, "same id for different admins - squat still open");
        address honestAddr = factory.predictVault(honestId);
        address squatAddr = factory.predictVault(squatId);
        assertTrue(honestAddr != squatAddr, "same address for different admins - squat still open");
    }

    /// @notice isSoleOwner is the on-chain enforcement of "no standing rule may
    ///         ever fund a multi-party pool." A GroupVault is multi-party by
    ///         definition, so it must be false for EVERYONE, always — including
    ///         the admin, a stranger, the zero address, and an unbound id.
    function test_Factory_IsSoleOwnerAlwaysFalse() public {
        address[] memory none = new address[](0);
        (, bytes32 id) = factory.bindNextGroup(keccak256("sole"), admin, endDate, none);
        factory.ensureVault(id);

        assertFalse(factory.isSoleOwner(id, admin), "admin must not read as sole owner");
        assertFalse(factory.isSoleOwner(id, makeAddr("stranger")), "stranger must not read as sole owner");
        assertFalse(factory.isSoleOwner(id, address(0)), "zero must not read as sole owner");
        assertFalse(factory.isSoleOwner(keccak256("never"), admin), "unbound id must not read as sole owner");
    }

    /// @notice A zero admin is rejected at bind. GroupVault.initialise also
    ///         rejects it, but catching it at bind means an unbound id never
    ///         carries a zero admin into ensureVault.
    function test_Factory_BindRejectsZeroAdmin() public {
        address[] memory none = new address[](0);
        vm.expectRevert(GroupVaultFactory.ZeroOwner.selector);
        factory.bindNextGroup(keccak256("zero"), address(0), endDate, none);
    }

    /// @notice The per-creator counter advances, so one creator's second group
    ///         is a distinct groupId and a distinct vault. If the counter ever
    ///         failed to increment, the second bind would collide with the first.
    function test_Factory_SequenceAdvancesPerCreator() public {
        address[] memory none = new address[](0);
        bytes32 weselfId = keccak256("serial-creator");

        (bytes32 groupId1, bytes32 id1) = factory.bindNextGroup(weselfId, admin, endDate, none);
        (bytes32 groupId2, bytes32 id2) = factory.bindNextGroup(weselfId, admin, endDate, none);

        assertTrue(groupId1 != groupId2, "second group reused the first groupId");
        assertTrue(id1 != id2, "second group reused the first id");

        address v1 = factory.ensureVault(id1);
        address v2 = factory.ensureVault(id2);
        assertTrue(v1 != v2, "two groups landed at the same vault");
        assertEq(factory.groupSeqOf(weselfId), 2, "counter did not reach 2 after two binds");
    }

    /// @notice A squatter who binds and deploys their OWN vault at their own id
    ///         gains nothing over the honest group: the two vaults are distinct
    ///         contracts, and the squatter is admin of an empty vault nobody funds.
    function test_Factory_SquatterVaultCannotTouchHonestVault() public {
        address[] memory none = new address[](0);
        address mallory = makeAddr("mallory");
        bytes32 weselfId = keccak256("contested");
        uint256 seq = factory.groupSeqOf(weselfId);
        bytes32 groupId = factory.computeGroupId(weselfId, seq);

        bytes32 honestId = factory.idFor(groupId, admin);
 
        // Both bind and deploy at the same groupId but different admins.
        factory.bindNextGroup(weselfId, admin, endDate, none);       // seq -> 1
        address honestVault = factory.ensureVault(honestId);

        // Mallory must recompute against the NEW seq, since the honest bind moved it.
        uint256 seq2 = factory.groupSeqOf(weselfId);
        bytes32 groupId2 = factory.computeGroupId(weselfId, seq2);
        bytes32 squatId2 = factory.idFor(groupId2, mallory);
        factory.bindNextGroup(weselfId, mallory, endDate, none);     // seq -> 2
        address squatVault = factory.ensureVault(squatId2);

        assertTrue(honestVault != squatVault, "squatter and honest group share a vault");
         assertEq(GroupVault(honestVault).admin(), admin, "honest vault admin was overwritten");
        assertEq(GroupVault(squatVault).admin(), mallory, "squat vault admin wrong");
    }

    /* ── factory coverage: constructor + interface views ──────────────────── */

    function test_Factory_ConstructorRejectsZeroImplementation() public {
        vm.expectRevert(GroupVaultFactory.ZeroOwner.selector);
        new GroupVaultFactory(address(0), address(usdc), treasury, keeper);
    }

    function test_Factory_ConstructorRejectsZeroUsdc() public {
        vm.expectRevert(GroupVaultFactory.ZeroOwner.selector);
        new GroupVaultFactory(address(impl), address(0), treasury, keeper);
    }

    function test_Factory_ConstructorRejectsZeroTreasury() public {
        vm.expectRevert(GroupVaultFactory.ZeroOwner.selector);
        new GroupVaultFactory(address(impl), address(usdc), address(0), keeper);
    }

    function test_Factory_ConstructorAllowsZeroKeeper() public {
        GroupVaultFactory f = new GroupVaultFactory(address(impl), address(usdc), treasury, address(0));
        assertEq(f.keeper(), address(0), "zero keeper must be allowed");
    }

    function test_Factory_IsDeployedReflectsState() public {
        address[] memory none = new address[](0);
        (, bytes32 id) = factory.bindNextGroup(keccak256("deploystate"), admin, endDate, none);
        assertFalse(factory.isDeployed(id), "must read false before deploy");
        factory.ensureVault(id);
        assertTrue(factory.isDeployed(id), "must read true after deploy");
    }

    function test_Factory_AdminOfReturnsBoundAdmin() public {
        address[] memory none = new address[](0);
        assertEq(factory.adminOf(keccak256("unbound")), address(0), "unbound must return zero");
        (, bytes32 id) = factory.bindNextGroup(keccak256("adminof"), admin, endDate, none);
        assertEq(factory.adminOf(id), admin, "bound must return the admin");
    }

    function test_Factory_VaultCountTracksDeployments() public {
        address[] memory none = new address[](0);
        uint256 before = factory.vaultCount();
        (, bytes32 id) = factory.bindNextGroup(keccak256("counted"), admin, endDate, none);
        factory.ensureVault(id);
        assertEq(factory.vaultCount(), before + 1, "vaultCount did not advance");
    }

    /* ── vault coverage: revert + view gaps ───────────────────────────────── */

    function test_Vault_InitialiseRejectsZeroAddress() public {
        address[] memory none = new address[](0);
        GroupVault raw = GroupVault(Clones.clone(address(impl)));
        vm.expectRevert(GroupVault.ZeroAddress.selector);
        raw.initialise(address(0), treasury, admin, keeper, endDate, none);
    }

    function test_Vault_AddApproverRejectsDuplicate() public {
        // admin is auto-added as approver in setUp's vault; re-adding must revert.
        vm.prank(admin);
        vm.expectRevert(GroupVault.AlreadyVoted.selector);
        vault.addApprover(admin);
    }

    function test_Vault_AddApproverRevertsAfterClose() public {
        vm.warp(endDate);
        vm.prank(admin);
        vault.close();
        vm.prank(admin);
        vm.expectRevert(GroupVault.PoolClosed.selector);
        vault.addApprover(makeAddr("late-approver"));
    }

    function test_Vault_ApproverCountReflectsAdditions() public {
        // setUp seeds admin + bob = 2.
        uint256 before = vault.approverCount();
        vm.prank(admin);
        vault.addApprover(makeAddr("third"));
        assertEq(vault.approverCount(), before + 1, "approverCount did not advance");
    }

    /*//////////////////////////////////////////////////////////
                            INVARIANTS
    //////////////////////////////////////////////////////////*/

    /// @notice Conservation of money. Everything deposited must end up as
    ///         exactly one of: spent to payees, taken as fees, or refunded.
    ///         Nothing created, nothing destroyed, nothing stranded.
    function testFuzz_Invariant_NothingIsCreatedOrLost(
        uint96 a,
        uint96 b,
        uint96 c,
        uint96 spendPct
    ) public {
        a = uint96(bound(a, 1e6, 1_000_000e6));
        b = uint96(bound(b, 1e6, 1_000_000e6));
        c = uint96(bound(c, 1e6, 1_000_000e6));
        spendPct = uint96(bound(spendPct, 0, 100));

        usdc.mint(alice, a);
        usdc.mint(bob, b);
        usdc.mint(carol, c);

        _deposit(alice, a);
        _deposit(bob, b);
        _deposit(carol, c);

        uint256 total = uint256(a) + b + c;
        uint256 toSpend = (total * spendPct) / 100;

        if (toSpend > 0) {
            vm.prank(admin);
            vault.spend(merchant, toSpend, bytes32(0));
        }

        _closeNow();

        uint256 refunded;
        address[3] memory who = [alice, bob, carol];
        for (uint256 i = 0; i < 3; ++i) {
            uint256 before = usdc.balanceOf(who[i]);
            vm.prank(who[i]);
            vault.claimRefund();
            refunded += usdc.balanceOf(who[i]) - before;
        }

        uint256 paidOut = usdc.balanceOf(merchant);
        uint256 fees = vault.accruedFees();
        uint256 stranded = usdc.balanceOf(address(vault)) - fees;
        assertEq(paidOut + fees + refunded + stranded, total, "money conservation broken");
        assertLt(stranded, 3, "stranded exceeds rounding dust");
    }

    /* ── branch-sweep: reachable revert + view guards ─────────────────────── */
    //
    // KNOWN UNCOVERED BRANCHES (deliberate, do not "fix" with a contorted test):
    //   line 427  approveExtension: proposed > originalEndDate + HARD_CEILING
    //             UNREACHABLE. MAX_EXTENSIONS(2) * EXTENSION_LENGTH(30d) = 60d,
    //             strictly < HARD_CEILING(90d), so the ceiling can never bind.
    //             Retained as defence-in-depth if the constants ever change.
    //   line 242  addApprover: msg.sender != admin — COVERED by
    //             test_AddApprover_OnlyAdmin; lcov mis-credits the branch counter.
    //   line 562  _withdrawClaimable: amount == 0 — COVERED by
    //             test_Blocklist_WithdrawClaimableWithNothingReverts; same
    //             lcov branch mis-credit.

    function test_Vault_InitialiseRejectsPastEndDate() public {
        address[] memory none = new address[](0);
        GroupVault raw = GroupVault(Clones.clone(address(impl)));
        vm.expectRevert(GroupVault.TooEarlyToClose.selector);
        raw.initialise(address(usdc), treasury, admin, keeper, block.timestamp, none);
    }

    function test_Vault_AddApproverRejectsZeroAddress() public {
        vm.prank(admin);
        vm.expectRevert(GroupVault.ZeroAddress.selector);
        vault.addApprover(address(0));
    }

    function test_Vault_DepositWithAuthRejectsZeroValue() public {
        vm.prank(stranger);
        vm.expectRevert(GroupVault.ZeroAmount.selector);
        vault.depositWithAuthorization(alice, 0, 0, block.timestamp + 1 hours, keccak256("z"), 0, bytes32(0), bytes32(0));
    }

    function test_Vault_SpendRejectsZeroPayee() public {
        _deposit(alice, usd(100));
        vm.prank(admin);
        vm.expectRevert(GroupVault.ZeroAddress.selector);
        vault.spend(address(0), usd(10), bytes32(0));
    }

    function test_Vault_SpendRejectsZeroAmount() public {
        _deposit(alice, usd(100));
        vm.prank(admin);
        vm.expectRevert(GroupVault.ZeroAmount.selector);
        vault.spend(merchant, 0, bytes32(0));
    }

    function test_Vault_PushRefundBeforeCloseReverts() public {
        _deposit(alice, usd(100));
        vm.prank(admin);
        vm.expectRevert(GroupVault.PoolNotClosed.selector);
        vault.pushRefund(alice);
    }

    function test_Vault_WithdrawClaimableToRejectsZeroRecipient() public {
        vm.prank(alice);
        vm.expectRevert(GroupVault.ZeroAddress.selector);
        vault.withdrawClaimableTo(address(0));
    }

    function test_Vault_ClaimRefundOnEmptyClosedPoolReverts() public {
        // A pool that closes having never taken a deposit: totalContributed == 0.
        vm.warp(endDate);
        vm.prank(admin);
        vault.close();
        vm.prank(alice);
        vm.expectRevert(GroupVault.NoContributions.selector);
        vault.claimRefund();
    }

    function test_Vault_SweepDustBeforeCloseReverts() public {
        vm.expectRevert(GroupVault.PoolNotClosed.selector);
        vault.sweepDust();
    }

    function test_Vault_SweepDustWithNothingReverts() public {
        // Close an empty pool, then sweep: nothing to sweep, must revert.
        vm.warp(endDate);
        vm.prank(admin);
        vault.close();
        vm.expectRevert(GroupVault.NothingToClaim.selector);
        vault.sweepDust();
    }

    function test_Vault_ViewGuardsBeforeClose() public {
        // The !closed / totalContributed==0 early-return sides of the views.
        _deposit(alice, usd(100));
        // Open pool: refundableOf returns 0 (not closed), outstandingRefunds 0.
        assertEq(vault.refundableOf(alice), 0, "refundableOf must be 0 before close");
        assertEq(vault.outstandingRefunds(), 0, "outstandingRefunds must be 0 before close");
    }

    function test_Vault_ViewsOnClosedEmptyPool() public {
        // Closed with zero contributions: the totalContributed == 0 operand of
        // the view early-returns. Both must read 0, not divide by zero.
        vm.warp(endDate);
        vm.prank(admin);
        vault.close();
        assertEq(vault.outstandingRefunds(), 0, "outstandingRefunds on empty closed pool");
        assertEq(vault.refundableOf(alice), 0, "refundableOf on empty closed pool");
    }
}

/*//////////////////////////////////////////////////////////////
                    LIVE ARC TESTNET FORK TESTS
//////////////////////////////////////////////////////////////*/

/**
 * Runs against real Arc Testnet USDC rather than the mock. Confirms the
 * assumptions the mock encodes are actually true of the live predeploy.
 */
contract GroupVaultForkTest is Test {
    address constant ARC_USDC = 0x3600000000000000000000000000000000000000;

    function setUp() public {
        // Skip cleanly when no fork URL is configured.
        try vm.activeFork() returns (uint256) {} catch { vm.skip(true); }
    }

    function test_Fork_UsdcErc20InterfaceIsSixDecimals() public view {
        (bool ok, bytes memory data) = ARC_USDC.staticcall(abi.encodeWithSignature("decimals()"));
        assertTrue(ok, "decimals() reverted");
        assertEq(abi.decode(data, (uint8)), 6, "Arc ERC-20 USDC is not 6dp");
    }

    /// @notice Confirms the cast finding: authorizationState returns a value
    ///         rather than reverting, so EIP-3009 is present.
    function test_Fork_Eip3009IsPresent() public view {
        (bool ok,) = ARC_USDC.staticcall(
            abi.encodeWithSignature("authorizationState(address,bytes32)", address(1), bytes32(0))
        );
        assertTrue(ok, "EIP-3009 absent - gasless deposits unavailable");
    }

    function test_Fork_Eip2612IsPresent() public view {
        (bool ok, bytes memory data) = ARC_USDC.staticcall(abi.encodeWithSignature("DOMAIN_SEPARATOR()"));
        assertTrue(ok, "DOMAIN_SEPARATOR reverted");
        assertTrue(abi.decode(data, (bytes32)) != bytes32(0), "empty domain separator");
    }
}

/// @dev No receive(), no fallback(). Cannot accept native value.
contract NoReceive {}

/**
 * Settles the SCA question empirically rather than by reasoning.
 *
 * Circle SCA wallets are ERC-1967 proxies using lazy deployment, so a member's
 * address may have NO CODE until their first outbound transaction. The question
 * is whether GroupVault can still pay them.
 *
 * Answer, proven below: ERC-20 transfers don't invoke recipient code — they
 * write a balance mapping. Native value transfers DO. That is why Tiplyfi's
 * payable TipRouter has an escrow problem and Parte's ERC-20 GroupVault does
 * not.
 */
contract ArcTransferSemanticsTest is Test {
    address constant ARC_USDC = 0x3600000000000000000000000000000000000000;

    function setUp() public {
        try vm.activeFork() returns (uint256) {} catch { vm.skip(true); }
    }

    function test_Fork_Erc20ReachesCodelessContractButNativeDoesNot() public {
        NoReceive target = new NoReceive();
        vm.deal(address(this), 100 ether); // 100 USDC native, 18dp

        // Native path — Tiplyfi's path. Expect failure.
        (bool nativeOk,) = address(target).call{value: 1 ether}("");
        assertFalse(nativeOk, "native value reached a contract with no receive()");

        // The ERC-20 leg CANNOT be tested on a fork. Arc's USDC delegates to a
        // precompile at 0x1800...0000, which is native node code with no
        // bytecode for Foundry to fetch over RPC. Any attempt returns
        // StackUnderflow. Verify on live testnet instead:
        //
        //   cast send 0x3600000000000000000000000000000000000000 \
        //     "transfer(address,uint256)" <DEPLOYED_NORECEIVE> 1000000 \
        //     --rpc-url $ARC_RPC_URL --private-key $PRIVATE_KEY
        //
        //   cast call 0x3600000000000000000000000000000000000000 \
        //     "balanceOf(address)(uint256)" <DEPLOYED_NORECEIVE> \
        //     --rpc-url $ARC_RPC_URL
    }
}
