// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {PullPayment} from "./primitives/PullPayment.sol";

/*
 * PARTE - ClaimReceiver & ClaimReceiverFactory
 *
 * Per-claim deterministic receive address - Parte's structural "Arc is
 * necessary" moat. Because Arc uses USDC as native gas with sub-cent fees and
 * deterministic finality, every open claim can have its own unique CREATE2
 * address. A debtor (including a ghost participant with no Parte account) pays
 * by sending USDC directly to that address from any wallet or bridge - arrival
 * IS attribution.
 *
 * NON-CUSTODIAL INVARIANT:
 *   - No admin withdrawal path, no upgrade proxy, no owner-settable recipient,
 *     no pause. Weself pulls accrued fees ONLY.
 *   - Implementation is permanently locked in its constructor.
 *   - Beneficiary is embedded in the CREATE2 salt:
 *       id = idFor(claimId, beneficiary) = keccak256(abi.encode(claimId, beneficiary))
 *     A squatter binding claimId with themselves lands at a different address
 *     that harms nobody. No mutable terms are stored at bind, so front-running
 *     cannot manipulate terms either.
 *
 * FEES (immutable, charged once on exit):
 *   - sweep()                      0.25% (FEE_BPS = 25, rounds DOWN) on exit to
 *                                  beneficiary (creditor wallet, PersonalVault,
 *                                  or GroupVault destination).
 *   - refund(to, amount, ref)      0% (FREE) - beneficiary returns overpaid or
 *                                  cancelled un-swept funds directly to payer.
 *
 * BLOCKLIST ISOLATION:
 *   - Inherits spine's vendored PullPayment primitive (delete vendored copy and
 *     import from @weself/core once a Solidity package ships).
 *   - Both sweep() and refund() route outbound value through _payOrCredit(). If
 *     a recipient is blocklisted on Arc, the call does NOT revert and never
 *     traps accruedFees or unrelated funds; the owed amount is preserved in
 *     claimable[recipient] until the block lifts.
 *   - Deliberately declares NO ZeroAddress / NothingClaimable / TransferFailed
 *     errors (owned by PullPayment).
 */
contract ClaimReceiver is PullPayment {
    using SafeERC20 for IERC20;

    /// @dev 0.25% = 25 bps. Immutable ceiling matching GroupVault & PersonalVault.
    uint256 public constant FEE_BPS = 25;
    uint256 private constant BPS_DENOMINATOR = 10_000;

    IERC20 public usdc;
    address public treasury;
    address public beneficiary;
    bytes32 public claimId;

    bool public initialised;

    /// @dev Accrued protocol fees from sweep(). Pulled by treasury, never pushed.
    uint256 public accruedFees;

    /// @dev Cumulative gross USDC swept out to beneficiary (telemetry).
    uint256 public totalSwept;

    /// @dev Cumulative USDC returned at 0% fee via refund() (telemetry).
    uint256 public totalRefunded;

    event Initialised(bytes32 indexed claimId, address indexed beneficiary);
    event Swept(address indexed beneficiary, uint256 gross, uint256 fee, bool pushed);
    event Refunded(address indexed to, uint256 amount, bytes32 indexed ref, bool pushed);
    event FeesWithdrawn(address indexed treasury, uint256 amount);

    error AlreadyInitialised();
    error ZeroAddr();
    error ZeroAmount();
    error NotBeneficiary(address caller);
    error NotTreasury();
    error NothingToSweep();
    error InsufficientAvailable(uint256 requested, uint256 available);
    error NothingToWithdraw();

    /// @dev Locks the IMPLEMENTATION so it can never be initialised directly.
    ///      Clones bypass the constructor, so they stay initialisable once.
    constructor() {
        initialised = true;
    }

    /// @dev Callable once per clone, immediately after cloneDeterministic.
    function initialise(address _usdc, address _treasury, address _beneficiary, bytes32 _claimId) external {
        if (initialised) revert AlreadyInitialised();
        if (_usdc == address(0) || _treasury == address(0) || _beneficiary == address(0)) {
            revert ZeroAddr();
        }
        initialised = true;
        usdc = IERC20(_usdc);
        treasury = _treasury;
        beneficiary = _beneficiary;
        claimId = _claimId;
        emit Initialised(_claimId, _beneficiary);
    }

    /// @inheritdoc PullPayment
    function payoutToken() public view override returns (address) {
        return address(usdc);
    }

    /* VIEWS ------------------------------------------------------------------ */

    /// @notice Un-swept USDC currently available to settle or refund. Strictly
    ///         excludes accruedFees and PullPayment's totalClaimable.
    function availableToSweep() public view returns (uint256) {
        uint256 bal = usdc.balanceOf(address(this));
        uint256 reserved = accruedFees + totalClaimable;
        if (bal <= reserved) return 0;
        return bal - reserved;
    }

    /* SETTLEMENT (0.25% ON EXIT) -------------------------------------------- */

    /// @notice Sweep all un-swept USDC to the immutable beneficiary, charging
    ///         0.25% (FEE_BPS = 25, floored). Callable by anyone (relayer,
    ///         debtor, or beneficiary) so arrival settles automatically.
    /// @dev    Uses PullPayment._payOrCredit so a blocklisted beneficiary never
    ///         reverts the sweep or traps accruedFees.
    function sweep() external nonReentrant returns (uint256 gross, uint256 fee, bool pushed) {
        gross = availableToSweep();
        if (gross == 0) revert NothingToSweep();

        // ROUNDS DOWN. Deliberate: favours the user over the treasury.
        fee = (gross * FEE_BPS) / BPS_DENOMINATOR;
        uint256 net = gross - fee;

        accruedFees += fee;
        totalSwept += gross;

        pushed = _payOrCredit(beneficiary, net);
        emit Swept(beneficiary, gross, fee, pushed);
    }

    /* REFUND / RETURN (0% FEE, BENEFICIARY-ONLY) ---------------------------- */

    /// @notice Return un-swept USDC (e.g. overpayment or cancelled claim) to a
    ///         payer at 0% fee. Callable ONLY by beneficiary, preserving strict
    ///         non-custody (Weself can never redirect funds).
    /// @dev    Uses PullPayment._payOrCredit so a blocklisted payer's return is
    ///         preserved in claimable[to] until unblocked without reverting.
    function refund(address to, uint256 amount, bytes32 ref) external nonReentrant returns (bool pushed) {
        if (msg.sender != beneficiary) revert NotBeneficiary(msg.sender);
        if (to == address(0)) revert ZeroAddr();
        if (amount == 0) revert ZeroAmount();

        uint256 available = availableToSweep();
        if (amount > available) revert InsufficientAvailable(amount, available);

        totalRefunded += amount;

        pushed = _payOrCredit(to, amount);
        emit Refunded(to, amount, ref, pushed);
    }

    /* FEES (TREASURY PULL-ONLY) --------------------------------------------- */

    /// @notice Treasury pulls accrued fees. Never pushed. Disjoint from user
    ///         funds and totalClaimable.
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
 * PARTE - ClaimReceiverFactory
 *
 * Deploys one minimal-proxy ClaimReceiver clone per (claimId, beneficiary)
 * pair. Matches the ecosystem bind / idFor CREATE2 squat-proof pattern:
 *
 *   Layer 1 (off-chain): claimId = keccak256(utf8("weself:v1:claim:" + claimUuid))
 *   Layer 2 (on-chain):  id      = idFor(claimId, beneficiary)
 *                                = keccak256(abi.encode(claimId, beneficiary))
 *
 * Bind records (claimId, beneficiary) before deployment so predictReceiver(id)
 * can be shared safely after bind, funds can arrive BEFORE the clone exists,
 * and ensureAndSweep(id) deploys + settles in a single transaction.
 */
contract ClaimReceiverFactory {
    using Clones for address;

    address public immutable implementation;
    address public immutable usdc;
    address public immutable treasury;

    struct Binding {
        bytes32 claimId;
        address beneficiary;
    }

    mapping(bytes32 => Binding) private _bindingOf;
    mapping(bytes32 => address) public receiverOf;
    address[] public allReceivers;

    event Bound(bytes32 indexed id, bytes32 indexed claimId, address indexed beneficiary);
    event ReceiverDeployed(bytes32 indexed id, address indexed receiver, address indexed beneficiary);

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

    /// @notice Layer-2 deterministic salt. abi.encode, never encodePacked.
    function idFor(bytes32 claimId, address beneficiary) public pure returns (bytes32) {
        return keccak256(abi.encode(claimId, beneficiary));
    }

    /// @notice Bind a (claimId, beneficiary) pair before sharing the predicted
    ///         receive address. Permissionless and idempotent.
    function bind(bytes32 claimId, address beneficiary) external returns (bytes32 id) {
        if (beneficiary == address(0)) revert ZeroOwner();
        id = idFor(claimId, beneficiary);
        if (_bindingOf[id].beneficiary != address(0)) return id;
        _bindingOf[id] = Binding({claimId: claimId, beneficiary: beneficiary});
        emit Bound(id, claimId, beneficiary);
    }

    /// @notice Deploy the clone for id, or return it if already deployed.
    ///         Idempotent. Reverts NotBound for an unbound id.
    function ensureReceiver(bytes32 id) public returns (address receiver) {
        Binding storage b = _bindingOf[id];
        if (b.beneficiary == address(0)) revert NotBound();

        receiver = implementation.predictDeterministicAddress(id, address(this));
        if (receiver.code.length == 0) {
            implementation.cloneDeterministic(id);
            ClaimReceiver(receiver).initialise(usdc, treasury, b.beneficiary, b.claimId);
            receiverOf[id] = receiver;
            allReceivers.push(receiver);
            emit ReceiverDeployed(id, receiver, b.beneficiary);
        }
    }

    /// @notice One-transaction settlement helper: deploys the clone if needed
    ///         (for funds that arrived pre-deploy) and sweeps to beneficiary.
    function ensureAndSweep(bytes32 id)
        external
        returns (address receiver, uint256 gross, uint256 fee, bool pushed)
    {
        receiver = ensureReceiver(id);
        (gross, fee, pushed) = ClaimReceiver(receiver).sweep();
    }

    /* VIEWS ------------------------------------------------------------------ */

    function predictReceiver(bytes32 id) public view returns (address) {
        return implementation.predictDeterministicAddress(id, address(this));
    }

    function isDeployed(bytes32 id) external view returns (bool) {
        return predictReceiver(id).code.length > 0;
    }

    function beneficiaryOf(bytes32 id) external view returns (address) {
        return _bindingOf[id].beneficiary;
    }

    function receiverCount() external view returns (uint256) {
        return allReceivers.length;
    }
}
