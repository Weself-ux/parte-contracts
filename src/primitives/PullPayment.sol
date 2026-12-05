// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IERC20Minimal {
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title PullPayment
/// @notice Push-with-pull-fallback. Extracted from TipRouter, GroupVault and the
///         Safemi vault, which each implemented this independently for the same reason.
/// @dev Arc's USDC reverts transfers TO blocklisted addresses AT RUNTIME. A push that
///      reverts must never revert the caller's whole transaction, or one blocklisted
///      recipient bricks a payout for everyone. So: attempt the push, and on any
///      failure credit a claimable balance instead.
///
///      THIS IS NOT A BLOCKLIST ESCAPE HATCH, and any doc saying otherwise is wrong.
///      A blocklisted address cannot originate ANY transaction on Arc: gas is USDC,
///      so paying it is a transfer from a blocked origin. Measured against the seeded
///      address 0x70997970...79C8, which holds funds and still fails gas estimation.
///      What this primitive actually guarantees is PRESERVATION: the amount is not
///      seized, not burned, and not claimable by any operator -- there is no admin
///      path here and there must never be one -- it waits, attributable, until the
///      block lifts. withdrawClaimableTo then serves a recipient whose push failed
///      for a NON-blocklist reason, or who wants the funds at a second address.
///
///      TRANSFER CONVENTION, ecosystem doctrine: use a low-level call with an
///      explicit return check where a failed transfer must be CAUGHT and credited
///      (_payOrCredit). Where a failed transfer must REVERT the whole operation,
///      revert explicitly (here withdrawClaimableTo checks _tryTransfer and reverts
///      TransferFailed; standalone vaults such as ReferenceVault.withdrawTo use
///      SafeERC20). Never apply one blind convention throughout.
///
///      SWEEPDUST BLOCKLIST PATTERN: never gate a function (such as dust sweeping or
///      pool finalisation) on `claimable[addr] == 0` for an address that may be
///      blocklisted. Because a blocked address cannot originate a claim transaction,
///      its claimable balance cannot reach zero until the block lifts, permanently
///      blocking any function gated on it.
///
///      Deliberately absent: any assertion on this contract's own balance. Native and
///      ERC-20 USDC share one ledger on Arc, so anyone can donate dust. A zero-balance
///      assert would be a permanent, unfixable DoS on an immutable contract.
abstract contract PullPayment is ReentrancyGuard {
    /// @notice Owed balances for recipients whose push failed.
    mapping(address => uint256) public claimable;

    /// @notice Total owed across all recipients. Consumers use this for solvency views.
    uint256 public totalClaimable;

    event Paid(address indexed to, uint256 amount);
    event Credited(address indexed to, uint256 amount);
    event Claimed(address indexed account, address indexed to, uint256 amount);

    error ZeroAddress();
    error NothingClaimable();
    error TransferFailed();

    /// @notice Token this contract pays out in. Immutable in every implementation.
    function payoutToken() public view virtual returns (address);

    /// @notice Attempt to pay `to`; credit a claimable balance if the push fails.
    /// @dev Never reverts on recipient failure. Callers MUST follow checks-effects-
    ///      interactions: mutate all state before calling this.
    function _payOrCredit(address to, uint256 amount) internal returns (bool pushed) {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) return true;

        if (_tryTransfer(to, amount)) {
            emit Paid(to, amount);
            return true;
        }

        claimable[to] += amount;
        totalClaimable += amount;
        emit Credited(to, amount);
        return false;
    }

    /// @notice Claim an owed balance to an address of the caller's choosing.
    /// @dev Serves a recipient whose push failed for a non-blocklist reason, or who
    ///      wants the funds somewhere else. NOT a blocklist escape hatch: see the
    ///      contract header. A blocked address cannot call this or anything else.
    ///
    ///      Reverting is correct here -- unlike _payOrCredit, there is no unrelated
    ///      leg to protect -- so the failure path simply reverts and unwinds the
    ///      state changes above it. No manual restore: a revert already does that.
    function withdrawClaimableTo(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        amount = claimable[msg.sender];
        if (amount == 0) revert NothingClaimable();

        claimable[msg.sender] = 0;
        totalClaimable -= amount;

        if (!_tryTransfer(to, amount)) revert TransferFailed();

        emit Claimed(msg.sender, to, amount);
    }

    /// @dev Non-reverting ERC-20 transfer. Low-level call handles tokens that return
    ///      nothing as well as those returning bool. No recipient code executes on an
    ///      ERC-20 transfer, so there is no gas-griefing vector here.
    ///
    ///      The returns-false branch is UNREACHABLE with Arc USDC, which reverts and
    ///      never returns false. It is retained deliberately: payoutToken() is virtual,
    ///      this primitive is not USDC-only by construction, and a correct defensive
    ///      branch that costs nothing is not dead code.
    function _tryTransfer(address to, uint256 amount) private returns (bool) {
        (bool success, bytes memory data) = payoutToken().call(
            abi.encodeCall(IERC20Minimal.transfer, (to, amount))
        );
        return success && (data.length == 0 || abi.decode(data, (bool)));
    }
}
