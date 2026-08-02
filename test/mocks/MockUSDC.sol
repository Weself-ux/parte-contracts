// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/**
 * MockUSDC — test double for Arc's USDC predeploy.
 *
 * Reproduces the two behaviours that matter for GroupVault and cannot be
 * triggered on demand against the real token:
 *
 *   1. EIP-3009 receiveWithAuthorization — verified present on Arc, so the
 *      mock implements it faithfully, including the msg.sender == to check
 *      that makes the signature impossible to front-run.
 *
 *   2. BLOCKLISTED ADDRESSES — on Arc a transfer to or from a blocklisted
 *      address reverts at runtime. There is no way to make the real token do
 *      this in a test, so the mock exposes setBlocked(). This is the single
 *      most important failure mode in the whole contract: it is what forces
 *      pull-payment fallbacks and what would otherwise let one bad address
 *      freeze an entire group's refunds.
 *
 * 6 decimals, matching the Arc ERC-20 interface.
 */
contract MockUSDC {
    string public constant name = "USD Coin";
    string public constant symbol = "USDC";
    uint8 public constant decimals = 6;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    /// @dev Simulates Arc's runtime blocklist.
    mapping(address => bool) public blocked;

    /// @dev EIP-3009 nonce tracking.
    mapping(address => mapping(bytes32 => bool)) public authorizationState;

    bytes32 public constant RECEIVE_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );

    bytes32 public immutable DOMAIN_SEPARATOR;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event AuthorizationUsed(address indexed authorizer, bytes32 indexed nonce);

    error Blocklisted(address account);
    error InsufficientBalance();
    error InsufficientAllowance();
    error AuthorizationInvalid();
    error AuthorizationUsedAlready();
    error CallerMustBePayee();

    constructor() {
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes("2")),
                block.chainid,
                address(this)
            )
        );
    }

    /*//////////////////////////////////////////////////////////
                            TEST HELPERS
    //////////////////////////////////////////////////////////*/

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
        emit Transfer(address(0), to, amount);
    }

    /// @notice Simulate Arc adding an address to the runtime blocklist.
    function setBlocked(address account, bool isBlocked) external {
        blocked[account] = isBlocked;
    }

    /*//////////////////////////////////////////////////////////
                              ERC-20
    //////////////////////////////////////////////////////////*/

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) private {
        // This is the Arc behaviour under test: reverts on EITHER side.
        if (blocked[from]) revert Blocklisted(from);
        if (blocked[to]) revert Blocklisted(to);

        if (balanceOf[from] < amount) revert InsufficientBalance();
        unchecked {
            balanceOf[from] -= amount;
            balanceOf[to] += amount;
        }
        emit Transfer(from, to, amount);
    }

    /*//////////////////////////////////////////////////////////
                             EIP-3009
    //////////////////////////////////////////////////////////*/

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
    ) external {
        // The property that makes `receive` safer than `transfer`: only the
        // payee can submit, so a signature seen in the mempool is useless.
        if (msg.sender != to) revert CallerMustBePayee();

        if (block.timestamp <= validAfter) revert AuthorizationInvalid();
        if (block.timestamp >= validBefore) revert AuthorizationInvalid();
        if (authorizationState[from][nonce]) revert AuthorizationUsedAlready();

        bytes32 structHash = keccak256(
            abi.encode(
                RECEIVE_WITH_AUTHORIZATION_TYPEHASH, from, to, value, validAfter, validBefore, nonce
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash));

        address signer = ecrecover(digest, v, r, s);
        if (signer == address(0) || signer != from) revert AuthorizationInvalid();

        authorizationState[from][nonce] = true;
        emit AuthorizationUsed(from, nonce);

        _transfer(from, to, value);
    }
}
