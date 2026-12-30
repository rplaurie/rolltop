//! Makes one number per user into figures that say nothing about any one of them.
//!
//! What comes out is the average, the median, and how many users are in each range. Each
//! range has at least [`SMALLEST_GROUP`] users: a smaller one is merged with its neighbour,
//! also if it has none. So no small group shows, and none can be worked out from the total or
//! from the other ranges. With fewer than [`FEWEST_USERS`] there are no figures at all,
//! because then the median could be one person's.

use serde::{Deserialize, Serialize};

pub const SMALLEST_GROUP: u64 = 5;
pub const FEWEST_USERS: u64 = 10;

/// `users` of them have at least `from` and less than `below`. The last range has no end.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Range {
    pub from: u64,
    pub below: Option<u64>,
    pub users: u64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PerUser {
    pub average: f64,
    pub median: f64,
    pub ranges: Vec<Range>,
}

impl PerUser {
    /// From pairs of a value and how many users have it. `starts` has where each range begins,
    /// in ascending order and from 0. `None` if there are too few users.
    pub fn of(mut values: Vec<(u64, u64)>, starts: &[u64]) -> Option<Self> {
        values.sort_unstable();
        let users: u64 = values.iter().map(|(_, users)| users).sum();
        if users < FEWEST_USERS {
            return None;
        }
        let total: f64 = (values.iter())
            .map(|(value, users)| *value as f64 * *users as f64)
            .sum();
        let value_at = |place: u64| {
            let mut seen = 0;
            let found = values.iter().find(|(_, users)| {
                seen += users;
                seen > place
            });
            found.map_or(0.0, |(value, _)| *value as f64)
        };
        Some(Self {
            average: total / users as f64,
            median: (value_at((users - 1) / 2) + value_at(users / 2)) / 2.0,
            ranges: ranges(&values, starts),
        })
    }
}

fn ranges(values: &[(u64, u64)], starts: &[u64]) -> Vec<Range> {
    let mut ranges: Vec<Range> = Vec::new();
    for (i, &from) in starts.iter().enumerate() {
        let below = starts.get(i + 1).copied();
        let users = (values.iter())
            .filter(|(value, _)| *value >= from && below.is_none_or(|below| *value < below))
            .map(|(_, users)| users)
            .sum();
        match ranges.last_mut() {
            Some(last) if last.users < SMALLEST_GROUP => {
                last.below = below;
                last.users += users;
            }
            _ => ranges.push(Range { from, below, users }),
        }
    }
    // The last one has no neighbour above it.
    if ranges.len() > 1 {
        ranges
            .pop_if(|last| last.users < SMALLEST_GROUP)
            .inspect(|small| {
                let last = ranges.last_mut().expect("there was more than one");
                last.below = small.below;
                last.users += small.users;
            });
    }
    ranges
}

#[cfg(test)]
mod tests {
    use super::*;

    const STARTS: &[u64] = &[0, 1, 2, 5, 10];

    fn of(values: &[(u64, u64)]) -> Vec<(u64, Option<u64>, u64)> {
        let per_user = PerUser::of(values.to_vec(), STARTS).unwrap();
        (per_user.ranges.iter())
            .map(|range| (range.from, range.below, range.users))
            .collect()
    }

    #[test]
    fn few_users_have_no_figures() {
        assert_eq!(PerUser::of(vec![], STARTS), None);
        assert_eq!(PerUser::of(vec![(0, 5), (3, 4)], STARTS), None);
        assert!(PerUser::of(vec![(0, 5), (3, 5)], STARTS).is_some());
    }

    #[test]
    fn the_average_and_the_median() {
        for (values, average, median) in [
            (vec![(0, 10)], 0.0, 0.0),
            (vec![(7, 1), (0, 9)], 0.7, 0.0),
            // In the middle between the fifth and the sixth.
            (vec![(4, 5), (0, 5)], 2.0, 2.0),
            (vec![(0, 5), (1, 1), (9, 5)], 46.0 / 11.0, 1.0),
        ] {
            let per_user = PerUser::of(values, STARTS).unwrap();
            assert_eq!((per_user.average, per_user.median), (average, median));
        }
    }

    #[test]
    fn small_groups_are_merged() {
        let all = [(0, 20), (1, 5), (2, 3), (4, 2), (7, 6), (10, 4), (99, 1)];
        assert_eq!(
            of(&all),
            [
                (0, Some(1), 20),
                (1, Some(2), 5),
                (2, Some(5), 5),
                (5, Some(10), 6),
                (10, None, 5)
            ]
        );
        // With the ranges above, until there are enough.
        assert_eq!(
            of(&[(0, 4), (1, 1), (3, 7)]),
            [(0, Some(2), 5), (2, None, 7)]
        );
        // At the end, with the one below.
        assert_eq!(
            of(&[(0, 20), (1, 5), (50, 1)]),
            [(0, Some(1), 20), (1, None, 6)]
        );
        // An empty one isn't shown either, because that says something about everybody.
        assert_eq!(of(&[(0, 20)]), [(0, None, 20)]);
        assert_eq!(of(&[(50, 20)]), [(0, None, 20)]);
    }

    #[test]
    fn no_group_is_ever_small_and_nobody_is_missing() {
        // All ways to have 0 to 6 users in each range.
        for number in 0..7_u64.pow(5) {
            let values: Vec<_> = (STARTS.iter().enumerate())
                .map(|(i, &start)| (start, number / 7_u64.pow(i as u32) % 7))
                .collect();
            let users: u64 = values.iter().map(|(_, users)| users).sum();
            let Some(per_user) = PerUser::of(values, STARTS) else {
                assert!(users < FEWEST_USERS);
                continue;
            };
            let ranges = per_user.ranges;
            assert!(ranges.iter().all(|range| range.users >= SMALLEST_GROUP));
            assert_eq!(ranges.iter().map(|range| range.users).sum::<u64>(), users);
            assert_eq!((ranges[0].from, ranges.last().unwrap().below), (0, None));
            for pair in ranges.windows(2) {
                assert_eq!(pair[0].below, Some(pair[1].from));
            }
        }
    }
}
