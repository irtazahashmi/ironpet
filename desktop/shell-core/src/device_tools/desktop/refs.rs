//! The refs an agent holds: `#` and 12 random lowercase hex digits, each standing for one element the source keeps. A table belongs to
//! one pairing, holds at most 5,000 refs (the oldest go first) and is emptied by `forget`, so a ref from before a close, a switch-off
//! or another pairing never works.

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;

/// The most refs of one pairing.
pub const MAX_REFS: usize = 5_000;

/// What a ref stands for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    /// The source's handle of the element.
    pub handle: u64,
    pub pid: u32,
    pub app: String,
    pub window: String,
    pub role: String,
    pub name: String,
    /// A password field. The client never types into it or sets its value, whatever the server asks.
    pub secure: bool,
}

#[derive(Default)]
struct Pairing {
    by_ref: HashMap<String, Entry>,
    order: VecDeque<String>,
}

pub struct Refs {
    max: usize,
    tables: Mutex<HashMap<String, Pairing>>,
}

impl Default for Refs {
    fn default() -> Self {
        Self::new()
    }
}

fn random_ref() -> String {
    let mut bytes = [0u8; 6];
    if getrandom::getrandom(&mut bytes).is_err() {
        // No system randomness: a clock and a counter still make refs that differ.
        static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let n = COUNTER.fetch_add(1, std::sync::atomic::Ordering::SeqCst) ^ std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(0);
        bytes.copy_from_slice(&n.to_le_bytes()[..6]);
    }
    let mut out = String::from("#");
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

/// "#abc123def456" or "abc123def456", the same ref.
pub fn normalize(raw: &str) -> String {
    let trimmed = raw.trim().trim_start_matches('#').to_lowercase();
    format!("#{trimmed}")
}

impl Refs {
    pub fn new() -> Self {
        Self::with_max(MAX_REFS)
    }

    pub fn with_max(max: usize) -> Self {
        Self { max, tables: Mutex::new(HashMap::new()) }
    }

    fn tables(&self) -> std::sync::MutexGuard<'_, HashMap<String, Pairing>> {
        self.tables.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Gives `entry` a ref in the table of `key`. The second value is the handles of the refs that fell out of the table, which the
    /// caller releases in the source.
    pub fn insert(&self, key: &str, entry: Entry) -> (String, Vec<u64>) {
        let mut tables = self.tables();
        let table = tables.entry(key.to_string()).or_default();
        let mut reference = random_ref();
        while table.by_ref.contains_key(&reference) {
            reference = random_ref();
        }
        table.by_ref.insert(reference.clone(), entry);
        table.order.push_back(reference.clone());
        let mut dropped = Vec::new();
        while table.order.len() > self.max {
            if let Some(old) = table.order.pop_front() {
                if let Some(entry) = table.by_ref.remove(&old) {
                    dropped.push(entry.handle);
                }
            }
        }
        (reference, dropped)
    }

    pub fn lookup(&self, key: &str, reference: &str) -> Option<Entry> {
        self.tables().get(key)?.by_ref.get(&normalize(reference)).cloned()
    }

    /// Takes one ref out, for an element the source says is gone. Returns its handle.
    pub fn remove(&self, key: &str, reference: &str) -> Option<u64> {
        let mut tables = self.tables();
        let table = tables.get_mut(key)?;
        let reference = normalize(reference);
        let entry = table.by_ref.remove(&reference)?;
        table.order.retain(|r| *r != reference);
        Some(entry.handle)
    }

    pub fn len(&self, key: &str) -> usize {
        self.tables().get(key).map_or(0, |t| t.by_ref.len())
    }

    /// Empties the table of `key`. Returns the handles to release.
    pub fn forget(&self, key: &str) -> Vec<u64> {
        self.tables().remove(key).map(|t| t.by_ref.into_values().map(|e| e.handle).collect()).unwrap_or_default()
    }

    /// Empties every table. Returns the handles to release.
    pub fn forget_all(&self) -> Vec<u64> {
        std::mem::take(&mut *self.tables()).into_values().flat_map(|t| t.by_ref.into_values().map(|e| e.handle)).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(handle: u64) -> Entry {
        Entry { handle, pid: 10, app: "Notes".into(), window: "List".into(), role: "button".into(), name: "Add".into(), secure: false }
    }

    #[test]
    fn a_ref_is_a_hash_and_12_lowercase_hex_digits_and_finds_its_entry() {
        let refs = Refs::new();
        let (r, dropped) = refs.insert("k", entry(7));
        assert!(dropped.is_empty());
        assert_eq!(r.len(), 13);
        assert!(r.starts_with('#') && r[1..].chars().all(|c| c.is_ascii_digit() || ('a'..='f').contains(&c)), "{r}");
        assert_eq!(refs.lookup("k", &r).unwrap().handle, 7);
        assert_eq!(refs.lookup("k", &r[1..]).unwrap().handle, 7, "without the hash");
        assert_eq!(refs.lookup("k", &r.to_uppercase()).unwrap().handle, 7);
        let (other, _) = refs.insert("k", entry(8));
        assert_ne!(other, r);
    }

    #[test]
    fn a_ref_of_another_pairing_or_an_unknown_one_is_not_found() {
        let refs = Refs::new();
        let (r, _) = refs.insert("one", entry(1));
        assert!(refs.lookup("two", &r).is_none());
        assert!(refs.lookup("one", "#000000000000").is_none());
        assert!(refs.lookup("one", "").is_none());
    }

    #[test]
    fn forget_empties_a_pairing_and_gives_back_the_handles() {
        let refs = Refs::new();
        let (a, _) = refs.insert("one", entry(1));
        let (b, _) = refs.insert("one", entry(2));
        let (c, _) = refs.insert("two", entry(3));
        let mut handles = refs.forget("one");
        handles.sort();
        assert_eq!(handles, [1, 2]);
        assert!(refs.lookup("one", &a).is_none() && refs.lookup("one", &b).is_none());
        assert!(refs.lookup("two", &c).is_some());
        assert_eq!(refs.forget_all(), [3]);
        assert!(refs.lookup("two", &c).is_none());
    }

    #[test]
    fn the_oldest_refs_drop_out_past_the_limit_and_are_released() {
        let refs = Refs::with_max(3);
        let (first, _) = refs.insert("k", entry(1));
        for h in 2..=3 {
            refs.insert("k", entry(h));
        }
        let (_, dropped) = refs.insert("k", entry(4));
        assert_eq!(dropped, [1]);
        assert!(refs.lookup("k", &first).is_none());
        assert_eq!(refs.len("k"), 3);
        assert_eq!(MAX_REFS, 5_000);
    }

    #[test]
    fn remove_takes_one_ref_out() {
        let refs = Refs::new();
        let (r, _) = refs.insert("k", entry(9));
        assert_eq!(refs.remove("k", &r), Some(9));
        assert!(refs.lookup("k", &r).is_none());
        assert_eq!(refs.remove("k", &r), None);
        assert_eq!(refs.len("k"), 0);
    }
}
