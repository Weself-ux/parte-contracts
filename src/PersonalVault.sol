// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IWeselfVaultFactory} from "./interfaces/IWeselfVaultFactory.sol";

/*
 * PARTE - PersonalVault (v2)
 *
 * The single-user spending hub. Every solo money-out feature routes through
 * this one contract: bill pay, merchant payment, paying a Jubile order solo,
 * sending to a person, and spend-and-save into Safemi Flex. GroupVault handles
 * the multi-party pool; this handles the individual.
 *
 * It is NOT Safemi. Safemi is money that is hard to spend (goals, locks,
 * penalties). This is the opposite: a flat, liquid balance that is easy to
 * spend. No goals, no locks, no penalties, no maturity.
 *
 * It is NOT GroupVault. No admin, no approvers, no pro-rata refunds. One owner,
 * their own money, they direct it out.
 *
 * WHAT WESELF CAN DO:   nothing. No admin withdraw, no upgrade path, no
 *                       owner-settable recipient. Weself pulls fees only.
 * WHAT THE OWNER DOES:  deposits their own USDC (or receives plain ERC-20
 *                       inflows from PolicyExecutor rules or Jubile order
 *                       refunds, auto-reconciled via _syncFlex), withdraws it
 *                       to any address for free (own wallet, own Safemi Flex
 *                       vault, or solo Jubile escrow), and spends it OUT to
 *                       external payees at 0.25%.
 *
 * FEES (method-based, per the ecosystem ruling & Ruling C2):
 *   spend(payee, ...)          0.25% - every external settlement (bill pay,
 *                              external merchant, P2P send).
 *   withdrawFlex(amt, to)      FREE  - 0% cross-app & own-money moves:
 *                                (1) cash out to own wallet,
 *                                (2) atomic spend-and-save into own Safemi Flex
 *                                    (batched with spend() via Multicall3From
 *                                    aggregate3; no PolicyExecutor pull from
 *                                    PersonalVault),
 *                                (3) solo Jubile escrow funding (batched with
 *                                    JubileEscrowFactory.open() via
 *                                    Multicall3From aggregate3, delivering
 *                                    exact buyer_total with zero shortfall).
 *
 * No floats. Integer minor units only. Fee rounds DOWN (favours the user).
 */
contract PersonalVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @dev 0.25% = 25 bps. Immutable ceiling matches Parte GroupVault.
    uint256 public constant FEE_BPS = 25;
    uint256 private constant BPS_DENOMINATOR = 10_000;

    IERC20 public usdc;
    address public treasury;
    address public owner;

    bool public initialised;

    /// @dev The single liquid balance. Not the raw wallet balance - a
    ///      vault-held balance the cross-app "wallet" display sums.
    uint256 public flexBalance;

    /// @dev Accrued protocol fees from spend(). Pulled by treasury, never
    ///      pushed. Not part of flexBalance - never spendable by the owner.
    uint256 public accruedFees;

    event Initialised(address indexed owner);
    event Deposited(address indexed owner, uint256 amount, bytes32 ref);
    event FlexSynced(uint256 delta);
    event Withdrawn(address indexed owner, address indexed recipient, uint256 amount);
    event Spent(address indexed payee, uint256 gross, uint256 fee, bytes32 ref);
    event FeesWithdrawn(address indexed treasury, uint256 amount);

    error AlreadyInitialised();
    error ZeroAddr();
    error ZeroAmount();
    error NotOwner(address caller);
    error NotTreasury();
    error InsufficientFlex(uint256 requested, uint256 available);
    error NothingToWithdraw();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        _;
    }

    /// @dev Locks the IMPLEMENTATION so it can never be initialised directly.
    ///      Clones bypass the constructor, so they stay initialisable once.
    constructor() {
        initialised = true;
    }

    /// @dev Clones cannot use constructors. Callable exactly once, by the
    ///      factory, immediately after cloneDeterministic.
    function initialise(address _usdc, address _treasury, address _owner) external {
        if (initialised) revert AlreadyInitialised();
        if (_usdc == address(0) || _treasury == address(0) || _owner == address(0)) {
            revert ZeroAddr();
        }
        initialised = true;
        usdc = IERC20(_usdc);
        treasury = _treasury;
        owner = _owner;
        emit Initialised(_owner);
    }

    /* INFLOW RECONCILIATION -------------------------------------------------- */

    /// @notice Total spendable/withdrawable Flex balance including any
    ///         unreconciled plain ERC-20 inflows (PolicyExecutor standing
    ///         rules or Jubile escrow refunds). Strictly excludes accruedFees.
    function availableFlex() external view returns (uint256) {
        return flexBalance + _uncreditedInflow();
    }

    /// @notice Reconcile any plain ERC-20 inflows into flexBalance. Callable
    ///         by anyone: pure accounting sync that never moves funds and never
    ///         touches accruedFees.
    function syncFlex() external nonReentrant returns (uint256 delta) {
        delta = _syncFlex();
    }

    function _uncreditedInflow() internal view returns (uint256) {
        uint256 bal = usdc.balanceOf(address(this));
        uint256 accounted = flexBalance + accruedFees;
        if (bal <= accounted) return 0;
        return bal - accounted;
    }

    function _syncFlex() internal returns (uint256 delta) {
        delta = _uncreditedInflow();
        if (delta > 0) {
            flexBalance += delta;
            emit FlexSynced(delta);
        }
    }

    /* MONEY IN --------------------------------------------------------------- */

    /// @notice Deposit the owner's own USDC into the vault. Requires prior
    ///         approve(). Reconciles any pending plain ERC-20 inflows first so
    ///         the fee-on-transfer balance-delta check stays exact.
    function depositToFlex(uint256 amount, bytes32 ref) external onlyOwner nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _syncFlex();
        uint256 balanceBefore = usdc.balanceOf(address(this));
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        // Reject a fee-on-transfer token that credits less than requested.
        if (usdc.balanceOf(address(this)) - balanceBefore != amount) revert ZeroAmount();
        flexBalance += amount;
        emit Deposited(owner, amount, ref);
    }

    /* MONEY OUT - FREE (0% cross-app & own-money moves) --------------------- */

    /// @notice Withdraw the owner's own funds to any address, FREE (0%).
    ///         Serves three paths under Ruling C2:
    ///           1. Cash out to the owner's own wallet.
    ///           2. Atomic spend-and-save into the owner's Safemi Flex vault,
    ///              batched with spend() via Multicall3From.aggregate3 (no
    ///              PolicyExecutor pull from PersonalVault).
    ///           3. Solo Jubile escrow funding, batched with
    ///              JubileEscrowFactory.open() via Multicall3From.aggregate3
    ///              (0% cross-app, delivering exact buyer_total).
    /// @dev    Reconciles any plain ERC-20 inflows (PolicyExecutor routing or
    ///         Jubile order refunds) before checking flexBalance. Owner-only,
    ///         so never a redirection vector.
    function withdrawFlex(uint256 amount, address recipient) external onlyOwner nonReentrant {
        if (recipient == address(0)) revert ZeroAddr();
        if (amount == 0) revert ZeroAmount();
        _syncFlex();
        if (amount > flexBalance) revert InsufficientFlex(amount, flexBalance);
        flexBalance -= amount;
        usdc.safeTransfer(recipient, amount);
        emit Withdrawn(owner, recipient, amount);
    }

    /* MONEY OUT - 0.25% (external settlement) ------------------------------- */

    /// @notice Spend to an external payee: a bill, an external merchant, or a
    ///         person. Charges 0.25% of gross. The payee receives gross - fee;
    ///         the fee accrues to treasury. Solo Jubile checkout and Safemi
    ///         spend-and-save use free withdrawFlex() instead (Ruling C2).
    /// @dev    Reconciles any plain ERC-20 inflows before checking flexBalance.
    ///         grossAmount is debited from flexBalance in full. The backend
    ///         computes the gross needed to net a target and passes it here -
    ///         the contract charges 25 bps on whatever gross it is given, same
    ///         as GroupVault. No on-chain gross-up.
    function spend(address payee, uint256 grossAmount, bytes32 ref)
        external
        onlyOwner
        nonReentrant
    {
        if (payee == address(0)) revert ZeroAddr();
        if (grossAmount == 0) revert ZeroAmount();
        _syncFlex();
        if (grossAmount > flexBalance) revert InsufficientFlex(grossAmount, flexBalance);

        // ROUNDS DOWN. Deliberate: favours the user over the treasury.
        uint256 fee = (grossAmount * FEE_BPS) / BPS_DENOMINATOR;
        uint256 net = grossAmount - fee;

        flexBalance -= grossAmount;
        accruedFees += fee;

        usdc.safeTransfer(payee, net);
        emit Spent(payee, grossAmount, fee, ref);
    }

    /* FEES ------------------------------------------------------------------- */

    /// @notice Treasury pulls accrued fees. Never pushed. Not an admin path
    ///         over user funds - accruedFees is disjoint from flexBalance and
    ///         only ever grows from spend()'s own fee.
    function withdrawFees(uint256 amount) external nonReentrant {
        if (msg.sender != treasury) revert NotTreasury();
        if (amount == 0) revert ZeroAmount();
        if (amount > accruedFees) revert NothingToWithdraw();
        accruedFees -= amount;
        usdc.safeTransfer(treasury, amount);
        emit FeesWithdrawn(treasury, amount);
    }
}

/*
 * PARTE - PersonalVaultFactory (v2)
 *
 * Same bind/idFor pattern as GroupVaultFactory and SafemiFactory, so
 * PolicyExecutor treats all three identically. The ONE difference from
 * GroupVaultFactory: isSoleOwner returns the real owner match, not always
 * false - because a personal vault IS sole-owned, so a user's own standing
 * rules (e.g. Tiplyfi earnings or GroupVault refund routing) MAY route into
 * it. (Spend-and-save goes OUT atomically via Multicall3From + withdrawFlex,
 * not via PolicyExecutor pulling from PersonalVault.)
 *
 * salt = idFor(weselfId, owner) = keccak256(abi.encode(weselfId, owner)).
 * Owner in the salt is the squat fix. A stranger binding a weselfId with
 * themselves lands at a different address that harms nobody.
 */
contract PersonalVaultFactory is IWeselfVaultFactory {
    using Clones for address;

    address public immutable implementation;
    address public immutable usdc;
    address public immutable treasury;

    /// @dev The owner recorded at bind. owner != 0 doubles as "is bound?".
    mapping(bytes32 => address) private _ownerOf;

    mapping(bytes32 => address) public vaultOf;
    address[] public allVaults;

    event Bound(bytes32 indexed id, address indexed owner);
    event VaultCreated(bytes32 indexed id, address indexed vault, address indexed owner);

    error ZeroOwner();
    error NotBound();

    constructor(address _implementation, address _usdc, address _treasury) {
        if (_implementation == address(0) || _usdc == address(0) || _treasury == address(0)) {
            revert ZeroOwner();
        }
        implementation = _implementation;
        usdc = _usdc;
        treasury = _treasury;
    }

    /// @notice The layer-2 id: CREATE2 salt AND the key PolicyExecutor freezes
    ///         at registration. Owner in the salt is the squat fix.
    /// @dev    abi.encode, never encodePacked - must match @weself/core.
    function idFor(bytes32 weselfId, address owner) public pure returns (bytes32) {
        return keccak256(abi.encode(weselfId, owner));
    }

    /// @notice Record the owner of a personal vault before any deploy. The
    ///         caller (Parte's relayer or the owner) supplies the owner, so a
    ///         relayer can bind on the owner's behalf without being the owner.
    ///         Permissionless and idempotent: repeating the same (weselfId,
    ///         owner) returns id immediately without re-emitting Bound.
    function bind(bytes32 weselfId, address owner) external returns (bytes32 id) {
        if (owner == address(0)) revert ZeroOwner();
        id = idFor(weselfId, owner);
        if (_ownerOf[id] != address(0)) return id;
        _ownerOf[id] = owner;
        emit Bound(id, owner);
    }

    /// @notice Deploy the clone for id, or return it. Idempotent. Reverts
    ///         NotBound for an unbound id.
    function ensureVault(bytes32 id) external returns (address vault) {
        address boundOwner = _ownerOf[id];
        if (boundOwner == address(0)) revert NotBound();

        vault = implementation.predictDeterministicAddress(id, address(this));
        if (vault.code.length == 0) {
            implementation.cloneDeterministic(id);
            PersonalVault(vault).initialise(usdc, treasury, boundOwner);
            vaultOf[id] = vault;
            allVaults.push(vault);
            emit VaultCreated(id, vault, boundOwner);
        }
    }

    /* VIEWS (IWeselfVaultFactory) ------------------------------------------- */

    function predictVault(bytes32 id) public view returns (address) {
        return implementation.predictDeterministicAddress(id, address(this));
    }

    function isDeployed(bytes32 id) external view returns (bool) {
        return predictVault(id).code.length > 0;
    }

    /// @notice TRUE iff account is the bound owner. A personal vault is sole-
    ///         owned, so a standing rule MAY route into it - this is what
    ///         distinguishes it from GroupVaultFactory (always false). Never
    ///         reverts for an unbound id (returns false).
    function isSoleOwner(bytes32 id, address account) external view returns (bool) {
        return _ownerOf[id] == account && account != address(0);
    }

    function ownerOf(bytes32 id) external view returns (address) {
        return _ownerOf[id];
    }

    function vaultCount() external view returns (uint256) {
        return allVaults.length;
    }
}
