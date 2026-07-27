// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title AIW3Vesting
 * @notice Category-based vesting contract (contract #3 in the four-contract system).
 * @dev Audit hardening:
 *      - Streams are one-time configurable (cannot reconfigure)
 *      - Beneficiary can only be changed by the current beneficiary (not Owner)
 *      - deposit() cannot overshoot remaining funding need vs configured totals
 *      - Pausable emergency stop on release
 *      - getAllStreams() for frontend batch reads
 *
 * Categories (aligned with the token allocation table):
 * 0 Agent      20%  — cliff 0; T+1M through T+48M (48 periods)
 * 1 Trading    20%  — same
 * 2 Treasury   15%  — same
 * 3 Team       15%  — no release for T+1M..T+12M; T+13M..T+48M (36 periods)
 * 4 Investors  10.5%— same as Team
 *
 * Calendar-month rules (Excel: Day of token vested = 1st):
 * - Unlock day is vestDay of each calendar month at 00:00 UTC (default day = 1)
 * - No unlock on TGE day; period 1 = the next vestDay strictly after TGE
 */
contract AIW3Vesting is Ownable, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant CATEGORY_COUNT = 5;
    uint256 public constant SCHEDULE_MONTHS = 48;
    uint8 public constant DEFAULT_VEST_DAY = 1;
    uint256 private constant SECONDS_PER_DAY = 86400;

    enum Category {
        Agent, // 0
        Trading, // 1
        Treasury, // 2
        Team, // 3
        Investors // 4
    }

    struct Stream {
        address beneficiary;
        uint256 total;
        uint256 start; // TGE timestamp
        uint8 cliffMonths; // 0 or 12: first N calendar unlock days release nothing
        uint8 scheduleMonths; // schedule upper bound (usually 48)
        uint8 vestDay; // day-of-month unlock 1–28 (default 1)
        uint256 released;
        bool configured;
    }

    IERC20 public immutable token;
    mapping(uint8 => Stream) public streams;
    /// @notice Sum of all configured stream totals (for funding checks)
    uint256 public totalAllocated;
    /// @notice Sum of tokens released across all categories (for funding gap calculation)
    uint256 public globalReleased;

    event StreamConfigured(
        uint8 indexed category,
        address indexed beneficiary,
        uint256 total,
        uint256 start,
        uint8 cliffMonths,
        uint8 scheduleMonths,
        uint8 vestDay
    );
    event BeneficiaryUpdated(uint8 indexed category, address indexed oldBeneficiary, address indexed newBeneficiary);
    event Deposited(address indexed from, uint256 amount);
    event Released(uint8 indexed category, address indexed beneficiary, uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error InvalidCategory();
    error InvalidSchedule();
    error NotConfigured();
    error AlreadyConfigured();
    error NotBeneficiary();
    error NothingToRelease();
    error InsufficientBalance();
    error ExcessDeposit();

    constructor(address token_, address initialOwner) Ownable(initialOwner) {
        if (token_ == address(0)) revert ZeroAddress();
        token = IERC20(token_);
    }

    /**
     * @notice Configure one vesting stream (one-time per category)
     */
    function configureStream(
        uint8 category,
        address beneficiary,
        uint256 total,
        uint256 start,
        uint8 cliffMonths,
        uint8 scheduleMonths,
        uint8 vestDay
    ) external onlyOwner {
        if (category >= CATEGORY_COUNT) revert InvalidCategory();
        if (beneficiary == address(0)) revert ZeroAddress();
        if (total == 0) revert ZeroAmount();
        if (scheduleMonths == 0 || cliffMonths >= scheduleMonths) revert InvalidSchedule();
        if (vestDay == 0 || vestDay > 28) revert InvalidSchedule();

        Stream storage s = streams[category];
        if (s.configured) revert AlreadyConfigured();

        s.beneficiary = beneficiary;
        s.total = total;
        s.start = start;
        s.cliffMonths = cliffMonths;
        s.scheduleMonths = scheduleMonths;
        s.vestDay = vestDay;
        s.configured = true;
        totalAllocated += total;

        emit StreamConfigured(category, beneficiary, total, start, cliffMonths, scheduleMonths, vestDay);
    }

    /**
     * @notice One-shot configure of all 5 default streams (vestDay = 1). One-time only.
     * @param beneficiaries Length-5 array: [Agent, Trading, Treasury, Team, Investors]
     * @param start TGE timestamp
     */
    function configureDefaultStreams(address[5] calldata beneficiaries, uint256 start) external onlyOwner {
        uint256[5] memory totals = [
            uint256(200_000_000 ether),
            uint256(200_000_000 ether),
            uint256(150_000_000 ether),
            uint256(150_000_000 ether),
            uint256(105_000_000 ether)
        ];
        uint8[5] memory cliffs = [uint8(0), uint8(0), uint8(0), uint8(12), uint8(12)];

        for (uint8 i = 0; i < 5; i++) {
            if (beneficiaries[i] == address(0)) revert ZeroAddress();
            Stream storage s = streams[i];
            if (s.configured) revert AlreadyConfigured();
            s.beneficiary = beneficiaries[i];
            s.total = totals[i];
            s.start = start;
            s.cliffMonths = cliffs[i];
            s.scheduleMonths = uint8(SCHEDULE_MONTHS);
            s.vestDay = DEFAULT_VEST_DAY;
            s.configured = true;
            totalAllocated += totals[i];
            emit StreamConfigured(
                i, beneficiaries[i], totals[i], start, cliffs[i], uint8(SCHEDULE_MONTHS), DEFAULT_VEST_DAY
            );
        }
    }

    /**
     * @notice Transfer beneficiary role. Only the current beneficiary may call (Owner cannot).
     */
    function setBeneficiary(uint8 category, address newBeneficiary) external {
        if (category >= CATEGORY_COUNT) revert InvalidCategory();
        if (newBeneficiary == address(0)) revert ZeroAddress();
        Stream storage s = streams[category];
        if (!s.configured) revert NotConfigured();
        if (msg.sender != s.beneficiary) revert NotBeneficiary();
        address old = s.beneficiary;
        s.beneficiary = newBeneficiary;
        emit BeneficiaryUpdated(category, old, newBeneficiary);
    }

    /**
     * @notice Owner deposits vesting tokens. Cannot deposit more than remaining funding need.
     * @dev remainingNeed = (totalAllocated - globalReleased) - currentBalance (floored at 0)
     */
    function deposit(uint256 amount) external onlyOwner nonReentrant {
        if (amount == 0) revert ZeroAmount();
        uint256 remainingNeed = remainingFundingNeed();
        if (amount > remainingNeed) revert ExcessDeposit();
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit Deposited(msg.sender, amount);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function release(uint8 category) external whenNotPaused nonReentrant {
        if (category >= CATEGORY_COUNT) revert InvalidCategory();
        Stream storage s = streams[category];
        if (!s.configured) revert NotConfigured();
        if (msg.sender != s.beneficiary) revert NotBeneficiary();

        uint256 amount = releasable(category);
        if (amount == 0) revert NothingToRelease();
        if (token.balanceOf(address(this)) < amount) revert InsufficientBalance();

        s.released += amount;
        globalReleased += amount;
        token.safeTransfer(s.beneficiary, amount);
        emit Released(category, s.beneficiary, amount);
    }

    function releasable(uint8 category) public view returns (uint256) {
        Stream storage s = streams[category];
        if (!s.configured) return 0;
        uint256 vested = vestedAmount(category, block.timestamp);
        if (vested <= s.released) return 0;
        return vested - s.released;
    }

    /**
     * @notice Total vested amount as of `timestamp` (includes already released)
     */
    function vestedAmount(uint8 category, uint256 timestamp) public view returns (uint256) {
        Stream storage s = streams[category];
        if (!s.configured) return 0;

        uint256 elapsed = _unlockMonthsElapsed(s.start, timestamp, s.vestDay, s.scheduleMonths);
        uint256 releasePeriods;
        uint256 maxPeriods;

        if (s.cliffMonths == 0) {
            releasePeriods = elapsed;
            maxPeriods = s.scheduleMonths;
        } else {
            releasePeriods = elapsed > s.cliffMonths ? elapsed - s.cliffMonths : 0;
            maxPeriods = uint256(s.scheduleMonths) - uint256(s.cliffMonths);
        }

        if (maxPeriods == 0) return 0;
        if (releasePeriods >= maxPeriods) return s.total;
        return (s.total * releasePeriods) / maxPeriods;
    }

    /**
     * @notice Number of calendar unlock days that have occurred (capped by scheduleMonths)
     */
    function unlockMonthsElapsed(uint8 category, uint256 timestamp) public view returns (uint256) {
        Stream storage s = streams[category];
        if (!s.configured) return 0;
        return _unlockMonthsElapsed(s.start, timestamp, s.vestDay, s.scheduleMonths);
    }

    /**
     * @notice Next unlock timestamp; returns 0 if the schedule is fully complete
     */
    function nextUnlockTime(uint8 category) public view returns (uint256) {
        Stream storage s = streams[category];
        if (!s.configured) return 0;
        uint256 elapsed = _unlockMonthsElapsed(s.start, block.timestamp, s.vestDay, s.scheduleMonths);
        if (elapsed >= s.scheduleMonths) return 0;
        uint256 t = s.start;
        for (uint256 i = 0; i <= elapsed; i++) {
            t = _nextVestTimestamp(t, s.vestDay);
        }
        return t;
    }

    function getStream(uint8 category) external view returns (Stream memory stream, uint256 releasableAmount) {
        stream = streams[category];
        releasableAmount = releasable(category);
    }

    /**
     * @notice Batch read all 5 streams + releasable amounts (frontend helper)
     */
    function getAllStreams()
        external
        view
        returns (Stream[5] memory allStreams, uint256[5] memory releasableAmounts)
    {
        for (uint8 i = 0; i < 5; i++) {
            allStreams[i] = streams[i];
            releasableAmounts[i] = releasable(i);
        }
    }

    /**
     * @notice Whether contract token balance covers outstanding vesting liability
     */
    function isFullyFunded() public view returns (bool) {
        uint256 liability = totalAllocated - globalReleased;
        return token.balanceOf(address(this)) >= liability;
    }

    /**
     * @notice Remaining tokens still needed to fully fund outstanding vesting liability
     */
    function remainingFundingNeed() public view returns (uint256) {
        uint256 liability = totalAllocated - globalReleased;
        uint256 balance = token.balanceOf(address(this));
        return liability > balance ? liability - balance : 0;
    }

    function tokenBalance() external view returns (uint256) {
        return token.balanceOf(address(this));
    }

    // -------------------------------------------------------------------------
    // Calendar-month helpers (UTC)
    // -------------------------------------------------------------------------

    function _unlockMonthsElapsed(uint256 start, uint256 timestamp, uint8 vestDay, uint8 maxMonths)
        internal
        pure
        returns (uint256)
    {
        if (timestamp <= start || maxMonths == 0) return 0;

        uint256 cursor = _nextVestTimestamp(start, vestDay);
        uint256 count;
        while (count < maxMonths && cursor <= timestamp) {
            unchecked {
                ++count;
            }
            cursor = _nextVestTimestamp(cursor, vestDay);
        }
        return count;
    }

    /**
     * @dev Next vestDay 00:00 UTC strictly after `afterTs`
     */
    function _nextVestTimestamp(uint256 afterTs, uint8 vestDay) internal pure returns (uint256) {
        (uint256 year, uint256 month,) = _timestampToDate(afterTs);
        uint256 candidate = _dateToTimestamp(year, month, vestDay);
        if (candidate > afterTs) return candidate;

        unchecked {
            ++month;
        }
        if (month > 12) {
            month = 1;
            unchecked {
                ++year;
            }
        }
        return _dateToTimestamp(year, month, vestDay);
    }

    function _timestampToDate(uint256 timestamp) internal pure returns (uint256 year, uint256 month, uint256 day) {
        int256 z = int256(timestamp / SECONDS_PER_DAY);
        // civil_from_days (Howard Hinnant)
        z += 719468;
        int256 era = (z >= 0 ? z : z - 146096) / 146097;
        uint256 doe = uint256(z - era * 146097);
        uint256 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        int256 y = int256(yoe) + era * 400;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        uint256 mp = (5 * doy + 2) / 153;
        day = doy - (153 * mp + 2) / 5 + 1;
        month = mp < 10 ? mp + 3 : mp - 9;
        year = uint256(y + (month <= 2 ? int256(1) : int256(0)));
    }

    function _dateToTimestamp(uint256 year, uint256 month, uint256 day) internal pure returns (uint256) {
        // days_from_civil
        int256 y = int256(year);
        y -= month <= 2 ? int256(1) : int256(0);
        int256 era = (y >= 0 ? y : y - 399) / 400;
        uint256 yoe = uint256(y - era * 400);
        uint256 doy = (153 * (month + (month > 2 ? 0 : 12) - 3) + 2) / 5 + day - 1;
        uint256 doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        int256 days_ = era * 146097 + int256(doe) - 719468;
        return uint256(days_) * SECONDS_PER_DAY;
    }
}
