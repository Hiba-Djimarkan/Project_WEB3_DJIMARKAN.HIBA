// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// Minimal oracle interface: only latestValue() is needed.
/// The insurance contract does NOT need the full QuorumOracle code.
interface IQuorumOracle {
    function latestValue() external view returns (uint256 value, uint256 updatedAt);
}

/// @title WeatherInsurance
/// @notice Parametric insurance: if the oracle value (e.g. rainfall in mm)
///         is above the threshold chosen by the client, the policy is paid.
contract WeatherInsurance {
    // =====================================================================
    // TYPES
    // =====================================================================

    enum PolicyStatus { ACTIVE, PAID, EXPIRED }

    struct Policy {
        address client;
        uint256 threshold;   // trigger threshold
        uint256 expiry;      // end timestamp
        PolicyStatus status;
    }

    // =====================================================================
    // STATE VARIABLES
    // =====================================================================

    uint256 public constant PAYOUT = 1 ether;          // fixed payout
    uint256 public constant MIN_PREMIUM = 0.1 ether;   // minimum premium
    uint256 public constant MIN_DURATION = 60 seconds;
    uint256 public constant MAX_DURATION = 365 days;
    uint256 public constant MAX_THRESHOLD = 1_000_000;

    address public immutable owner;            // the insurer
    IQuorumOracle public immutable oracle;     // the oracle (external call)

    uint256 public pool;              // insurer liquidity (used to pay claims)
    uint256 public reserved;          // payouts reserved for ACTIVE policies
    uint256 public premiumsCollected; // collected premiums, withdrawable by the insurer
    uint256 public policyCount;

    mapping(uint256 => Policy) public policies;

    // =====================================================================
    // EVENTS AND ERRORS
    // =====================================================================

    event PoolFunded(address indexed insurer, uint256 amount);
    event PolicyBought(uint256 indexed policyId, address indexed client, uint256 threshold, uint256 expiry);
    event PolicyPaid(uint256 indexed policyId, address indexed client, uint256 oracleValue);
    event PolicyExpired(uint256 indexed policyId);
    event PremiumsWithdrawn(address indexed insurer, uint256 amount);

    error NotOwner();
    error InvalidInput();
    error PremiumTooLow();
    error PoolTooSmall();
    error PolicyNotFound();
    error NotPolicyClient();
    error PolicyNotActive();
    error PolicyHasExpired();
    error NotYetExpired();
    error BelowThreshold();
    error NothingToWithdraw();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address oracleAddress) {
        if (oracleAddress == address(0)) revert InvalidInput();
        owner = msg.sender;
        oracle = IQuorumOracle(oracleAddress);
    }

    // =====================================================================
    // INSURER
    // =====================================================================

    /// The insurer deposits ETH so that payouts can be made.
    function fundPool() external payable onlyOwner {
        if (msg.value == 0) revert InvalidInput();
        pool += msg.value;
        emit PoolFunded(msg.sender, msg.value);
    }

    /// The insurer withdraws the collected premiums (not the pool).
    function withdrawPremiums() external onlyOwner {
        uint256 amount = premiumsCollected;
        if (amount == 0) revert NothingToWithdraw();

        premiumsCollected = 0; // Effects before Interactions
        emit PremiumsWithdrawn(msg.sender, amount);

        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    // =====================================================================
    // CLIENT
    // =====================================================================

    /// The client pays the premium (msg.value) and chooses a threshold + a duration.
    function buyPolicy(uint256 threshold, uint256 duration) external payable returns (uint256 policyId) {
        if (msg.value < MIN_PREMIUM) revert PremiumTooLow();
        if (threshold == 0 || threshold > MAX_THRESHOLD) revert InvalidInput();
        if (duration < MIN_DURATION || duration > MAX_DURATION) revert InvalidInput();
        if (pool - reserved < PAYOUT) revert PoolTooSmall(); // the insurer must be able to pay

        reserved += PAYOUT;
        premiumsCollected += msg.value;

        policyId = ++policyCount;
        policies[policyId] = Policy({
            client: msg.sender,
            threshold: threshold,
            expiry: block.timestamp + duration,
            status: PolicyStatus.ACTIVE
        });

        emit PolicyBought(policyId, msg.sender, threshold, block.timestamp + duration);
    }

    /// The client claims the payout. The oracle is queried (external call).
    /// If the value is too old, the oracle reverts (StaleValue) -> no payment.
    function claim(uint256 policyId) external {
        Policy storage p = policies[policyId];
        if (p.client == address(0)) revert PolicyNotFound();
        if (msg.sender != p.client) revert NotPolicyClient();
        if (p.status != PolicyStatus.ACTIVE) revert PolicyNotActive();
        if (block.timestamp > p.expiry) revert PolicyHasExpired();

        (uint256 value, ) = oracle.latestValue(); // external call to QuorumOracle
        if (value <= p.threshold) revert BelowThreshold();

        // Effects BEFORE Interactions: no double payment possible
        p.status = PolicyStatus.PAID;
        reserved -= PAYOUT;
        pool -= PAYOUT;
        emit PolicyPaid(policyId, msg.sender, value);

        (bool ok, ) = payable(msg.sender).call{value: PAYOUT}("");
        if (!ok) revert TransferFailed();
    }

    /// Anyone can close an expired policy; the reserved payout is released.
    function expirePolicy(uint256 policyId) external {
        Policy storage p = policies[policyId];
        if (p.client == address(0)) revert PolicyNotFound();
        if (p.status != PolicyStatus.ACTIVE) revert PolicyNotActive();
        if (block.timestamp <= p.expiry) revert NotYetExpired();

        p.status = PolicyStatus.EXPIRED;
        reserved -= PAYOUT;
        emit PolicyExpired(policyId);
    }
}
