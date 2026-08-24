// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IWeselfVaultFactory} from "./interfaces/IWeselfVaultFactory.sol";

/**
 * PARTE — GroupVault
 *
 * A non-custodial shared trip wallet. One clone per group.
 *
 * WHAT WESELF CAN DO:   nothing. No admin withdraw, no upgrade path, no
 *                       owner-settable recipient. Weself pulls fees only.
 * WHAT THE ADMIN DOES:  directs spending OUT to payees (any address, incl.
 *                       their own — this is how a departing member is paid
 *                       their owed share), confirms the trip ended. Can never
 *                       change a refund destination, and can take nothing once
 *                       the pool is closed.
 * EVERY DEPOSITOR GETS: a pro-rata claim on unspent funds, returned to the
 *                       address it came from, claimable no later than 90 days
 *                       past the original end date, unconditionally.
 *
 * ── ARC-SPECIFIC CONSTRAINTS ────────────────────────────────────────────────
 *
 * 1. USDC is the native gas token on Arc AND an ERC-20 at 0x3600...0000.
 *    Both interfaces share ONE balance; a precompile keeps them synchronised.
 *    All accounting here uses the ERC-20 interface at 6 decimals.
 *    This contract is deliberately NOT payable. No receive(). No msg.value.
 *
 * 2. Arc blocklists addresses. A transfer to or from one REVERTS at runtime.
 *    A batched payout containing one blocklisted recipient would revert the
 *    whole batch and freeze everyone else's funds.
 *      => every outbound transfer isolated in try/catch with a pull fallback
 *      => no loop ever pushes to more than one address per transaction
 *      => withdrawClaimableTo() escape hatch: a blocked address can still
 *         CALL, so it can still redirect its own money out
 *
 * 3. EIP-3009 verified live on Arc via cast (authorizationState returned a
 *    value; DOMAIN_SEPARATOR and nonces returned real values, so 2612 is
 *    present too). Deposits are gasless with no approve step.
 *    receiveWithAuthorization is used over transferWithAuthorization because
 *    it requires msg.sender == to, making the signature impossible to
 *    front-run out of the mempool.
 */

interface IERC3009 {
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}

contract GroupVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /*//////////////////////////////////////////////////////////
                            CONSTANTS
    //////////////////////////////////////////////////////////*/

    /// @dev Parte protocol fee on outbound spending. 25 bps = 0.25%.
    uint256 public constant FEE_BPS = 25;
    uint256 private constant BPS_DENOMINATOR = 10_000;

    uint256 public constant GRACE_PERIOD = 7 days;
    uint256 public constant EXTENSION_LENGTH = 30 days;
    uint256 public constant MAX_EXTENSIONS = 2;

    /// @dev Absolute ceiling past the ORIGINAL end date. Nothing overrides it.
    uint256 public constant HARD_CEILING = 90 days;

    /*//////////////////////////////////////////////////////////
                              STORAGE
    //////////////////////////////////////////////////////////*/

    IERC20 public usdc;
    address public treasury;
    address public admin;

    /// @dev Parte's automation address. Its ONLY power is calling close()
    ///      after the grace period. It can never move or allocate funds.
    ///      Exists so pools funded by bank/card — whose depositors have no
    ///      wallet to call with — still close on time.
    address public keeper;

    uint256 public originalEndDate;
    uint256 public endDate;
    uint8 public extensionsUsed;

    bool public initialised;
    bool public closed;

    uint256 public totalContributed;
    uint256 public totalSpent;

    /// @dev Refundable balance snapshotted at close. Refunds compute against
    ///      this, never live balance — otherwise early claimants dilute later
    ///      ones.
    uint256 public refundSnapshot;

    /// @dev Accrued protocol fees. Pulled by treasury, never pushed.
    uint256 public accruedFees;

    mapping(address => uint256) public contributions;
    mapping(address => bool) public hasContributed;
    address[] public contributors;

    mapping(address => bool) public refundClaimed;

    /// @dev Pull fallback, credited when a direct push fails.
    mapping(address => uint256) public claimable;

    /// @dev Approvers are the group's Parte account holders. Deliberately NOT
    ///      the same set as contributors — ghosts contribute but don't govern.
    mapping(address => bool) public isApprover;
    address[] public approvers;

    mapping(uint8 => mapping(address => bool)) public extensionVotes;
    mapping(uint8 => uint256) public extensionVoteCount;

    /*//////////////////////////////////////////////////////////
                              EVENTS
    //////////////////////////////////////////////////////////*/

    event Initialised(address indexed admin, uint256 endDate);
    event Deposited(address indexed from, uint256 amount, bytes32 indexed ref);
    event Spent(address indexed payee, uint256 gross, uint256 fee, bytes32 indexed ref);
    event Closed(uint256 refundSnapshot, uint256 timestamp);
    event ExtensionApproved(uint8 round, address indexed approver, uint256 votes);
    event Extended(uint8 round, uint256 newEndDate);
    event RefundPushed(address indexed to, uint256 amount);
    event RefundPending(address indexed to, uint256 amount, string reason);
    event Claimed(address indexed to, uint256 amount);
    event FeesWithdrawn(address indexed treasury, uint256 amount);
    event ApproverAdded(address indexed approver);
    event DustSwept(address indexed treasury, uint256 amount);

    /*//////////////////////////////////////////////////////////
                              ERRORS
    //////////////////////////////////////////////////////////*/

    error AlreadyInitialised();
    error NotAdmin();
    error NotApprover();
    error NotTreasury();
    error PoolClosed();
    error PoolNotClosed();
    error ZeroAmount();
    error ZeroAddress();
    error InsufficientBalance();
    error NothingToClaim();
    error AlreadyRefunded();
    error AlreadyVoted();
    error ExtensionsExhausted();
    error ExceedsHardCeiling();
    error TooEarlyToClose();
    error DepositMismatch();
    error NoContributions();
    error NotSelf();
    error RefundsOutstanding();
    error NotAuthorisedToClose();
    error NeedsTwoApprovers();

    /*//////////////////////////////////////////////////////////
                            INITIALISER
    //////////////////////////////////////////////////////////*/

    /**
     * @dev Locks the IMPLEMENTATION so it can never be initialised directly.
     *      Clones bypass the constructor, so they stay initialisable once.
     *      Without this anyone could claim admin on the implementation — it
     *      holds no funds, but it would let them emit real-looking Initialised
     *      events from the canonical address. That's a phishing surface, and
     *      closing it costs nothing.
     */
    constructor() {
        initialised = true;
    }

    function initialise(
        address _usdc,
        address _treasury,
        address _admin,
        address _keeper,
        uint256 _endDate,
        address[] calldata _approvers
    ) external {
        if (initialised) revert AlreadyInitialised();
        if (_usdc == address(0) || _treasury == address(0) || _admin == address(0)) {
            revert ZeroAddress();
        }
        if (_endDate <= block.timestamp) revert TooEarlyToClose();

        initialised = true;
        usdc = IERC20(_usdc);
        treasury = _treasury;
        admin = _admin;
        keeper = _keeper; // may be address(0) — contributors can still close
        originalEndDate = _endDate;
        endDate = _endDate;

        _addApprover(_admin);
        for (uint256 i = 0; i < _approvers.length; ++i) {
            if (_approvers[i] != address(0) && !isApprover[_approvers[i]]) {
                _addApprover(_approvers[i]);
            }
        }

        emit Initialised(_admin, _endDate);
    }

    function _addApprover(address who) private {
        isApprover[who] = true;
        approvers.push(who);
        emit ApproverAdded(who);
    }

    /**
     * @notice Admin promotes a member to approver once they open a Parte
     *         account. Additive only — approvers can never be removed, so the
     *         admin cannot shrink the electorate to win a vote.
     * @dev    Adding mid-round raises the threshold for the CURRENT round too.
     *         Deliberate: that is the safe direction. An admin can only make a
     *         vote harder to pass, never easier.
     */
    function addApprover(address who) external onlyAdmin whenOpen {
        if (who == address(0)) revert ZeroAddress();
        if (isApprover[who]) revert AlreadyVoted();
        _addApprover(who);
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    modifier whenOpen() {
        if (closed) revert PoolClosed();
        _;
    }

    /*//////////////////////////////////////////////////////////
                             DEPOSITS
    //////////////////////////////////////////////////////////*/

    /**
     * @notice Gasless deposit via EIP-3009. The depositor signs offchain;
     *         anyone (including a Parte relayer) may submit.
     *         No account required — provenance is the `from` address.
     */
    function depositWithAuthorization(
        address from,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant whenOpen {
        if (value == 0) revert ZeroAmount();

        uint256 balanceBefore = usdc.balanceOf(address(this));

        IERC3009(address(usdc)).receiveWithAuthorization(
            from, address(this), value, validAfter, validBefore, nonce, v, r, s
        );

        if (usdc.balanceOf(address(this)) - balanceBefore != value) {
            revert DepositMismatch();
        }

        _recordContribution(from, value, nonce);
    }

    /**
     * @notice Standard deposit. Requires prior approve().
     * @dev    Sponsorship: whoever pays is credited. If Bola pays 700 and
     *         Chidi pays 300, refunds split on those actuals. Whether the
     *         extra was a loan or a gift is ledger metadata offchain — the
     *         vault deliberately knows nothing about debts.
     */
    function deposit(uint256 amount, bytes32 ref) external nonReentrant whenOpen {
        if (amount == 0) revert ZeroAmount();

        uint256 balanceBefore = usdc.balanceOf(address(this));
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        if (usdc.balanceOf(address(this)) - balanceBefore != amount) {
            revert DepositMismatch();
        }

        _recordContribution(msg.sender, amount, ref);
    }

    function _recordContribution(address from, uint256 amount, bytes32 ref) private {
        if (!hasContributed[from]) {
            hasContributed[from] = true;
            contributors.push(from);
        }
        contributions[from] += amount;
        totalContributed += amount;

        emit Deposited(from, amount, ref);
    }

    /*//////////////////////////////////////////////////////////
                             SPENDING
    //////////////////////////////////////////////////////////*/

    /**
     * @notice Admin directs funds OUT to a payee (merchant, creditor, ramp).
     * @dev    Spending reduces every depositor's claim proportionally, which
     *         is what keeps "unspent share" always well-defined and removes
     *         any race between spending and closing.
     *
     *         Fee charged HERE — once, on exit. Refunds are never charged:
     *         no service was rendered on money that came back.
     *
     *         Push is deliberate here. If a payee is blocklisted the call
     *         reverts and the admin retries with a different payee. That's
     *         correct — it affects one payment, and no member's funds are at
     *         risk.
     */
    function spend(address payee, uint256 grossAmount, bytes32 ref)
        external
        onlyAdmin
        nonReentrant
        whenOpen
    {
        if (payee == address(0)) revert ZeroAddress();
        if (grossAmount == 0) revert ZeroAmount();

        uint256 available = usdc.balanceOf(address(this)) - accruedFees;
        if (grossAmount > available) revert InsufficientBalance();

        // ROUNDS DOWN. Deliberate: favours the group over the treasury.
        uint256 fee = (grossAmount * FEE_BPS) / BPS_DENOMINATOR;
        uint256 net = grossAmount - fee;

        accruedFees += fee;
        totalSpent += grossAmount;

        usdc.safeTransfer(payee, net);

        emit Spent(payee, grossAmount, fee, ref);
    }

    /*//////////////////////////////////////////////////////////
                          CLOSING THE POOL
    //////////////////////////////////////////////////////////*/

    /**
     * @notice Close the pool and snapshot the refundable balance.
     * @dev    NOT public — a stranger closing a stranger's pool is confusing
     *         and generates support load. Three authorised paths:
     *           1. ADMIN, from endDate — the confirmation popup.
     *           2. KEEPER, after grace — Parte's cron. Covers pools whose
     *              depositors paid by bank or card and have no wallet.
     *           3. ANY CONTRIBUTOR, after grace — the safety net.
     *
     *         Path 3 makes the refund guarantee real. Without it the keeper is
     *         a single point of failure: if Parte's automation stops, every
     *         pool freezes. With it, the people whose money it is can always
     *         free it themselves.
     *
     *         RESIDUAL RISK, accepted: keeper offline AND every contributor
     *         loses wallet access = pool cannot close. Vanishingly unlikely,
     *         and the alternative (public close) was rejected on UX grounds.
     */
    function close() external nonReentrant whenOpen {
        bool pastEnd = block.timestamp >= endDate;
        bool pastGrace = block.timestamp >= endDate + GRACE_PERIOD;
        bool pastCeiling = block.timestamp >= originalEndDate + HARD_CEILING;

        bool authorised;
        if (msg.sender == admin && pastEnd) {
            authorised = true;
        } else if ((pastGrace || pastCeiling) && (msg.sender == keeper || hasContributed[msg.sender])) {
            authorised = true;
        }

        if (!authorised) {
            if (!pastEnd) revert TooEarlyToClose();
            revert NotAuthorisedToClose();
        }

        closed = true;
        refundSnapshot = usdc.balanceOf(address(this)) - accruedFees;

        emit Closed(refundSnapshot, block.timestamp);
    }

    /*//////////////////////////////////////////////////////////
                            EXTENSIONS
    //////////////////////////////////////////////////////////*/

    /// @notice An approver votes to extend. Executes on strict majority.
    /// @dev    Requires at least TWO approvers. With one, the admin could roll
    ///         the deadline alone — a single-signer power over other people's
    ///         money. Blocked outright: a solo-approver pool simply closes on
    ///         schedule and everyone is refunded. Groups unlock extensions by
    ///         having a second member open a Parte account.
    function approveExtension() external nonReentrant whenOpen {
        if (!isApprover[msg.sender]) revert NotApprover();
        if (approvers.length < 2) revert NeedsTwoApprovers();
        if (extensionsUsed >= MAX_EXTENSIONS) revert ExtensionsExhausted();

        uint8 round = extensionsUsed;
        if (extensionVotes[round][msg.sender]) revert AlreadyVoted();

        extensionVotes[round][msg.sender] = true;
        uint256 votes = ++extensionVoteCount[round];

        emit ExtensionApproved(round, msg.sender, votes);

        if (votes * 2 > approvers.length) {
            uint256 proposed = endDate + EXTENSION_LENGTH;
            if (proposed > originalEndDate + HARD_CEILING) revert ExceedsHardCeiling();

            endDate = proposed;
            extensionsUsed = round + 1;

            emit Extended(round, proposed);
        }
    }

    /*//////////////////////////////////////////////////////////
                             REFUNDS
    //////////////////////////////////////////////////////////*/

    /**
     * @notice Admin triggers a refund push to one depositor.
     * @dev    Destination is IMMUTABLE — the address the money came from. The
     *         admin supplies WHICH depositor, never WHERE. There is no
     *         editable field to exploit.
     *
     *         Wrapped in try/catch. If the push fails for any reason the
     *         amount becomes a pull claim instead. One bad address can never
     *         brick anyone else's refund.
     */
    function pushRefund(address depositor) external onlyAdmin nonReentrant {
        if (!closed) revert PoolNotClosed();
        uint256 amount = _consumeRefund(depositor);
        _payOrCredit(depositor, amount);
    }

    /// @notice Any depositor may pull their own refund without the admin.
    function claimRefund() external nonReentrant {
        if (!closed) revert PoolNotClosed();
        uint256 amount = _consumeRefund(msg.sender);
        _payOrCredit(msg.sender, amount);
    }

    /// @notice Withdraw a balance credited by a failed push.
    function withdrawClaimable() external nonReentrant {
        _withdrawClaimable(msg.sender, msg.sender);
    }

    /**
     * @notice Withdraw a claimable balance to an ALTERNATE recipient.
     * @dev    The escape hatch for a FAILED PUSH — a transfer that reverted for
     *         a reason OTHER than an Arc blocklist (e.g. a contract recipient
     *         that rejected it), or an owner who simply wants the funds at a
     *         second address. It does NOT rescue a blocklisted address: on Arc
     *         a blocklisted address cannot originate any transaction at all
     *         (gas is USDC, so paying it is itself a transfer from a blocked
     *         origin), so it cannot call this. A blocklisted owner's claim
     *         waits in the vault until the block is lifted; nobody, including
     *         Weself, can move it in the meantime.
     *
     *         Only the balance owner can call it, so it is not a redirection
     *         vector — nobody else can point someone's refund elsewhere.
     */
    function withdrawClaimableTo(address recipient) external nonReentrant {
        if (recipient == address(0)) revert ZeroAddress();
        _withdrawClaimable(msg.sender, recipient);
    }

    function _withdrawClaimable(address owner, address recipient) private {
        uint256 amount = claimable[owner];
        if (amount == 0) revert NothingToClaim();

        // CEI: zero the balance BEFORE the external call, always.
        claimable[owner] = 0;
        usdc.safeTransfer(recipient, amount);

        emit Claimed(recipient, amount);
    }

    function _consumeRefund(address depositor) private returns (uint256) {
        if (refundClaimed[depositor]) revert AlreadyRefunded();
        if (totalContributed == 0) revert NoContributions();

        uint256 contribution = contributions[depositor];
        if (contribution == 0) revert NothingToClaim();

        refundClaimed[depositor] = true;

        // ROUNDS DOWN. Deliberate: rounding up would let the sum of refunds
        // exceed refundSnapshot and drain the last claimant. Residue is at
        // most (contributors - 1) minor units and is swept by sweepDust().
        return (contribution * refundSnapshot) / totalContributed;
    }

    function _payOrCredit(address to, uint256 amount) private {
        if (amount == 0) return;

        // Isolated external call. A revert here must not revert the caller.
        try this.externalTransfer(to, amount) {
            emit RefundPushed(to, amount);
        } catch {
            claimable[to] += amount;
            emit RefundPending(to, amount, "transfer failed - claim manually");
        }
    }

    /// @dev External only so it can be try/catch'd. Self-call enforced.
    function externalTransfer(address to, uint256 amount) external {
        if (msg.sender != address(this)) revert NotSelf();
        usdc.safeTransfer(to, amount);
    }

    /**
     * @notice Sweep the rounding residue left after every refund settles.
     * @dev    Only callable once EVERY contributor has been refunded and every
     *         pending claim withdrawn, so it can never touch a user's money.
     *         Callable by anyone; proceeds go to treasury regardless of caller.
     */
    function sweepDust() external nonReentrant {
        if (!closed) revert PoolNotClosed();

        for (uint256 i = 0; i < contributors.length; ++i) {
            address c = contributors[i];
            if (!refundClaimed[c] || claimable[c] != 0) revert RefundsOutstanding();
        }

        uint256 dust = usdc.balanceOf(address(this)) - accruedFees;
        if (dust == 0) revert NothingToClaim();

        usdc.safeTransfer(treasury, dust);
        emit DustSwept(treasury, dust);
    }

    /*//////////////////////////////////////////////////////////
                          PROTOCOL FEES
    //////////////////////////////////////////////////////////*/

    /// @notice Treasury pulls accrued fees. Never pushed — pull-only, per Arc.
    function withdrawFees() external nonReentrant {
        if (msg.sender != treasury) revert NotTreasury();

        uint256 amount = accruedFees;
        if (amount == 0) revert NothingToClaim();

        accruedFees = 0;
        usdc.safeTransfer(treasury, amount);

        emit FeesWithdrawn(treasury, amount);
    }

    /*//////////////////////////////////////////////////////////
                              VIEWS
    //////////////////////////////////////////////////////////*/

    /// @notice A depositor's current unspent share, live, before close.
    /// @dev    ROUNDS DOWN, matching _consumeRefund exactly. The UI must never
    ///         show a number larger than what the refund will actually pay.
    function unspentShareOf(address depositor) external view returns (uint256) {
        if (totalContributed == 0) return 0;
        uint256 pool = usdc.balanceOf(address(this)) - accruedFees;
        return (contributions[depositor] * pool) / totalContributed;
    }

    /// @notice What `depositor` will receive after close. ROUNDS DOWN.
    function refundableOf(address depositor) external view returns (uint256) {
        if (!closed || refundClaimed[depositor] || totalContributed == 0) return 0;
        return (contributions[depositor] * refundSnapshot) / totalContributed;
    }

/*//////////////////////////////////////////////////////////
                        SOLVENCY TELEMETRY
    //////////////////////////////////////////////////////////*/
    //
    // Off-chain monitoring only. These loop over contributors, so they are not
    // gas-safe for on-chain callers — never call them from a state-changing
    // function. solvencyGap() must read zero before any demo and at all times
    // in production; a non-zero value means the vault cannot honour what it
    // owes, which for a non-custodial contract should be impossible.

    /// @notice Spendable balance — everything except accrued protocol fees.
    function poolBalance() public view returns (uint256) {
        return usdc.balanceOf(address(this)) - accruedFees;
    }

    /// @notice Sum of pro-rata refunds not yet consumed. Zero before close.
    /// @dev    ROUNDS DOWN per depositor, matching _consumeRefund exactly, so
    ///         this can never understate what the vault must pay.
    function outstandingRefunds() public view returns (uint256 total) {
        if (!closed || totalContributed == 0) return 0;
        for (uint256 i = 0; i < contributors.length; ++i) {
            address c = contributors[i];
            if (!refundClaimed[c]) {
                total += (contributions[c] * refundSnapshot) / totalContributed;
            }
        }
    }

    /// @notice Sum of balances credited by failed pushes.
    /// @dev    Disjoint from outstandingRefunds by construction: claimable is
    ///         only ever written in _payOrCredit, which runs after
    ///         _consumeRefund has already set refundClaimed. No double count.
    function outstandingClaimable() public view returns (uint256 total) {
        for (uint256 i = 0; i < contributors.length; ++i) {
            total += claimable[contributors[i]];
        }
    }

    /// @notice Everything the vault owes anyone right now.
    /// @dev    Before close, every unit held is owed — unspent funds belong to
    ///         contributors pro-rata and the rest is fees. Obligations equal
    ///         the full balance by definition, so an open pool is always
    ///         exactly solvent and never in surplus.
    function totalObligations() public view returns (uint256) {
        if (!closed) return usdc.balanceOf(address(this));
        return accruedFees + outstandingRefunds() + outstandingClaimable();
    }

    /// @notice Shortfall between what is owed and what is held. MUST be zero.
    function solvencyGap() external view returns (uint256) {
        uint256 owed = totalObligations();
        uint256 held = usdc.balanceOf(address(this));
        return owed > held ? owed - held : 0;
    }

    function isSolvent() external view returns (bool) {
        return totalObligations() <= usdc.balanceOf(address(this));
    }

    /// @notice Held minus owed. After every refund settles this is the rounding
    ///         dust, and it equals exactly what sweepDust() will transfer.
    function surplus() external view returns (uint256) {
        uint256 held = usdc.balanceOf(address(this));
        uint256 owed = totalObligations();
        return held > owed ? held - owed : 0;
    }
    
    function contributorCount() external view returns (uint256) {
        return contributors.length;
    }

    function approverCount() external view returns (uint256) {
        return approvers.length;
    }

    /// @notice Latest timestamp at which this pool can still be open.
    function absoluteDeadline() external view returns (uint256) {
        return originalEndDate + HARD_CEILING;
    }
}

/*//////////////////////////////////////////////////////////////
                          VAULT FACTORY
//////////////////////////////////////////////////////////////*/

/*
 * PARTE — GroupVaultFactory v2
 *
 * v1 (0x02e76aFE...) is SQUATTABLE and permanently so: it salted on groupId
 * alone with a caller-supplied admin, so anyone could front-run createVault,
 * become admin of the address a group was about to fund, and drain deposits via
 * spend(). The implementation is locked (initialised = true) and v1 has no
 * owner, so v1 cannot be patched. This is its replacement. v1 must be abandoned,
 * not migrated.
 *
 * THE FIX — the owner is in the salt (matches SafemiFactory v2 and the spine's
 * ReferenceVaultFactory v3, so PolicyExecutor treats all three identically):
 *
 *   groupId = keccak256(abi.encode(weselfId, groupSeq))     — derived on-chain
 *   id      = idFor(groupId, admin) = keccak256(abi.encode(groupId, admin))
 *
 * A squatter binding a groupId with themselves as admin lands at a DIFFERENT id
 * that harms nobody; the real admin binds and deploys their own freely. Terms
 * (endDate, approvers) are recorded at bind time because ensureVault(id) takes
 * only id per IWeselfVaultFactory.
 *
 * isSoleOwner ALWAYS returns false: a group pool is multi-party by definition,
 * so no PolicyExecutor standing rule may ever fund one. This is stricter than
 * the interface's "false once a second member joins" and conforms.
 *
 * Errors avoid ZeroAddress: PullPayment in @weself/core owns that name, and a
 * collision only surfaces at inherit time.
 */
contract GroupVaultFactory is IWeselfVaultFactory {
    using Clones for address;

    address public immutable implementation;
    address public immutable usdc;
    address public immutable treasury;

    /// @dev Passed to every clone. Can only call close() after grace — no
    ///      fund access of any kind.
    address public immutable keeper;

    /// @dev The terms recorded at bind, read by ensureVault. admin != 0 doubles
    ///      as the "is this id bound?" flag — GroupVault.initialise rejects a
    ///      zero admin, so a bound id always has a non-zero one.
    struct Binding {
        address admin;
        uint256 endDate;
        address[] approvers;
    }

    mapping(bytes32 => Binding) private _bindingOf;

    /// @dev Per-creator monotonic counter. On-chain so groupIds are squat-proof
    ///      and reconstructible after a full DB wipe.
    mapping(bytes32 => uint256) public groupSeqOf;

    mapping(bytes32 => address) public vaultOf;
    address[] public allVaults;

    event Bound(bytes32 indexed id, bytes32 indexed groupId, address indexed admin);
    event VaultCreated(bytes32 indexed id, address indexed vault, address indexed admin);

    error VaultExists();
    error ZeroOwner();
    error NotBound();

    constructor(address _implementation, address _usdc, address _treasury, address _keeper) {
        if (_implementation == address(0) || _usdc == address(0) || _treasury == address(0)) {
            revert ZeroOwner();
        }
        implementation = _implementation;
        usdc = _usdc;
        treasury = _treasury;
        keeper = _keeper;
    }

    /* IDENTITY --------------------------------------------------------------- */

    /// @notice Derive a groupId from a creator's weself_id hash and a sequence.
    /// @dev    abi.encode, never encodePacked — must match @weself/core and the
    ///         spine. Pure: the same inputs always give the same groupId, so an
    ///         id is reconstructible off-chain after a DB wipe.
    function computeGroupId(bytes32 weselfId, uint256 groupSeq) public pure returns (bytes32) {
        return keccak256(abi.encode(weselfId, groupSeq));
    }

    /// @notice The layer-2 id: the CREATE2 salt AND the key PolicyExecutor
    ///         freezes at registration. Owner in the salt is the squat fix.
    function idFor(bytes32 groupId, address admin) public pure returns (bytes32) {
        return keccak256(abi.encode(groupId, admin));
    }

    /* BIND ------------------------------------------------------------------- */

    /// @notice Allocate the next groupId for a creator and bind its terms.
    /// @dev    Returns both the groupId and the id. The caller (Parte's relayer
    ///         or the admin) supplies the admin explicitly so a relayer can bind
    ///         on the admin's behalf without being the admin — Parte submits the
    ///         transaction, the user is recorded as admin.
    function bindNextGroup(
        bytes32 weselfId,
        address admin,
        uint256 endDate,
        address[] calldata approvers
    ) external returns (bytes32 groupId, bytes32 id) {
        if (admin == address(0)) revert ZeroOwner();

        uint256 seq = groupSeqOf[weselfId]++;
        groupId = computeGroupId(weselfId, seq);
        id = idFor(groupId, admin);

        _bindingOf[id] = Binding({admin: admin, endDate: endDate, approvers: approvers});

        emit Bound(id, groupId, admin);
    }

    /* DEPLOY ----------------------------------------------------------------- */

    /// @notice Return the existing vault, or deploy it. Idempotent.
    /// @dev    Reverts NotBound for an unbound id — deploying then would create
    ///         an ownerless vault at a deterministic address, and initialise is
    ///         one-shot, so it would be permanently unrecoverable.
    function ensureVault(bytes32 id) external returns (address vault) {
        Binding storage b = _bindingOf[id];
        if (b.admin == address(0)) revert NotBound();

        vault = implementation.predictDeterministicAddress(id, address(this));
        if (vault.code.length == 0) {
            implementation.cloneDeterministic(id);
            GroupVault(vault).initialise(usdc, treasury, b.admin, keeper, b.endDate, b.approvers);
            vaultOf[id] = vault;
            allVaults.push(vault);
            emit VaultCreated(id, vault, b.admin);
        }
    }

    /* VIEWS (IWeselfVaultFactory) ------------------------------------------- */

    /// @notice Deterministic address for an id, deployed or not. Never reverts.
    function predictVault(bytes32 id) public view returns (address) {
        return implementation.predictDeterministicAddress(id, address(this));
    }

    /// @notice Off-chain consumers only. Code-length, not a mapping, so a
    ///         bound-but-undeployed id correctly reads false.
    function isDeployed(bytes32 id) external view returns (bool) {
        return predictVault(id).code.length > 0;
    }

    /// @notice ALWAYS false. A group pool is multi-party — no standing rule may
    ///         ever fund it. Stricter than the interface requires; conforms.
    function isSoleOwner(bytes32, address) external pure returns (bool) {
        return false;
    }

    /// @notice The recorded admin for an id, or address(0) if unbound.
    function adminOf(bytes32 id) external view returns (address) {
        return _bindingOf[id].admin;
    }

    function vaultCount() external view returns (uint256) {
        return allVaults.length;
    }
}
