// Copyright (C) 2026 The Polkadex Authors.
// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.17;

/**
 * @title DailyCap
 * @notice The most a Polkadex token contract pays out or mints in one UTC day, deliveries and timeout refunds
 * together. The day is `block.timestamp / 1 days`, so the count starts again at 00:00 UTC. A payout that would take
 * the day over the cap reverts with what is left of it today. A cap of 0 pays out nothing. Lowering the cap below
 * what was already paid out today leaves nothing for the rest of the day, raising it frees the difference at once.
 * Each token keeps one `State` after the rest of its storage, so existing proxies can upgrade.
 */
library DailyCap {
    /// @notice The cap, and what was paid out on `day`
    struct State {
        uint256 cap;
        uint256 day;
        uint256 used;
    }

    /// @notice Thrown when a payout of `amount` is more than the `left` of today's cap
    error DailyCapExceeded(uint256 amount, uint256 left);

    /// @notice The daily cap was set
    event DailyCapSet(uint256 cap);

    function set(State storage self, uint256 cap) internal {
        self.cap = cap;
        emit DailyCapSet(cap);
    }

    /// @notice What was paid out today, UTC, 0 on a day with no payout yet
    function usedToday(State storage self) internal view returns (uint256) {
        // the cap counts by the UTC day on purpose, and on Ethereum a block's time is fixed by its slot
        // forge-lint: disable-next-line(block-timestamp)
        return self.day == block.timestamp / 1 days ? self.used : 0;
    }

    /// @notice What can still be paid out today, UTC, 0 once the cap is reached or lowered below today's use
    function leftToday(State storage self) internal view returns (uint256) {
        uint256 used = usedToday(self);
        // forge-lint: disable-next-line(block-timestamp)
        return used < self.cap ? self.cap - used : 0;
    }

    /// @notice Counts `amount` against today's cap, or reverts with what is left of it
    function spend(State storage self, uint256 amount) internal {
        uint256 left = leftToday(self);
        if (amount > left) revert DailyCapExceeded(amount, left);
        // `used` stays at most `cap`, so this cannot overflow
        self.used = usedToday(self) + amount;
        self.day = block.timestamp / 1 days;
    }
}
