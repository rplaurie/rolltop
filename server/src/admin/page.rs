//! The HTML of the page. It has no scripts, and everything the charts show is also there as
//! text. Bars get their lengths from attributes of SVG, because the page's
//! Content-Security-Policy doesn't allow `style` attributes.

use std::fmt::Write;

use super::counting::{DAYS, Day};
use super::groups::{FEWEST_USERS, PerUser, Range, SMALLEST_GROUP};
use super::{Numbers, Totals};

/// What the page adds to `public/style.css`.
pub const STYLE: &str = "
:root { --line: #ddd5c5; }
@media (prefers-color-scheme: dark) { :root { --line: #403c36; } }
main { max-width: 42rem; }
section h2 { font-size: 1.25rem; line-height: 1.3; }
section p { margin-top: 0.4rem; }
.totals { display: grid; grid-template-columns: repeat(auto-fit, minmax(10rem, 1fr)); gap: 1.5rem; margin-top: 2.25rem; }
.totals dt { color: var(--secondary-text); font-size: 1rem; }
.totals dd { font-size: 2.5rem; font-weight: 700; line-height: 1.2; }
svg { display: block; width: 100%; }
.bar, .column { fill: var(--link); }
.track { fill: var(--line); }
.axis { stroke: var(--line); }
.hit { fill: transparent; }
.hit:hover + .column { fill: var(--text); }
text { fill: var(--secondary-text); font: 0.875rem \"Source Serif 4\", Georgia, serif; }
.days { height: 11rem; margin-top: 1rem; }
table { width: 100%; border-collapse: collapse; margin-top: 0.75rem; font-size: 1rem; font-variant-numeric: tabular-nums; }
th, td { padding: 0; }
th { font-weight: 400; text-align: left; }
td { text-align: right; }
.bars th { width: 9.5rem; }
.bars td:last-child { width: 6rem; }
.wide th { width: 6rem; }
.wide td:last-child { width: 13rem; }
.numbers th, .numbers td { padding: 0.2rem 0; border-bottom: 1px solid var(--line); }
.numbers thead th { color: var(--secondary-text); }
.numbers thead th + th { text-align: right; }
details { margin-top: 0.75rem; }
summary { cursor: pointer; color: var(--link); }
@media (max-width: 34rem) {
  .bars th { width: 8.25rem; }
  .bars td:last-child { width: 5rem; }
  .wide th { width: 5rem; }
  .wide td:last-child { width: 11rem; }
}
@media (forced-colors: active) { .bar, .column { fill: CanvasText; } }
";

pub fn html(numbers: &Numbers) -> String {
    let today = (numbers.now / 86_400) as u32;
    let minutes = numbers.now / 60 % (24 * 60);
    let body = [
        totals(numbers.totals.as_ref(), numbers.days.as_deref(), today),
        room(numbers.totals.as_ref()),
        storage(numbers.totals.as_ref()),
        letters(numbers.days.as_deref(), today),
        letters_per_user(numbers.days.as_deref()),
    ]
    .concat();
    format!(
        "<!doctype html>
<html lang=\"en\">
<head>
<meta charset=\"utf-8\">
<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">
<title>Numbers – Rolltop</title>
<meta name=\"robots\" content=\"noindex, nofollow\">
<meta name=\"color-scheme\" content=\"light dark\">
<link rel=\"icon\" type=\"image/png\" sizes=\"64x64\" href=\"/icon-64.png\">
<link rel=\"stylesheet\" href=\"/style.css\">
<style>{STYLE}</style>
</head>
<body>
<main>
<h1>Rolltop in numbers</h1>
<p class=\"small\">{date} {year}, {hour:02}:{minute:02} UTC. Only totals, and groups of at least {SMALLEST_GROUP} people.</p>
{body}</main>
</body>
</html>
",
        date = date(today),
        year = civil(today).0,
        hour = minutes / 60,
        minute = minutes % 60,
    )
}

// ---- The sections ----

const UNREADABLE: &str = "<p>These numbers can’t be read right now.</p>\n";

fn section(title: &str, content: &str) -> String {
    format!("<section>\n<h2>{title}</h2>\n{content}</section>\n")
}

fn totals(totals: Option<&Totals>, days: Option<&[Day]>, today: u32) -> String {
    let unknown = || "–".to_string();
    let yesterday = today - 1;
    let letters = days.and_then(|days| days.iter().find(|day| day.day == yesterday));
    format!(
        "<dl class=\"totals\">
<div><dt>Users</dt><dd>{}</dd></div>
<div><dt>Storage used</dt><dd>{}</dd></div>
<div><dt>Letters on {}</dt><dd>{}</dd></div>
</dl>
",
        totals.map_or_else(unknown, |totals| whole(totals.users)),
        totals.map_or_else(unknown, |totals| bytes(
            (totals.sizes.vaults + totals.sizes.database) as f64
        )),
        date(yesterday),
        letters.map_or_else(unknown, letters_of),
    )
}

fn room(totals: Option<&Totals>) -> String {
    let title = "How full the server is";
    let Some(totals) = totals else {
        return section(title, UNREADABLE);
    };
    let (sizes, limits) = (&totals.sizes, &totals.limits);
    let row = |name: &str, size: u64, limit: u64| {
        let share = size as f64 / limit.max(1) as f64;
        format!(
            "<tr><th scope=\"row\">{name}</th><td>{}</td><td>{} of {}, {}%</td></tr>\n",
            bar(share, true),
            bytes(size as f64),
            bytes(limit as f64),
            decimal(share * 100.0),
        )
    };
    let sign_ups = if limits.refuse_sign_ups(sizes) {
        "<strong>New accounts are refused, because there is no room for them.</strong>"
    } else {
        "There is room for new accounts."
    };
    section(
        title,
        &format!(
            "<table class=\"bars wide\">\n{}{}</table>
<p class=\"small\">{sign_ups} The vaults have the encrypted notes, and the database the accounts and their keys. Letters that wait for a Mac aren’t included.</p>\n",
            row("Vaults", sizes.vaults, limits.vaults),
            row("Database", sizes.database, limits.database),
        ),
    )
}

fn storage(totals: Option<&Totals>) -> String {
    let content = match totals {
        None => UNREADABLE.to_string(),
        Some(totals) => match &totals.storage {
            None => too_few(),
            Some(storage) => groups(storage, bytes, storage_range),
        },
    };
    section("Storage per user", &content)
}

fn letters(days: Option<&[Day]>, today: u32) -> String {
    let title = "Letters per day";
    let Some(days) = days else {
        let missing = "<p>There are no numbers: the counters can’t be read. If this stays, the migration <code>0006_letter_counts.sql</code> hasn’t been applied. Letters are sent all the same.</p>\n";
        return section(title, missing);
    };
    let Some(first) = days.first() else {
        let none = "<p>There are no numbers yet. The first ones come when a day is over, soon after midnight UTC.</p>\n";
        return section(title, none);
    };
    let shown: Vec<_> = (today - DAYS..today)
        .map(|number| (number, days.iter().find(|day| day.day == number)))
        .collect();
    // Before counting began, there is nothing to miss.
    let counted = || shown.iter().filter(|(number, _)| *number >= first.day);
    let mut notes = String::new();
    if counted().any(|(_, day)| day.is_none()) {
        notes += " Days with – are missing: they weren’t counted.";
    }
    if days.iter().any(|day| day.is_partial) {
        notes += " Days with * may have been counted only in part.";
    }
    let mut rows = String::new();
    for (number, day) in counted().rev() {
        let (letters, average, median) = match day {
            None => ("–".into(), "–".into(), "–".into()),
            Some(day) => {
                let per_user = |value: fn(&PerUser) -> f64| {
                    let value = day.per_user.as_ref().map(value);
                    value.map_or("–".to_string(), decimal)
                };
                (
                    letters_of(day),
                    per_user(|per_user| per_user.average),
                    per_user(|per_user| per_user.median),
                )
            }
        };
        let _ = writeln!(
            rows,
            "<tr><th scope=\"row\">{}</th><td>{letters}</td><td>{average}</td><td>{median}</td></tr>",
            date(*number)
        );
    }
    section(
        title,
        &format!(
            "{}<p class=\"small\">A letter counts once, however many Macs it goes to. Today comes when it is over, so that nobody can watch letters being sent.{notes}</p>
<details><summary>All days as a table</summary>
<table class=\"numbers\">
<thead><tr><th scope=\"col\">Day</th><th scope=\"col\">Letters</th><th scope=\"col\">Average per user</th><th scope=\"col\">Median</th></tr></thead>
<tbody>
{rows}</tbody>
</table>
</details>\n",
            columns(&shown, first.day),
        ),
    )
}

fn letters_per_user(days: Option<&[Day]>) -> String {
    let last = days.and_then(|days| days.iter().rev().find(|day| !day.is_partial));
    let content = match last {
        None => "<p>There are no numbers yet. They need one whole day.</p>\n".to_string(),
        Some(day) => match &day.per_user {
            None => too_few(),
            Some(per_user) => format!(
                "<p class=\"small\">On {}, the last whole day that was counted.</p>\n{}",
                date(day.day),
                groups(per_user, decimal, letters_range),
            ),
        },
    };
    section("Letters per user", &content)
}

fn too_few() -> String {
    format!(
        "<p>There are only totals while there are fewer than {FEWEST_USERS} users. Anything else could be about one of them.</p>\n"
    )
}

/// The average, the median and a bar for each range.
fn groups(per_user: &PerUser, value: fn(f64) -> String, name: fn(&Range) -> String) -> String {
    let mut content = format!(
        "<p>{} on average. The median is {}.</p>\n",
        value(per_user.average),
        value(per_user.median)
    );
    let ranges = &per_user.ranges;
    if ranges.len() == 1 {
        content += "<p class=\"small\">There are no groups to show, because all but one would be too small.</p>\n";
        return content;
    }
    let all: u64 = ranges.iter().map(|range| range.users).sum();
    let largest = ranges.iter().map(|range| range.users).max().unwrap_or(1);
    content += "<table class=\"bars\">\n";
    for range in ranges {
        let _ = writeln!(
            content,
            "<tr><th scope=\"row\">{}</th><td>{}</td><td>{} users</td></tr>",
            name(range),
            bar(range.users as f64 / largest as f64, false),
            whole(range.users),
        );
    }
    let _ = writeln!(
        content,
        "</table>\n<p class=\"small\">{} users in all. Groups of fewer than {SMALLEST_GROUP} are merged with the one next to them.</p>",
        whole(all)
    );
    content
}

// ---- Charts ----

/// `share` is from 0 to 1. The text beside it says the same, so screen readers skip it.
fn bar(share: f64, has_track: bool) -> String {
    let track = if has_track {
        "<rect class=\"track\" width=\"100%\" height=\"12\" rx=\"3\"/>"
    } else {
        ""
    };
    let width = share.clamp(0.0, 1.0) * 100.0;
    format!(
        "<svg height=\"12\" aria-hidden=\"true\">{track}<rect class=\"bar\" width=\"{width:.2}%\" height=\"12\" rx=\"3\"/></svg>"
    )
}

/// A column for each day. There is no `viewBox`, so the text keeps its size on a phone.
fn columns(days: &[(u32, Option<&Day>)], first_counted: u32) -> String {
    // In pixels, in an SVG that is 176 pixels high with the usual text size.
    const TOP: f64 = 24.0;
    const BASE: f64 = 148.0;
    let slot = 100.0 / days.len() as f64;
    let most = days.iter().filter_map(|(_, day)| *day);
    // The latest of them, if there are several.
    let most = most.max_by_key(|day| day.letters);
    let highest = most.map_or(0, |day| day.letters);

    let mut marks = String::new();
    for (i, (number, day)) in days.iter().enumerate() {
        let (left, middle) = (i as f64 * slot, (i as f64 + 0.5) * slot);
        let Some(day) = day else {
            if *number >= first_counted {
                let _ = write!(
                    marks,
                    "<text x=\"{middle:.2}%\" y=\"{}\" text-anchor=\"middle\">–</text>",
                    BASE - 6.0
                );
            }
            continue;
        };
        let height = match day.letters {
            0 => 0.0,
            // Any letter at all can be seen.
            letters => (letters as f64 / highest as f64 * (BASE - TOP)).max(3.0),
        };
        let _ = write!(
            marks,
            "<g><title>{}: {}</title><rect class=\"hit\" x=\"{left:.2}%\" y=\"0\" width=\"{slot:.2}%\" height=\"{BASE}\"/><rect class=\"column\" x=\"{:.2}%\" y=\"{:.1}\" width=\"{:.2}%\" height=\"{height:.1}\" rx=\"2\"/></g>",
            date(*number),
            count(day.letters, "letter"),
            left + slot * 0.15,
            BASE - height,
            slot * 0.7,
        );
        if day.letters == highest && highest > 0 && most.is_some_and(|most| most.day == day.day) {
            // At the edges, in line with the column, so that it isn't cut off.
            let (anchor, x) = match i {
                0 | 1 => ("start", left + slot * 0.15),
                i if i + 2 >= days.len() => ("end", left + slot * 0.85),
                _ => ("middle", middle),
            };
            let _ = write!(
                marks,
                "<text x=\"{x:.2}%\" y=\"{}\" text-anchor=\"{anchor}\">{}</text>",
                TOP - 7.0,
                whole(day.letters),
            );
        }
    }
    let (from, to) = (days[0].0, days[days.len() - 1].0);
    let summary = most.map_or(String::new(), |day| {
        let letters = count(day.letters, "letter");
        format!(" The most were {letters} on {}.", date(day.day))
    });
    format!(
        "<svg class=\"days\" role=\"img\" aria-label=\"Letters per day from {} to {}.{summary}\">{marks}<line class=\"axis\" x1=\"0\" x2=\"100%\" y1=\"{BASE}\" y2=\"{BASE}\"/><text x=\"0\" y=\"168\">{}</text><text x=\"100%\" y=\"168\" text-anchor=\"end\">{}</text></svg>\n",
        date(from),
        date(to),
        date(from),
        date(to),
    )
}

// ---- Words ----

/// With a mark that the text below the chart explains.
fn letters_of(day: &Day) -> String {
    let mark = if day.is_partial { "*" } else { "" };
    whole(day.letters) + mark
}

fn storage_range(range: &Range) -> String {
    let from = bytes(range.from as f64);
    match range.below {
        Some(below) if range.from == 0 => format!("Less than {}", bytes(below as f64)),
        Some(below) => format!("{from} to {}", bytes(below as f64)),
        None => format!("{from} or more"),
    }
}

fn letters_range(range: &Range) -> String {
    match range.below.map(|below| below - 1) {
        Some(0) => "None".into(),
        Some(last) if last == range.from => count(last, "letter"),
        Some(last) => format!("{} to {last} letters", range.from),
        None => format!("{} or more", range.from),
    }
}

fn count(number: u64, what: &str) -> String {
    let plural = if number == 1 { "" } else { "s" };
    format!("{} {what}{plural}", whole(number))
}

/// With a comma after the thousands.
fn whole(number: u64) -> String {
    let digits = number.to_string();
    let mut text = String::new();
    for (i, digit) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            text.push(',');
        }
        text.push(digit);
    }
    text
}

/// With one decimal place if the number is small.
fn decimal(number: f64) -> String {
    let rounded = (number * 10.0).round() / 10.0;
    if rounded == 0.0 && number > 0.0 {
        "less than 0.1".into()
    } else if rounded >= 10.0 || rounded.fract() == 0.0 {
        whole(number.round() as u64)
    } else {
        format!("{rounded:.1}")
    }
}

/// Rounded, and in steps of 1,000 like the limits.
fn bytes(number: f64) -> String {
    let mut number = number / 1000.0;
    let mut units = ["KB", "MB", "GB", "TB"].into_iter().peekable();
    let mut unit = units.next().unwrap_or_default();
    while number >= 999.5 && units.peek().is_some() {
        number /= 1000.0;
        unit = units.next().unwrap_or_default();
    }
    if number > 0.0 && number < 0.1 {
        return "less than 0.1 KB".into();
    }
    format!("{} {unit}", decimal(number))
}

/// Like "30 December".
fn date(day: u32) -> String {
    const MONTHS: [&str; 12] = [
        "January",
        "February",
        "March",
        "April",
        "May",
        "June",
        "July",
        "August",
        "September",
        "October",
        "November",
        "December",
    ];
    let (_, month, day) = civil(day);
    format!("{day} {}", MONTHS[month as usize - 1])
}

/// The year, month and day of the month, from the days since 1 January 1970. The algorithm is
/// `civil_from_days` from <https://howardhinnant.github.io/date_algorithms.html>.
fn civil(days: u32) -> (u32, u32, u32) {
    let days = days + 719_468;
    let (era, day_of_era) = (days / 146_097, days % 146_097);
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    // From March, so that a leap day is the last one.
    let month = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month + 2) / 5 + 1;
    let month = if month < 10 { month + 3 } else { month - 9 };
    (era * 400 + year_of_era + u32::from(month <= 2), month, day)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Sizes;
    use crate::space::Limits;

    /// 30 December 2026.
    const TODAY: u32 = 20_817;

    fn day(number: u32, letters: u64) -> Day {
        Day {
            day: number,
            letters,
            per_user: None,
            is_partial: false,
        }
    }

    fn numbers(users: u64, days: Option<Vec<Day>>) -> Numbers {
        Numbers {
            now: u64::from(TODAY) * 86_400 + 14 * 3600 + 5 * 60,
            totals: Some(Totals {
                users,
                sizes: Sizes {
                    database: 12_300_000,
                    vaults: 1_234_000_000,
                },
                limits: Limits {
                    database: 500_000_000,
                    vaults: 4_000_000_000,
                },
                storage: PerUser::of(vec![(20_000, users / 2), (3_000_000, users / 2)], {
                    super::super::STORAGE_RANGES
                }),
            }),
            days,
        }
    }

    #[test]
    fn dates() {
        for (days, expected) in [
            (0, (1970, 1, 1)),
            (59, (1970, 3, 1)),
            (11_016, (2000, 2, 29)),
            (11_017, (2000, 3, 1)),
            (TODAY, (2026, 12, 30)),
            (TODAY + 2, (2027, 1, 1)),
            (21_243, (2028, 2, 29)),
        ] {
            assert_eq!(civil(days), expected);
        }
        assert_eq!(date(TODAY), "30 December");
    }

    #[test]
    fn numbers_as_text() {
        for (number, text) in [
            (0, "0"),
            (999, "999"),
            (1000, "1,000"),
            (1234567, "1,234,567"),
        ] {
            assert_eq!(whole(number), text);
        }
        for (number, text) in [
            (0.0, "0"),
            (0.04, "less than 0.1"),
            (0.25, "0.3"),
            (2.0, "2"),
            (9.96, "10"),
            (12.5, "13"),
            (1234.0, "1,234"),
        ] {
            assert_eq!(decimal(number), text, "{number}");
        }
        for (number, text) in [
            (0.0, "0 KB"),
            (50.0, "less than 0.1 KB"),
            (100_000.0, "100 KB"),
            (999_600.0, "1 MB"),
            (1_234_000_000.0, "1.2 GB"),
            (5e15, "5,000 TB"),
        ] {
            assert_eq!(bytes(number), text, "{number}");
        }
    }

    #[test]
    fn ranges_as_text() {
        let range = |from, below| Range {
            from,
            below,
            users: 5,
        };
        for (from, below, text) in [
            (0, Some(1), "None"),
            (1, Some(2), "1 letter"),
            (0, Some(2), "0 to 1 letters"),
            (2, Some(5), "2 to 4 letters"),
            (25, None, "25 or more"),
        ] {
            assert_eq!(letters_range(&range(from, below)), text);
        }
        for (from, below, text) in [
            (0, Some(100_000), "Less than 100 KB"),
            (1_000_000, Some(10_000_000), "1 MB to 10 MB"),
            (50_000_000, None, "50 MB or more"),
        ] {
            assert_eq!(storage_range(&range(from, below)), text);
        }
    }

    #[test]
    fn the_page_shows_totals_and_groups() {
        let per_user = PerUser::of(vec![(0, 20), (1, 6), (7, 8)], &[0, 1, 2, 5, 10, 25]);
        let last = Day {
            per_user,
            ..day(TODAY - 1, 1062)
        };
        let html = html(&numbers(34, Some(vec![day(TODAY - 3, 5), last])));
        for text in [
            "30 December 2026, 14:05 UTC",
            "<dt>Users</dt><dd>34</dd>",
            "<dt>Storage used</dt><dd>1.2 GB</dd>",
            "<dt>Letters on 29 December</dt><dd>1,062</dd>",
            "1.2 GB of 4 GB, 31%",
            "12 MB of 500 MB, 2.5%",
            "There is room for new accounts.",
            "Less than 100 KB</th>",
            "17 users",
            "2 or more</th>",
            // The 28th.
            "Days with – are missing",
            "The most were 1,062 letters on 29 December.",
        ] {
            assert!(html.contains(text), "{text}\n{html}");
        }
        assert!(!html.contains("counted only in part"));
        assert!(!html.contains("style=") && !html.contains("<script"));
    }

    #[test]
    fn the_page_says_what_is_missing() {
        let few = html(&numbers(9, Some(vec![])));
        assert!(few.contains("only totals while there are fewer than 10 users"));
        assert!(few.contains("The first ones come when a day is over"));
        assert!(!few.contains("median"));

        let html = html(&Numbers {
            totals: None,
            ..numbers(9, None)
        });
        assert!(html.contains("<dt>Users</dt><dd>–</dd>"));
        assert!(html.contains("can’t be read right now"));
        assert!(html.contains("0006_letter_counts.sql"));
    }

    #[test]
    fn a_full_server_is_shown() {
        let mut numbers = numbers(20, Some(vec![]));
        numbers.totals.as_mut().unwrap().sizes.vaults = 5_000_000_000;
        let html = html(&numbers);
        assert!(html.contains("5 GB of 4 GB, 125%"));
        assert!(html.contains("New accounts are refused"));
        assert!(html.contains("width=\"100.00%\""));
    }
}
