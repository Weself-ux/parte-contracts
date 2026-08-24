// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IWeselfVaultFactory} from "./interfaces/IWeselfVaultFactory.sol";

/*
 * PARTE - PersonalVault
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
 * WHAT THE OWNER DOES:  deposits their own USDC, withdraws it to any address
 *                       for free (own wallet, or their own Safemi Flex vault -
 *                       the spend-and-save path is just a free withdrawal to
 *                       Flex), and spends it OUT to payees at 0.25%.
 *
 * FEES (method-based, per the ecosystem ruling):
 *   spend(payee, ...)          0.25% - every external settlement (bill,
 *                              merchant, Jubile, person).
 *   withdrawFlex(amt, to)      FREE  - the owner moving their own money to
 *                              their own wallet OR their own Safemi Flex.
 *                              Cross-app internal moves are free.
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

    /* MONEY IN --------------------------------------------------------------- */

    /// @notice Deposit the owner's own USDC into the vault. Requires prior
    ///         approve(). Only the owner funds their own vault - external money
    ///         lands in the owner's UCW wallet first, then they deposit here.
    function depositToFlex(uint256 amount, bytes32 ref) external onlyOwner nonReentrant {
        if (amount == 0) revert ZeroAmount();
        uint256 balanceBefore = usdc.balanceOf(address(this));
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        // Reject a fee-on-transfer token that credits less than requested.
        if (usdc.balanceOf(address(this)) - balanceBefore != amount) revert ZeroAmount();
        flexBalance += amount;
        emit Deposited(owner, amount, ref);
    }

    /* MONEY OUT - FREE (own money to own destination) ----------------------- */

    /// @notice Withdraw the owner's own funds to any address, FREE. This is
    ///         both "cash out to my wallet" AND the spend-and-save path: to
    ///         save into Safemi Flex, the owner withdraws to their own Flex
    ///         vault address. A cross-app internal move is free by ruling.
    /// @dev    recipient is explicit - the escape hatch for a recipient whose
    ///         push would fail for a non-blocklist reason, and the mechanism by
    ///         which the owner routes to Flex. Owner-only, so never a
    ///         redirection vector.
    function withdrawFlex(uint256 amount, address recipient) external onlyOwner nonReentrant {
        if (recipient == address(0)) revert ZeroAddr();
        if (amount == 0) revert ZeroAmount();
        if (amount > flexBalance) revert InsufficientFlex(amount, flexBalance);
        flexBalance -= amount;
        usdc.safeTransfer(recipient, amount);
        emit Withdrawn(owner, recipient, amount);
    }

    /* MONEY OUT - 0.25% (external settlement) ------------------------------- */

    /// @notice Spend to an external payee: a bill, a merchant, a Jubile order,
    ///         a person. Charges 0.25% of gross. The payee receives
    ///         gross - fee; the fee accrues to treasury.
    /// @dev    grossAmount is debited from flexBalance in full. The backend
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
 * PARTE - PersonalVaultFactory
 *
 * Same bind/idFor pattern as GroupVaultFactory and SafemiFactory, so
 * PolicyExecutor treats all three identically. The ONE difference from
 * GroupVaultFactory: isSoleOwner returns the real owner match, not always
 * false - because a personal vault IS sole-owned, so a standing rule (e.g.
 * spend-and-save) MAY route into it. That is the whole point: the user's own
 * money moving under the user's own rule is allowed; a multi-party pool is not.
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
    function bind(bytes32 weselfId, address owner) external returns (bytes32 id) {
        if (owner == address(0)) revert ZeroOwner();
        id = idFor(weselfId, owner);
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
