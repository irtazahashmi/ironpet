//! The dates the Calendar and Reminders tools take and give, in one time zone: a port of `DeviceDates.swift`. The zone is behind a
//! trait, so the app uses the computer's own (`chrono::Local`) and a test fixes it, down to a day the clocks change.

use chrono::{DateTime, Datelike, Duration, NaiveDate, NaiveDateTime, NaiveTime, TimeZone, Timelike};

use super::source::Due;

/// A time zone, reduced to what the tools need.
pub trait Zone: Send + Sync {
    /// The offset from UTC in seconds, east positive, at the moment `utc` (UTC seconds).
    fn offset_at(&self, utc: i64) -> i32;
}

/// This computer's own time zone.
pub struct LocalZone;

impl Zone for LocalZone {
    fn offset_at(&self, utc: i64) -> i32 {
        use chrono::Offset;
        chrono::Local.timestamp_opt(utc, 0).single().map(|t| t.offset().fix().local_minus_utc()).unwrap_or(0)
    }
}

/// The wall clock of `utc` in `zone`.
pub fn local(zone: &dyn Zone, utc: i64) -> NaiveDateTime {
    DateTime::from_timestamp(utc + zone.offset_at(utc) as i64, 0).map(|t| t.naive_utc()).unwrap_or_default()
}

/// The moment a wall clock time falls on. A time the clocks skip (spring) is read with the offset from before the change, which puts
/// it after the gap. A time that happens twice (autumn) is the first one.
pub fn to_utc(zone: &dyn Zone, wall: NaiveDateTime) -> i64 {
    let base = wall.and_utc().timestamp();
    let before = zone.offset_at(base - 86_400) as i64;
    let after = zone.offset_at(base + 86_400) as i64;
    [before, after]
        .into_iter()
        .map(|offset| base - offset)
        .filter(|utc| zone.offset_at(*utc) as i64 == base - utc)
        .min()
        .unwrap_or(base - before)
}

/// A parsed argument.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Parsed {
    pub utc: i64,
    /// True for `YYYY-MM-DD`, where `utc` is the start of that day.
    pub date_only: bool,
}

fn two(text: &str) -> Option<u32> {
    (text.len() == 2 && text.bytes().all(|b| b.is_ascii_digit())).then(|| text.parse().ok()).flatten()
}

fn day_of(text: &str) -> Option<NaiveDate> {
    let mut pieces = text.split('-');
    let (year, month, day) = (pieces.next()?, pieces.next()?, pieces.next()?);
    if pieces.next().is_some() || year.len() != 4 || !year.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    NaiveDate::from_ymd_opt(year.parse().ok()?, two(month)?, two(day)?)
}

/// `HH:MM` or `HH:MM:SS` with nothing after it.
fn clock_of(text: &str) -> Option<NaiveTime> {
    let pieces: Vec<&str> = text.split(':').collect();
    if pieces.len() != 2 && pieces.len() != 3 {
        return None;
    }
    let second = if pieces.len() == 3 { two(pieces[2])? } else { 0 };
    NaiveTime::from_hms_opt(two(pieces[0])?, two(pieces[1])?, second)
}

/// `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM` (also with seconds or a space) in this zone, or ISO 8601 with an offset or `Z`.
pub fn parse(zone: &dyn Zone, text: &str) -> Option<Parsed> {
    let text = text.trim();
    let (first, rest) = match text.find(['T', ' ']) {
        Some(at) => (&text[..at], Some(text[at + 1..].trim_start())),
        None => (text, None),
    };
    let day = day_of(first)?;
    let Some(rest) = rest else {
        return Some(Parsed { utc: to_utc(zone, day.and_time(NaiveTime::MIN)), date_only: true });
    };
    if let Some(clock) = clock_of(rest) {
        return Some(Parsed { utc: to_utc(zone, day.and_time(clock)), date_only: false });
    }
    let normal = format!("{first}T{rest}");
    DateTime::parse_from_rfc3339(&normal).ok().map(|t| Parsed { utc: t.timestamp(), date_only: false })
}

/// `2026-12-28T09:30:00+01:00`.
pub fn iso(zone: &dyn Zone, utc: i64) -> String {
    let wall = local(zone, utc);
    let offset = zone.offset_at(utc);
    let (sign, magnitude) = if offset < 0 { ('-', -offset) } else { ('+', offset) };
    format!("{}{sign}{:02}:{:02}", wall.format("%Y-%m-%dT%H:%M:%S"), magnitude / 3600, magnitude % 3600 / 60)
}

/// `2026-12-28`.
pub fn day(zone: &dyn Zone, utc: i64) -> String {
    local(zone, utc).format("%Y-%m-%d").to_string()
}

/// The last day an all-day event covers: its end may be the start of the next day or the last moment of its last day.
pub fn last_day(zone: &dyn Zone, start: i64, end: i64) -> String {
    day(zone, if end > start { end - 1 } else { start })
}

pub fn start_of_day(zone: &dyn Zone, utc: i64) -> i64 {
    to_utc(zone, local(zone, utc).date().and_time(NaiveTime::MIN))
}

/// `days` calendar days later at the same wall clock time, which is not `days * 86400` seconds across a change of the clocks.
pub fn adding_days(zone: &dyn Zone, days: i64, utc: i64) -> i64 {
    to_utc(zone, local(zone, utc) + Duration::days(days))
}

/// A reminder's due date from a parsed value: a date alone has no time.
pub fn due(zone: &dyn Zone, parsed: Parsed, zone_name: &str) -> Due {
    let wall = local(zone, parsed.utc);
    Due {
        year: wall.year(),
        month: wall.month(),
        day: wall.day(),
        hour: (!parsed.date_only).then(|| wall.hour()),
        minute: (!parsed.date_only).then(|| wall.minute()),
        time_zone: (!parsed.date_only).then(|| zone_name.to_string()),
    }
}

/// The moment a due date with a time falls on, or None for a date alone.
pub fn moment(zone: &dyn Zone, due: &Due) -> Option<i64> {
    let day = NaiveDate::from_ymd_opt(due.year, due.month, due.day)?;
    let clock = NaiveTime::from_hms_opt(due.hour?, due.minute.unwrap_or(0), 0)?;
    Some(to_utc(zone, day.and_time(clock)))
}

/// `2026-12-28` or `2026-12-28T09:00`.
pub fn due_text(due: &Due) -> String {
    let day = format!("{:04}-{:02}-{:02}", due.year, due.month, due.day);
    match due.hour {
        Some(hour) => format!("{day}T{hour:02}:{:02}", due.minute.unwrap_or(0)),
        None => day,
    }
}

#[cfg(test)]
pub(crate) mod fixtures {
    use super::Zone;

    /// Europe/Berlin for the years 2020 to 2035: UTC+1, and UTC+2 from the last Sunday of March 01:00 UTC to the last Sunday of October
    /// 01:00 UTC.
    pub struct Berlin;

    fn last_sunday(year: i32, month: u32) -> i64 {
        use chrono::{Datelike, NaiveDate};
        let last = NaiveDate::from_ymd_opt(year, month, 31).unwrap();
        let back = last.weekday().num_days_from_sunday() as i64;
        (last - chrono::Duration::days(back)).and_hms_opt(1, 0, 0).unwrap().and_utc().timestamp()
    }

    impl Zone for Berlin {
        fn offset_at(&self, utc: i64) -> i32 {
            use chrono::Datelike;
            let year = chrono::DateTime::from_timestamp(utc, 0).unwrap().year();
            if utc >= last_sunday(year, 3) && utc < last_sunday(year, 10) {
                7200
            } else {
                3600
            }
        }
    }

    /// A zone that never changes.
    pub struct Fixed(pub i32);

    impl Zone for Fixed {
        fn offset_at(&self, _: i64) -> i32 {
            self.0
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fixtures::{Berlin, Fixed};
    use super::*;

    fn at(zone: &dyn Zone, text: &str) -> i64 {
        parse(zone, text).unwrap().utc
    }

    #[test]
    fn the_three_forms_parse_in_the_zone_and_a_date_alone_is_marked() {
        let zone = Berlin;
        assert_eq!(parse(&zone, "2026-12-28"), Some(Parsed { utc: at(&zone, "2026-12-28T00:00"), date_only: true }));
        assert_eq!(iso(&zone, at(&zone, "2026-12-28T09:30")), "2026-12-28T09:30:00+01:00");
        assert_eq!(iso(&zone, at(&zone, "2026-12-28 09:30:15")), "2026-12-28T09:30:15+01:00");
        assert_eq!(iso(&zone, at(&zone, "2026-07-01T09:30")), "2026-07-01T09:30:00+02:00");
        assert_eq!(at(&zone, "2026-12-28T09:30:00+01:00"), at(&zone, "2026-12-28T09:30"));
        assert_eq!(at(&zone, "2026-12-28T08:30:00Z"), at(&zone, "2026-12-28T09:30"));
        assert_eq!(at(&zone, "2026-12-28T03:30:00-05:00"), at(&zone, "2026-12-28T09:30"));
        assert!(!parse(&zone, "2026-12-28T09:30").unwrap().date_only);
    }

    #[test]
    fn text_that_is_not_a_date_does_not_parse() {
        let zone = Berlin;
        for bad in ["", "tomorrow", "2026-02-30", "2026-13-01", "26-12-28", "2026-12-28T25:00", "2026-12-28T9:30", "2026-12-28T09:30 extra", "2026-12-28T09:30:00+25:00x"] {
            assert_eq!(parse(&zone, bad), None, "{bad}");
        }
    }

    #[test]
    fn a_day_is_23_or_25_hours_when_the_clocks_change() {
        let zone = Berlin;
        let spring = at(&zone, "2026-03-29");
        let next = adding_days(&zone, 1, spring);
        assert_eq!(next - spring, 23 * 3600);
        assert_eq!(iso(&zone, next), "2026-03-30T00:00:00+02:00");
        let autumn = at(&zone, "2026-10-25");
        assert_eq!(adding_days(&zone, 1, autumn) - autumn, 25 * 3600);
        // The same wall clock time on both sides of the change keeps its hour.
        assert_eq!(iso(&zone, adding_days(&zone, 1, at(&zone, "2026-03-28T09:00"))), "2026-03-29T09:00:00+02:00");
        assert_eq!(start_of_day(&zone, at(&zone, "2026-03-29T15:00")), spring);
    }

    #[test]
    fn a_time_the_clocks_skip_lands_after_the_gap_and_a_repeated_time_is_the_first_one() {
        let zone = Berlin;
        assert_eq!(iso(&zone, at(&zone, "2026-03-29T02:30")), "2026-03-29T03:30:00+02:00");
        assert_eq!(iso(&zone, at(&zone, "2026-10-25T02:30")), "2026-10-25T02:30:00+02:00");
    }

    #[test]
    fn the_last_day_of_an_all_day_event_covers_both_ways_an_end_is_stored() {
        let zone = Fixed(3600);
        let start = at(&zone, "2026-12-28");
        let next = at(&zone, "2026-12-29");
        assert_eq!(last_day(&zone, start, next), "2026-12-28");
        assert_eq!(last_day(&zone, start, next - 1), "2026-12-28");
        assert_eq!(last_day(&zone, start, at(&zone, "2026-12-31")), "2026-12-30");
        assert_eq!(last_day(&zone, start, start), "2026-12-28");
    }

    #[test]
    fn a_due_date_keeps_its_time_only_when_it_has_one() {
        let zone = Fixed(3600);
        let timed = due(&zone, parse(&zone, "2026-12-29T09:00").unwrap(), "Europe/Berlin");
        assert_eq!((timed.hour, timed.minute, timed.time_zone.as_deref()), (Some(9), Some(0), Some("Europe/Berlin")));
        assert_eq!(due_text(&timed), "2026-12-29T09:00");
        assert_eq!(moment(&zone, &timed), Some(at(&zone, "2026-12-29T09:00")));
        let day_only = due(&zone, parse(&zone, "2026-12-29").unwrap(), "Europe/Berlin");
        assert_eq!((day_only.hour, day_only.time_zone.clone()), (None, None));
        assert_eq!(due_text(&day_only), "2026-12-29");
        assert_eq!(moment(&zone, &day_only), None);
    }
}
