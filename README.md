# Decentralized Oracle with Weather Insurance

Two Solidity smart contracts built for a Web3 programming course.

## What it does

- **QuorumOracle**: reporters lock ETH, send a hidden hash (commit), then reveal their value. The contract keeps the median, slashes reporters whose value is more than 10 % away from it (20 % of their stake), and refuses values older than `maxAge`.
- **WeatherInsurance**: a client buys a policy with a rainfall threshold and is paid 1 ETH once when the oracle value is above it.

## Features

Commit-reveal · median · quorum · staking and slashing · freshness check · access control · custom errors · checks-effects-interactions

## How to run (Remix IDE)

1. Compile both files in `contracts/` with Solidity 0.8.20 or later.
2. Deploy `QuorumOracle` with `_minQuorum = 3` and `_maxAge = 300`.
3. Deploy `WeatherInsurance` with the `QuorumOracle` address.
4. Fund the pool, register reporters, open a round, then commit, reveal and finalize.

## Test results (Remix VM)

| Scenario | Setup | Result |
| --- | --- | --- |
| 1. Honest round | 5 honest reporters | Finalized, median 100 |
| 2. Dishonest reporter | 5 reporters, 1 outlier | Median 101; outlier 5 → 4 ETH, each honest reporter 5 → 5.25 ETH |
| 3. Quorum not reached | 2 commits, minimum 3 | Round failed, no value accepted, stakes kept |
| Insurance claim | Threshold 90, oracle value 100 | Client paid 1 ETH once; pool 20 → 19 ETH |
| Security | Wrong caller, phase or input | 20 custom errors triggered, each one reverted |

Author: Hiba Djimarkan
