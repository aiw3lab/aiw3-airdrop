// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title LiquidityVault
 * @notice Liquidity custody vault with on-chain multi-sig withdrawals and governance.
 * @dev Audit hardening:
 *      - Withdraw proposals expire after EXPIRY (7 days)
 *      - cancelWithdraw with threshold cancel confirmations
 *      - maxWithdrawAmount per proposal (0 = unlimited)
 *      - Execution counts only confirmations from current signers (no ghost votes)
 *      - changeThreshold / addSigner / removeSigner / replaceSigner / setMaxWithdraw
 *        via multi-sig governance proposals (same threshold)
 *
 * Withdrawal flow:
 *   1) Any signer proposeWithdraw(to, amount)
 *   2) Other signers confirmWithdraw(id)
 *   3) At threshold → auto transfer (if not expired)
 */
contract LiquidityVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant EXPIRY = 7 days;

    enum GovAction {
        ChangeThreshold,
        AddSigner,
        RemoveSigner,
        ReplaceSigner,
        SetMaxWithdraw
    }

    struct WithdrawRequest {
        address to;
        uint256 amount;
        uint256 confirmCount;
        uint256 cancelCount;
        uint256 createdAt;
        bool executed;
        bool cancelled;
        mapping(address => bool) confirmed;
        mapping(address => bool) cancelConfirmed;
    }

    struct GovRequest {
        GovAction action;
        address addrA;
        address addrB;
        uint256 value;
        uint256 confirmCount;
        uint256 createdAt;
        bool executed;
        bool cancelled;
        mapping(address => bool) confirmed;
    }

    IERC20 public immutable token;
    uint256 public threshold;
    /// @notice Max amount per withdraw proposal; 0 = no per-tx cap
    uint256 public maxWithdrawAmount;

    address[] private _signers;
    mapping(address => bool) public isSigner;

    uint256 public nextRequestId;
    mapping(uint256 => WithdrawRequest) private _requests;

    uint256 public nextGovId;
    mapping(uint256 => GovRequest) private _govRequests;

    event SignerAdded(address indexed signer);
    event SignerRemoved(address indexed signer);
    event ThresholdChanged(uint256 oldThreshold, uint256 newThreshold);
    event MaxWithdrawChanged(uint256 oldMax, uint256 newMax);
    event Deposited(address indexed from, uint256 amount);

    event WithdrawProposed(uint256 indexed id, address indexed proposer, address to, uint256 amount, uint256 createdAt);
    event WithdrawConfirmed(uint256 indexed id, address indexed signer, uint256 confirmCount);
    event WithdrawCancelConfirmed(uint256 indexed id, address indexed signer, uint256 cancelCount);
    event WithdrawCancelled(uint256 indexed id);
    event Withdrawn(uint256 indexed id, address indexed to, uint256 amount);

    event GovProposed(uint256 indexed id, GovAction action, address addrA, address addrB, uint256 value);
    event GovConfirmed(uint256 indexed id, address indexed signer, uint256 confirmCount);
    event GovExecuted(uint256 indexed id, GovAction action);
    event GovCancelled(uint256 indexed id);

    error ZeroAddress();
    error ZeroAmount();
    error InvalidThreshold();
    error DuplicateSigner();
    error NotSigner();
    error UnknownRequest();
    error AlreadyExecuted();
    error AlreadyCancelled();
    error AlreadyConfirmed();
    error InsufficientBalance();
    error InsufficientConfirmations();
    error ProposalExpired();
    error ExceedsMaxWithdraw();
    error CannotRemoveLastSigner();
    error SignerNotFound();
    error InvalidGovParams();

    /**
     * @param token_ AIW3 token
     * @param signers_ Multi-sig signer list
     * @param threshold_ Confirmations required (1 <= threshold <= signers.length)
     * @param maxWithdrawAmount_ Per-tx withdraw cap; 0 = unlimited
     */
    constructor(address token_, address[] memory signers_, uint256 threshold_, uint256 maxWithdrawAmount_) {
        if (token_ == address(0)) revert ZeroAddress();
        if (signers_.length == 0) revert ZeroAddress();
        if (threshold_ == 0 || threshold_ > signers_.length) revert InvalidThreshold();

        token = IERC20(token_);
        threshold = threshold_;
        maxWithdrawAmount = maxWithdrawAmount_;

        for (uint256 i = 0; i < signers_.length; i++) {
            address s = signers_[i];
            if (s == address(0)) revert ZeroAddress();
            if (isSigner[s]) revert DuplicateSigner();
            isSigner[s] = true;
            _signers.push(s);
            emit SignerAdded(s);
        }
    }

    modifier onlySigner() {
        if (!isSigner[msg.sender]) revert NotSigner();
        _;
    }

    function signers() external view returns (address[] memory) {
        return _signers;
    }

    function signerCount() external view returns (uint256) {
        return _signers.length;
    }

    function tokenBalance() external view returns (uint256) {
        return token.balanceOf(address(this));
    }

    function deposit(uint256 amount) external onlySigner nonReentrant {
        if (amount == 0) revert ZeroAmount();
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit Deposited(msg.sender, amount);
    }

    // -------------------------------------------------------------------------
    // Withdrawals
    // -------------------------------------------------------------------------

    function proposeWithdraw(address to, uint256 amount) external onlySigner nonReentrant returns (uint256 id) {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (maxWithdrawAmount != 0 && amount > maxWithdrawAmount) revert ExceedsMaxWithdraw();
        if (token.balanceOf(address(this)) < amount) revert InsufficientBalance();

        id = nextRequestId++;
        WithdrawRequest storage req = _requests[id];
        req.to = to;
        req.amount = amount;
        req.confirmCount = 1;
        req.createdAt = block.timestamp;
        req.confirmed[msg.sender] = true;

        emit WithdrawProposed(id, msg.sender, to, amount, block.timestamp);
        emit WithdrawConfirmed(id, msg.sender, 1);

        if (_activeWithdrawConfirmCount(req) >= threshold) {
            _executeWithdraw(id);
        }
    }

    function confirmWithdraw(uint256 id) external onlySigner nonReentrant {
        WithdrawRequest storage req = _requests[id];
        if (req.createdAt == 0) revert UnknownRequest();
        if (req.executed) revert AlreadyExecuted();
        if (req.cancelled) revert AlreadyCancelled();
        if (block.timestamp > req.createdAt + EXPIRY) revert ProposalExpired();
        if (req.confirmed[msg.sender]) revert AlreadyConfirmed();

        req.confirmed[msg.sender] = true;
        req.confirmCount += 1;
        uint256 activeCount = _activeWithdrawConfirmCount(req);
        emit WithdrawConfirmed(id, msg.sender, activeCount);

        if (activeCount >= threshold) {
            _executeWithdraw(id);
        }
    }

    /**
     * @notice Multi-sig cancel of an unexecuted withdraw proposal
     */
    function cancelWithdraw(uint256 id) external onlySigner nonReentrant {
        WithdrawRequest storage req = _requests[id];
        if (req.createdAt == 0) revert UnknownRequest();
        if (req.executed) revert AlreadyExecuted();
        if (req.cancelled) revert AlreadyCancelled();
        if (req.cancelConfirmed[msg.sender]) revert AlreadyConfirmed();

        req.cancelConfirmed[msg.sender] = true;
        req.cancelCount += 1;
        uint256 activeCancelCount = _activeWithdrawCancelCount(req);
        emit WithdrawCancelConfirmed(id, msg.sender, activeCancelCount);

        if (activeCancelCount >= threshold) {
            req.cancelled = true;
            emit WithdrawCancelled(id);
        }
    }

    function getRequest(uint256 id)
        external
        view
        returns (
            address to,
            uint256 amount,
            uint256 confirmCount,
            uint256 cancelCount,
            uint256 createdAt,
            bool executed,
            bool cancelled
        )
    {
        WithdrawRequest storage req = _requests[id];
        return (req.to, req.amount, req.confirmCount, req.cancelCount, req.createdAt, req.executed, req.cancelled);
    }

    function hasConfirmed(uint256 id, address signer) external view returns (bool) {
        return _requests[id].confirmed[signer];
    }

    function hasCancelConfirmed(uint256 id, address signer) external view returns (bool) {
        return _requests[id].cancelConfirmed[signer];
    }

    function activeWithdrawConfirmCount(uint256 id) external view returns (uint256) {
        return _activeWithdrawConfirmCount(_requests[id]);
    }

    function activeWithdrawCancelCount(uint256 id) external view returns (uint256) {
        return _activeWithdrawCancelCount(_requests[id]);
    }

    function activeGovConfirmCount(uint256 id) external view returns (uint256) {
        return _activeGovConfirmCount(_govRequests[id]);
    }

    function _executeWithdraw(uint256 id) internal {
        WithdrawRequest storage req = _requests[id];
        if (req.executed) revert AlreadyExecuted();
        if (req.cancelled) revert AlreadyCancelled();
        if (block.timestamp > req.createdAt + EXPIRY) revert ProposalExpired();
        if (_activeWithdrawConfirmCount(req) < threshold) revert InsufficientConfirmations();
        if (token.balanceOf(address(this)) < req.amount) revert InsufficientBalance();

        req.executed = true;
        token.safeTransfer(req.to, req.amount);
        emit Withdrawn(id, req.to, req.amount);
    }

    // -------------------------------------------------------------------------
    // Governance (multi-sig)
    // -------------------------------------------------------------------------

    function proposeChangeThreshold(uint256 newThreshold) external onlySigner nonReentrant returns (uint256 id) {
        if (newThreshold == 0 || newThreshold > _signers.length) revert InvalidThreshold();
        id = _proposeGov(GovAction.ChangeThreshold, address(0), address(0), newThreshold);
    }

    function proposeAddSigner(address newSigner) external onlySigner nonReentrant returns (uint256 id) {
        if (newSigner == address(0)) revert ZeroAddress();
        if (isSigner[newSigner]) revert DuplicateSigner();
        id = _proposeGov(GovAction.AddSigner, newSigner, address(0), 0);
    }

    function proposeRemoveSigner(address signer_) external onlySigner nonReentrant returns (uint256 id) {
        if (!isSigner[signer_]) revert SignerNotFound();
        if (_signers.length <= 1) revert CannotRemoveLastSigner();
        // After removal, threshold must still be valid
        if (threshold > _signers.length - 1) revert InvalidGovParams();
        id = _proposeGov(GovAction.RemoveSigner, signer_, address(0), 0);
    }

    function proposeReplaceSigner(address oldSigner, address newSigner)
        external
        onlySigner
        nonReentrant
        returns (uint256 id)
    {
        if (!isSigner[oldSigner]) revert SignerNotFound();
        if (newSigner == address(0)) revert ZeroAddress();
        if (isSigner[newSigner]) revert DuplicateSigner();
        id = _proposeGov(GovAction.ReplaceSigner, oldSigner, newSigner, 0);
    }

    function proposeSetMaxWithdraw(uint256 newMax) external onlySigner nonReentrant returns (uint256 id) {
        id = _proposeGov(GovAction.SetMaxWithdraw, address(0), address(0), newMax);
    }

    function confirmGov(uint256 id) external onlySigner nonReentrant {
        GovRequest storage req = _govRequests[id];
        if (req.createdAt == 0) revert UnknownRequest();
        if (req.executed) revert AlreadyExecuted();
        if (req.cancelled) revert AlreadyCancelled();
        if (block.timestamp > req.createdAt + EXPIRY) revert ProposalExpired();
        if (req.confirmed[msg.sender]) revert AlreadyConfirmed();

        req.confirmed[msg.sender] = true;
        req.confirmCount += 1;
        uint256 activeCount = _activeGovConfirmCount(req);
        emit GovConfirmed(id, msg.sender, activeCount);

        if (activeCount >= threshold) {
            _executeGov(id);
        }
    }

    function cancelGov(uint256 id) external onlySigner nonReentrant {
        GovRequest storage req = _govRequests[id];
        if (req.createdAt == 0) revert UnknownRequest();
        if (req.executed) revert AlreadyExecuted();
        if (req.cancelled) revert AlreadyCancelled();
        // Single-signer cancel of own unexecuted gov if they are the only confirmation so far
        // For simplicity: any signer may mark cancelled only when confirmCount < threshold
        // and they already confirmed (proposer path). Otherwise require full threshold via... 
        // Keep simple: proposer-equivalent — any signer can cancel if confirmCount == 1 and they confirmed
        if (!(req.confirmCount == 1 && req.confirmed[msg.sender])) revert InsufficientConfirmations();
        req.cancelled = true;
        emit GovCancelled(id);
    }

    function getGovRequest(uint256 id)
        external
        view
        returns (
            GovAction action,
            address addrA,
            address addrB,
            uint256 value,
            uint256 confirmCount,
            uint256 createdAt,
            bool executed,
            bool cancelled
        )
    {
        GovRequest storage req = _govRequests[id];
        return (
            req.action, req.addrA, req.addrB, req.value, req.confirmCount, req.createdAt, req.executed, req.cancelled
        );
    }

    function _proposeGov(GovAction action, address addrA, address addrB, uint256 value)
        internal
        returns (uint256 id)
    {
        id = nextGovId++;
        GovRequest storage req = _govRequests[id];
        req.action = action;
        req.addrA = addrA;
        req.addrB = addrB;
        req.value = value;
        req.confirmCount = 1;
        req.createdAt = block.timestamp;
        req.confirmed[msg.sender] = true;

        emit GovProposed(id, action, addrA, addrB, value);
        emit GovConfirmed(id, msg.sender, 1);

        if (_activeGovConfirmCount(req) >= threshold) {
            _executeGov(id);
        }
    }

    function _executeGov(uint256 id) internal {
        GovRequest storage req = _govRequests[id];
        if (req.executed) revert AlreadyExecuted();
        if (req.cancelled) revert AlreadyCancelled();
        if (block.timestamp > req.createdAt + EXPIRY) revert ProposalExpired();
        if (_activeGovConfirmCount(req) < threshold) revert InsufficientConfirmations();

        req.executed = true;

        if (req.action == GovAction.ChangeThreshold) {
            uint256 old = threshold;
            if (req.value == 0 || req.value > _signers.length) revert InvalidThreshold();
            threshold = req.value;
            emit ThresholdChanged(old, req.value);
        } else if (req.action == GovAction.AddSigner) {
            if (isSigner[req.addrA]) revert DuplicateSigner();
            isSigner[req.addrA] = true;
            _signers.push(req.addrA);
            emit SignerAdded(req.addrA);
        } else if (req.action == GovAction.RemoveSigner) {
            _removeSigner(req.addrA);
            if (threshold > _signers.length) {
                uint256 old = threshold;
                threshold = _signers.length;
                emit ThresholdChanged(old, threshold);
            }
        } else if (req.action == GovAction.ReplaceSigner) {
            _removeSigner(req.addrA);
            if (isSigner[req.addrB]) revert DuplicateSigner();
            isSigner[req.addrB] = true;
            _signers.push(req.addrB);
            emit SignerAdded(req.addrB);
        } else if (req.action == GovAction.SetMaxWithdraw) {
            uint256 old = maxWithdrawAmount;
            maxWithdrawAmount = req.value;
            emit MaxWithdrawChanged(old, req.value);
        }

        emit GovExecuted(id, req.action);
    }

    function _removeSigner(address signer_) internal {
        if (!isSigner[signer_]) revert SignerNotFound();
        if (_signers.length <= 1) revert CannotRemoveLastSigner();
        isSigner[signer_] = false;
        uint256 len = _signers.length;
        for (uint256 i = 0; i < len; i++) {
            if (_signers[i] == signer_) {
                _signers[i] = _signers[len - 1];
                _signers.pop();
                break;
            }
        }
        emit SignerRemoved(signer_);
    }

    function _activeWithdrawConfirmCount(WithdrawRequest storage req) internal view returns (uint256 count) {
        uint256 len = _signers.length;
        for (uint256 i = 0; i < len; i++) {
            if (req.confirmed[_signers[i]]) {
                unchecked {
                    ++count;
                }
            }
        }
    }

    function _activeWithdrawCancelCount(WithdrawRequest storage req) internal view returns (uint256 count) {
        uint256 len = _signers.length;
        for (uint256 i = 0; i < len; i++) {
            if (req.cancelConfirmed[_signers[i]]) {
                unchecked {
                    ++count;
                }
            }
        }
    }

    function _activeGovConfirmCount(GovRequest storage req) internal view returns (uint256 count) {
        uint256 len = _signers.length;
        for (uint256 i = 0; i < len; i++) {
            if (req.confirmed[_signers[i]]) {
                unchecked {
                    ++count;
                }
            }
        }
    }
}
