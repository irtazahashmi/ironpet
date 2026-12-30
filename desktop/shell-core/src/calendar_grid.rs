//! The month grid of the Inbox's date popup. Weeks start on Monday, as the Mac's graphical date picker shows them here. The functions
//! take the day of "today" as an argument, so a test does not depend on the clock.

use crate::timeline::{shift_day, weekday};

const MONTHS: [&str; 12] = [
    "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December",
];

/// The header over the columns, Monday first.
pub const WEEKDAY_HEADERS: [&str; 7] = ["Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"];

/// One day of the grid.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Cell {
    /// `yyyy-MM-dd`.
    pub day: String,
    /// The number shown in the cell, 1 to 31.
    pub number: u32,
    /// False for a day of the month before or after the one shown. The popup dims these.
    pub in_month: bool,
    pub today: bool,
    pub chosen: bool,
}

/// A month as whole weeks, Monday to Sunday.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MonthGrid {
    pub year: i32,
    pub month: u32,
    /// "December 2026".
    pub title: String,
    pub weeks: Vec<Vec<Cell>>,
}

/// Whether `year` has a 29th of February.
pub fn is_leap(year: i32) -> bool {
    (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
}

pub fn days_in_month(year: i32, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        _ if is_leap(year) => 29,
        _ => 28,
    }
}

/// The month `delta` months from `year`-`month`, as (year, month).
pub fn shift_month(year: i32, month: u32, delta: i32) -> (i32, u32) {
    let index = year * 12 + (month as i32 - 1) + delta;
    (index.div_euclid(12), index.rem_euclid(12) as u32 + 1)
}

/// The year and month of a `yyyy-MM-dd` day, or None when it is not one.
pub fn year_month(day: &str) -> Option<(i32, u32)> {
    if !crate::tasks::is_day(day) {
        return None;
    }
    Some((day[0..4].parse().ok()?, day[5..7].parse().ok()?))
}

/// "Dec 15" for `2026-12-15`, the text on the Add a task form's date button once a day is picked. The day itself when it is not one.
pub fn short_day(day: &str) -> String {
    match year_month(day) {
        Some((_, month)) => format!("{} {}", &MONTHS[month as usize - 1][..3], day[8..10].trim_start_matches('0')),
        None => day.to_string(),
    }
}

/// The grid for `year`-`month`: the weeks that hold the month, the days of the neighbouring months filling the first and last week.
/// `today` and `chosen` are `yyyy-MM-dd` days or empty.
pub fn month_grid(year: i32, month: u32, today: &str, chosen: &str) -> MonthGrid {
    let month = month.clamp(1, 12);
    let first = format!("{year:04}-{month:02}-01");
    // Monday is 0, so Sunday is 6.
    let lead = match weekday(&first).as_str() {
        "Monday" => 0,
        "Tuesday" => 1,
        "Wednesday" => 2,
        "Thursday" => 3,
        "Friday" => 4,
        "Saturday" => 5,
        _ => 6,
    };
    let count = days_in_month(year, month) as i64;
    let rows = (lead + count + 6) / 7;
    let mut weeks = Vec::new();
    for row in 0..rows {
        let mut week = Vec::new();
        for col in 0..7 {
            let offset = row * 7 + col - lead;
            let day = shift_day(&first, offset).unwrap_or_else(|| first.clone());
            let number = day[8..10].parse().unwrap_or(1);
            week.push(Cell { in_month: (0..count).contains(&offset), today: day == today, chosen: day == chosen, number, day });
        }
        weeks.push(week);
    }
    MonthGrid { year, month, title: format!("{} {year}", MONTHS[month as usize - 1]), weeks }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn december_2026_starts_on_monday_30_november_and_holds_five_whole_weeks() {
        let grid = month_grid(2026, 12, "2026-12-30", "2026-12-15");
        assert_eq!(grid.title, "December 2026");
        assert_eq!(grid.weeks.len(), 5);
        assert!(grid.weeks.iter().all(|w| w.len() == 7));
        let first = &grid.weeks[0][0];
        assert_eq!((first.day.as_str(), first.number, first.in_month), ("2026-11-30", 30, false));
        assert_eq!(grid.weeks[0][1].day, "2026-12-01");
        assert!(grid.weeks[0][1].in_month);
        let last = &grid.weeks[4][6];
        assert_eq!((last.day.as_str(), last.in_month), ("2027-01-03", false));
        assert_eq!(grid.weeks[4][2].day, "2026-12-30");
    }

    #[test]
    fn the_chosen_and_the_current_day_are_flagged_once() {
        let grid = month_grid(2026, 12, "2026-12-30", "2026-12-15");
        let cells: Vec<&Cell> = grid.weeks.iter().flatten().collect();
        let chosen: Vec<&str> = cells.iter().filter(|c| c.chosen).map(|c| c.day.as_str()).collect();
        let today: Vec<&str> = cells.iter().filter(|c| c.today).map(|c| c.day.as_str()).collect();
        assert_eq!(chosen, ["2026-12-15"]);
        assert_eq!(today, ["2026-12-30"]);
        assert_eq!(cells.iter().filter(|c| c.in_month).count(), 31);
    }

    #[test]
    fn january_2026_starts_on_thursday_so_the_first_week_opens_in_december() {
        let grid = month_grid(2026, 1, "", "");
        assert_eq!(grid.weeks[0][0].day, "2025-12-29");
        assert_eq!(grid.weeks[0][3].day, "2026-01-01");
        assert!(!grid.weeks[0][2].in_month && grid.weeks[0][3].in_month);
        assert_eq!(grid.weeks.len(), 5);
    }

    #[test]
    fn february_2027_fills_exactly_four_weeks_and_a_leap_february_has_a_29th() {
        // 1 February 2027 is a Monday and the month has 28 days.
        let plain = month_grid(2027, 2, "", "");
        assert_eq!(plain.weeks.len(), 4);
        assert!(plain.weeks.iter().flatten().all(|c| c.in_month));
        assert_eq!(plain.weeks[3][6].day, "2027-02-28");
        // 1 February 2028 is a Tuesday and the month has 29 days.
        let leap = month_grid(2028, 2, "", "");
        assert_eq!(leap.weeks[0][0].day, "2028-01-31");
        assert_eq!(leap.weeks.iter().flatten().filter(|c| c.in_month).count(), 29);
        assert!(leap.weeks.iter().flatten().any(|c| c.day == "2028-02-29" && c.in_month));
        assert_eq!(days_in_month(1900, 2), 28);
        assert_eq!(days_in_month(2000, 2), 29);
    }

    #[test]
    fn a_month_that_runs_into_a_sixth_week_gets_six_rows() {
        // 1 August 2026 is a Saturday and the month has 31 days.
        assert_eq!(month_grid(2026, 8, "", "").weeks.len(), 6);
    }

    #[test]
    fn months_shift_across_a_year() {
        assert_eq!(shift_month(2026, 12, 1), (2027, 1));
        assert_eq!(shift_month(2026, 1, -1), (2025, 12));
        assert_eq!(shift_month(2026, 6, -18), (2024, 12));
        assert_eq!(year_month("2026-12-15"), Some((2026, 12)));
        assert_eq!(year_month("soon"), None);
        assert_eq!(short_day("2026-12-05"), "Dec 5");
        assert_eq!(short_day("later"), "later");
    }
}
