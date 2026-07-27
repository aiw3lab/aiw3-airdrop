// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title MerkleAirdropClaim
 * @notice Merkle airdrop claim contract (contract #2 in the four-contract system).
 * @dev Audit hardening (Owner power reduction):
 *      - Only merkleAdmin may call setMerkleRoot (Owner cannot upload roots directly)
 *      - Owner may still replace merkleAdmin / pause / deposit
 *      - Owner withdraw can be permanently locked via lockWithdrawals()
 *      - lockWithdrawals() also freezes merkleAdmin / merkleRoot changes
 *      - Recommend Owner and merkleAdmin = multisig on mainnet
 *
 *      leaf = keccak256(bytes.concat(keccak256(abi.encode(chainId, address(this), account, amount))))
 */
contract MerkleAirdropClaim is Ownable, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable token;
    bytes32 public merkleRoot;
    /// @notice Sole role allowed to upload/update the Merkle root
    address public merkleAdmin;
    /// @notice When true, Owner can no longer withdraw tokens (one-way)
    bool public withdrawalsLocked;
    mapping(address => bool) public hasClaimed;

    event MerkleRootUpdated(bytes32 indexed oldRoot, bytes32 indexed newRoot);
    event MerkleAdminUpdated(address indexed oldAdmin, address indexed newAdmin);
    event Claimed(address indexed account, uint256 amount);
    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event WithdrawalsLocked();

    error AlreadyClaimed();
    error InvalidProof();
    error ZeroAmount();
    error ZeroAddress();
    error RootNotSet();
    error InsufficientBalance();
    error NotMerkleAdmin();
    error WithdrawalsAreLocked();

    /**
     * @param token_ AIW3 token
     * @param initialOwner Contract owner (funds, pause, change merkle admin). Prefer multisig.
     * @param merkleAdmin_ Admin allowed to call setMerkleRoot; address(0) defaults to Owner
     */
    constructor(address token_, address initialOwner, address merkleAdmin_) Ownable(initialOwner) {
        if (token_ == address(0)) revert ZeroAddress();
        token = IERC20(token_);
        address admin = merkleAdmin_ == address(0) ? initialOwner : merkleAdmin_;
        merkleAdmin = admin;
        emit MerkleAdminUpdated(address(0), admin);
    }

    /**
     * @notice Owner sets/replaces the wallet that may upload Merkle roots
     */
    function setMerkleAdmin(address newAdmin) external onlyOwner {
        if (withdrawalsLocked) revert WithdrawalsAreLocked();
        if (newAdmin == address(0)) revert ZeroAddress();
        address old = merkleAdmin;
        merkleAdmin = newAdmin;
        emit MerkleAdminUpdated(old, newAdmin);
    }

    /**
     * @notice Upload or update the Merkle root (merkleAdmin only — not Owner)
     */
    function setMerkleRoot(bytes32 newRoot) external {
        if (withdrawalsLocked) revert WithdrawalsAreLocked();
        if (msg.sender != merkleAdmin) revert NotMerkleAdmin();
        bytes32 oldRoot = merkleRoot;
        merkleRoot = newRoot;
        emit MerkleRootUpdated(oldRoot, newRoot);
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function pause() external onlyOwner {
        _pause();
    }

    /**
     * @notice Permanently disable Owner withdraw and freeze merkle configuration (one-way)
     */
    function lockWithdrawals() external onlyOwner {
        withdrawalsLocked = true;
        emit WithdrawalsLocked();
    }

    /**
     * @notice Owner deposits airdrop tokens (repeatable). Caller must approve this contract first.
     */
    function deposit(uint256 amount) external onlyOwner nonReentrant {
        if (amount == 0) revert ZeroAmount();
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit Deposited(msg.sender, amount);
    }

    /**
     * @notice Owner withdraws tokens unless permanently locked
     */
    function withdraw(address to, uint256 amount) external onlyOwner nonReentrant {
        if (withdrawalsLocked) revert WithdrawalsAreLocked();
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (token.balanceOf(address(this)) < amount) revert InsufficientBalance();
        token.safeTransfer(to, amount);
        emit Withdrawn(to, amount);
    }

    function claim(uint256 amount, bytes32[] calldata merkleProof) external whenNotPaused nonReentrant {
        if (merkleRoot == bytes32(0)) revert RootNotSet();
        if (amount == 0) revert ZeroAmount();
        if (hasClaimed[msg.sender]) revert AlreadyClaimed();
        if (!_verify(msg.sender, amount, merkleProof)) revert InvalidProof();

        hasClaimed[msg.sender] = true;
        token.safeTransfer(msg.sender, amount);
        emit Claimed(msg.sender, amount);
    }

    function verifyProof(address account, uint256 amount, bytes32[] calldata merkleProof)
        external
        view
        returns (bool)
    {
        if (merkleRoot == bytes32(0) || amount == 0 || hasClaimed[account]) {
            return false;
        }
        return _verify(account, amount, merkleProof);
    }

    function tokenBalance() external view returns (uint256) {
        return token.balanceOf(address(this));
    }

    function _verify(address account, uint256 amount, bytes32[] calldata merkleProof) internal view returns (bool) {
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(block.chainid, address(this), account, amount))));
        return MerkleProof.verify(merkleProof, merkleRoot, leaf);
    }
}
