// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title QuorumOracle
/// @notice Decentralized oracle: several reporters lock an ETH stake,
///         send a value in two steps (commit, then reveal), and the contract computes
///         the median, requires a minimum quorum and penalizes deviating reporters.
contract QuorumOracle {
    // =====================================================================
    // 1. TYPES (enum + structs)
    // =====================================================================

    /// Round states: COMMIT -> REVEAL -> FINALIZED or FAILED
    enum Status { COMMIT, REVEAL, FINALIZED, FAILED }

    struct Reporter {
        uint256 stake;      // locked ETH (in wei)
        bool registered;    // already registered?
    }

    struct Round {
        Status status;
        uint256 commitEnd;       // end of the commit phase (timestamp)
        uint256 revealEnd;       // end of the reveal phase (timestamp)
        uint256 medianValue;     // result if FINALIZED
        address[] committers;    // who committed
        address[] revealers;     // who revealed
    }

    // =====================================================================
    // 2. CONSTANTS AND STATE VARIABLES
    // =====================================================================

    uint256 public constant MIN_STAKE = 1 ether;          // minimum stake
    uint256 public constant MAX_VALUE = 1_000_000;        // maximum accepted value
    uint256 public constant MAX_DEVIATION_PERCENT = 10;   // maximum distance from the median (%)
    uint256 public constant PENALTY_PERCENT = 20;         // % of the stake lost when at fault
    uint256 public constant MIN_DURATION = 20 seconds;    // minimum length of a phase
    uint256 public constant MAX_DURATION = 7 days;        // maximum length of a phase

    address public immutable owner;      // admin (set at deployment)
    uint256 public immutable minQuorum;  // minimum number of valid reveals
    uint256 public immutable maxAge;     // maximum age (seconds) of the value that is read

    bool public paused;
    uint256 public roundCount;           // id of the latest round
    uint256 public lastValue;            // latest validated value
    uint256 public lastUpdate;           // timestamp of that value

    mapping(address => Reporter) public reporters;
    mapping(uint256 => Round) private rounds;

    // nested mappings: roundId => reporter => ...
    mapping(uint256 => mapping(address => bytes32)) public commits;
    mapping(uint256 => mapping(address => bool)) public hasRevealed;
    mapping(uint256 => mapping(address => uint256)) public revealedValue;

    // =====================================================================
    // 3. EVENTS AND CUSTOM ERRORS
    // =====================================================================

    event ReporterRegistered(address indexed reporter, uint256 totalStake);
    event RoundOpened(uint256 indexed roundId, uint256 commitEnd, uint256 revealEnd);
    event ValueCommitted(uint256 indexed roundId, address indexed reporter, bytes32 hash);
    event ValueRevealed(uint256 indexed roundId, address indexed reporter, uint256 value);
    event RoundFinalized(uint256 indexed roundId, uint256 median, uint256 revealCount);
    event RoundFailed(uint256 indexed roundId, uint256 revealCount);
    event ReporterSlashed(uint256 indexed roundId, address indexed reporter, uint256 amount);
    event StakeWithdrawn(address indexed reporter, uint256 amount);
    event PausedBy(address indexed owner);
    event UnpausedBy(address indexed owner);

    error NotOwner();
    error NotReporter();
    error ContractPaused();
    error RoundNotFound();
    error WrongStatus();
    error InvalidInput();
    error InvalidDuration();
    error InvalidValue();
    error StakeTooLow();
    error RoundStillActive();
    error AlreadyCommitted();
    error NoCommit();
    error AlreadyRevealed();
    error HashMismatch();
    error RevealClosed();
    error RevealNotOver();
    error StaleValue();
    error StakeLocked();
    error NothingToWithdraw();
    error TransferFailed();

    // =====================================================================
    // 4. MODIFIERS
    // =====================================================================

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyReporter() {
        if (!reporters[msg.sender].registered) revert NotReporter();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert ContractPaused();
        _;
    }

    /// Checks that the round exists and is in the expected state.
    /// Moves COMMIT -> REVEAL automatically once the commit time is over.
    modifier inStatus(uint256 roundId, Status s) {
        if (roundId == 0 || roundId > roundCount) revert RoundNotFound();
        _sync(roundId);
        if (rounds[roundId].status != s) revert WrongStatus();
        _;
    }

    // =====================================================================
    // 5. CONSTRUCTOR
    // =====================================================================

    /// @param _minQuorum minimum number of reveals to validate a round (e.g. 3)
    /// @param _maxAge    maximum age of a value in seconds (e.g. 300)
    constructor(uint256 _minQuorum, uint256 _maxAge) {
        if (_minQuorum == 0 || _maxAge == 0) revert InvalidInput();
        owner = msg.sender;
        minQuorum = _minQuorum;
        maxAge = _maxAge;
    }

    // =====================================================================
    // 6. REPORTER FUNCTIONS
    // =====================================================================

    /// A reporter locks ETH (stake). Calling again adds to the stake.
    function register() external payable whenNotPaused {
        if (msg.value == 0) revert InvalidInput();
        Reporter storage rep = reporters[msg.sender];
        uint256 newStake = rep.stake + msg.value;
        if (newStake < MIN_STAKE) revert StakeTooLow();

        rep.registered = true;
        rep.stake = newStake;
        emit ReporterRegistered(msg.sender, newStake);
    }

    /// Phase 1: the reporter sends ONLY the hash of (value, secret, own address).
    function commitValue(uint256 roundId, bytes32 hash)
        external
        whenNotPaused
        onlyReporter
        inStatus(roundId, Status.COMMIT)
    {
        if (hash == bytes32(0)) revert InvalidInput();
        if (reporters[msg.sender].stake < MIN_STAKE) revert StakeTooLow();
        if (commits[roundId][msg.sender] != bytes32(0)) revert AlreadyCommitted();

        commits[roundId][msg.sender] = hash;
        rounds[roundId].committers.push(msg.sender);
        emit ValueCommitted(roundId, msg.sender, hash);
    }

    /// Phase 2: the reporter reveals value + secret. The contract recomputes the hash.
    /// (no whenNotPaused here: a pause must not cause a reporter to be penalized)
    function revealValue(uint256 roundId, uint256 value, uint256 secret)
        external
        onlyReporter
        inStatus(roundId, Status.REVEAL)
    {
        Round storage r = rounds[roundId];
        if (block.timestamp >= r.revealEnd) revert RevealClosed();

        bytes32 committed = commits[roundId][msg.sender];
        if (committed == bytes32(0)) revert NoCommit();
        if (hasRevealed[roundId][msg.sender]) revert AlreadyRevealed();
        if (value == 0 || value > MAX_VALUE) revert InvalidValue();
        if (hashOf(value, secret, msg.sender) != committed) revert HashMismatch();

        hasRevealed[roundId][msg.sender] = true;
        revealedValue[roundId][msg.sender] = value;
        r.revealers.push(msg.sender);
        emit ValueRevealed(roundId, msg.sender, value);
    }

    /// Stake withdrawal (pull payment). Not allowed while the reporter takes part in an open round.
    function withdrawStake() external onlyReporter {
        if (_isLocked(msg.sender)) revert StakeLocked();

        uint256 amount = reporters[msg.sender].stake;
        if (amount == 0) revert NothingToWithdraw();

        // Checks-Effects-Interactions: the state is updated BEFORE the ETH is sent
        reporters[msg.sender].stake = 0;
        emit StakeWithdrawn(msg.sender, amount);

        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    // =====================================================================
    // 7. OWNER FUNCTIONS
    // =====================================================================

    /// Opens a new round (only one active round at a time).
    function openRound(uint256 commitDuration, uint256 revealDuration)
        external
        onlyOwner
        whenNotPaused
        returns (uint256 roundId)
    {
        if (commitDuration < MIN_DURATION || commitDuration > MAX_DURATION) revert InvalidDuration();
        if (revealDuration < MIN_DURATION || revealDuration > MAX_DURATION) revert InvalidDuration();

        if (roundCount > 0) {
            Status s = rounds[roundCount].status;
            if (s == Status.COMMIT || s == Status.REVEAL) revert RoundStillActive();
        }

        roundId = ++roundCount;
        Round storage r = rounds[roundId];
        r.status = Status.COMMIT;
        r.commitEnd = block.timestamp + commitDuration;
        r.revealEnd = r.commitEnd + revealDuration;

        emit RoundOpened(roundId, r.commitEnd, r.revealEnd);
    }

    function pause() external onlyOwner {
        paused = true;
        emit PausedBy(msg.sender);
    }

    function unpause() external onlyOwner {
        paused = false;
        emit UnpausedBy(msg.sender);
    }

    // =====================================================================
    // 8. FINALIZATION (anyone can call it)
    // =====================================================================

    /// Sorts the revealed values, computes the median, checks the quorum
    /// and applies the penalties. Everything happens in ONE transaction (atomic).
    function finalizeRound(uint256 roundId) external inStatus(roundId, Status.REVEAL) {
        Round storage r = rounds[roundId];
        if (block.timestamp < r.revealEnd) revert RevealNotOver();

        uint256 n = r.revealers.length;

        // Quorum not reached: the round fails and nobody is penalized
        if (n < minQuorum) {
            r.status = Status.FAILED;
            emit RoundFailed(roundId, n);
            return;
        }

        // Copy the values, then sort them
        uint256[] memory vals = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            vals[i] = revealedValue[roundId][r.revealers[i]];
        }
        _sort(vals);
        uint256 median = vals[n / 2];

        // Effects
        r.status = Status.FINALIZED;
        r.medianValue = median;
        lastValue = median;
        lastUpdate = block.timestamp;

        _applyPenalties(roundId, median);

        emit RoundFinalized(roundId, median, n);
    }

    // =====================================================================
    // 9. READ FUNCTIONS
    // =====================================================================

    /// Validated value, ONLY if it is recent enough.
    function latestValue() external view returns (uint256 value, uint256 updatedAt) {
        if (lastUpdate == 0 || block.timestamp - lastUpdate > maxAge) revert StaleValue();
        return (lastValue, lastUpdate);
    }

    /// Test helper: computes the hash to send at commit time.
    function hashOf(uint256 value, uint256 secret, address reporter) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(value, secret, reporter));
    }

    /// Round details (the displayed state takes the current time into account).
    function getRound(uint256 roundId)
        external
        view
        returns (
            Status status,
            uint256 commitEnd,
            uint256 revealEnd,
            uint256 medianValue,
            uint256 commitCount,
            uint256 revealCount
        )
    {
        if (roundId == 0 || roundId > roundCount) revert RoundNotFound();
        Round storage r = rounds[roundId];
        status = r.status;
        if (status == Status.COMMIT && block.timestamp >= r.commitEnd) status = Status.REVEAL;
        return (status, r.commitEnd, r.revealEnd, r.medianValue, r.committers.length, r.revealers.length);
    }

    // =====================================================================
    // 10. INTERNAL FUNCTIONS
    // =====================================================================

    function _sync(uint256 roundId) internal {
        Round storage r = rounds[roundId];
        if (r.status == Status.COMMIT && block.timestamp >= r.commitEnd) {
            r.status = Status.REVEAL;
        }
    }

    /// A reporter is "honest" if they revealed AND stayed close to the median.
    function _isHonest(uint256 roundId, address rep, uint256 median) internal view returns (bool) {
        if (!hasRevealed[roundId][rep]) return false;
        uint256 v = revealedValue[roundId][rep];
        uint256 diff = v > median ? v - median : median - v;
        return diff * 100 <= median * MAX_DEVIATION_PERCENT;
    }

    /// Reporters at fault lose PENALTY_PERCENT % of their stake;
    /// the total is shared equally among the honest reporters (added to their stake).
    function _applyPenalties(uint256 roundId, uint256 median) internal {
        address[] storage cs = rounds[roundId].committers;
        uint256 len = cs.length;
        bool[] memory honest = new bool[](len);
        uint256 honestCount;
        uint256 pool;

        for (uint256 i = 0; i < len; i++) {
            address rep = cs[i];
            if (_isHonest(roundId, rep, median)) {
                honest[i] = true;
                honestCount++;
            } else {
                uint256 penalty = (reporters[rep].stake * PENALTY_PERCENT) / 100;
                reporters[rep].stake -= penalty;
                pool += penalty;
                emit ReporterSlashed(roundId, rep, penalty);
            }
        }

        if (honestCount == 0 || pool == 0) return;
        uint256 share = pool / honestCount;
        for (uint256 i = 0; i < len; i++) {
            if (honest[i]) reporters[cs[i]].stake += share;
        }
    }

    /// A reporter cannot withdraw their stake after committing in the current round.
    function _isLocked(address rep) internal view returns (bool) {
        if (roundCount == 0) return false;
        Round storage r = rounds[roundCount];
        bool active = (r.status == Status.COMMIT || r.status == Status.REVEAL);
        return active && commits[roundCount][rep] != bytes32(0);
    }

    /// Insertion sort (enough for a few reporters).
    function _sort(uint256[] memory a) internal pure {
        for (uint256 i = 1; i < a.length; i++) {
            uint256 key = a[i];
            uint256 j = i;
            while (j > 0 && a[j - 1] > key) {
                a[j] = a[j - 1];
                j--;
            }
            a[j] = key;
        }
    }
}
