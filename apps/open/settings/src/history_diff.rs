//! Preview the same typed state that the owner will restore. A note's first
//! field is its identity. Titles, positions and edit times can all change.
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

pub type Note = (i64, i64, String);

#[derive(Default, Clone, Debug, Eq, PartialEq)]
pub struct Book {
    pub revision: u64,
    pub notes: Vec<Note>,
}

/// Match Notes' two-slot reader, including recovery from an interrupted save.
/// Neither a malformed book nor a newer unsupported shape means "delete all".
pub fn read_book(slots: &[Vec<u8>; 2]) -> Result<Book, &'static str> {
    if slots.iter().all(Vec::is_empty) {
        return Ok(Book::default());
    }
    let book = slots
        .iter()
        .enumerate()
        .filter_map(|(slot, bytes)| {
            let (revision, notes) = serde_json::from_slice::<(u64, Vec<Note>)>(bytes).ok()?;
            (revision % 2 == slot as u64).then_some(Book { revision, notes })
        })
        .max_by_key(|book| book.revision)
        .ok_or("Can't read saved notes")?;
    if book.notes.iter().any(|note| note.2.len() > 65_536) {
        return Err("A note exceeds the size limit");
    }
    Ok(book)
}

fn index(book: &Book, id: i64) -> Result<Option<usize>, &'static str> {
    let mut found = book.notes.iter().enumerate().filter(|(_, n)| n.0 == id);
    let first = found.next().map(|(i, _)| i);
    if found.next().is_some() {
        return Err("These notes share a date. Restore Notes together.");
    }
    Ok(first)
}

/// Publish an older state as a *new* revision. A single-item restore leaves
/// all siblings and their relative ordering alone, including newer additions.
pub fn merge(live: &Book, past: &Book, one: Option<i64>) -> Result<Book, &'static str> {
    let revision = live
        .revision
        .checked_add(1)
        .ok_or("Notes revision limit reached")?;
    let Some(id) = one else {
        return Ok(Book {
            revision,
            notes: past.notes.clone(),
        });
    };
    let mut notes = live.notes.clone();
    match (index(live, id)?, index(past, id)?) {
        (Some(i), Some(j)) => notes[i] = past.notes[j].clone(),
        (None, Some(j)) => notes.insert(j.min(notes.len()), past.notes[j].clone()),
        (Some(i), None) => {
            notes.remove(i);
        }
        (None, None) => return Err("This note is no longer available"),
    }
    Ok(Book { revision, notes })
}

type Changes = Vec<(String, String)>;

fn title(note: &Note) -> &str {
    note.2
        .lines()
        .next()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("Untitled")
}

fn version(note: &Note) -> String {
    let (year, month, day) = violet::time::civil(note.1.div_euclid(86_400));
    let t = note.1.rem_euclid(86_400);
    format!(
        "{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02} UTC\n{}",
        t / 3600,
        t / 60 % 60,
        t % 60,
        note.2
    )
}

/// A legacy book may have multiple notes created in the same second.
/// Whole-book previews must still account for each of them.
fn entries(book: &Book) -> BTreeMap<(i64, usize), &Note> {
    let mut counts = BTreeMap::new();
    book.notes
        .iter()
        .map(|n| {
            let ordinal = counts.entry(n.0).or_insert(0);
            *ordinal += 1;
            ((n.0, *ordinal), n)
        })
        .collect()
}

fn order(book: &Book) -> Vec<&Note> {
    let mut rows: Vec<_> = book.notes.iter().collect();
    rows.sort_by_key(|n| std::cmp::Reverse(n.1));
    rows
}

pub fn describe(live: &Book, target: &Book) -> Changes {
    let before = entries(live);
    let after = entries(target);
    let mut changes = Vec::new();
    for (id, &new) in &after {
        match before.get(id) {
            Some(&old) if old == new => {}
            Some(&old) => changes.push((
                format!("Replace {}", title(old)),
                format!("Now · {}\n\nAfter restore · {}", version(old), version(new)),
            )),
            None => changes.push((format!("Bring back {}", title(new)), version(new))),
        }
    }
    for (id, &old) in &before {
        if !after.contains_key(id) {
            changes.push((format!("Remove {}", title(old)), version(old)));
        }
    }
    // Notes sorts by last edit, breaking ties by the saved sequence. Compare
    // the surviving notes so a single insertion doesn't label every row moved.
    let initial = order(live);
    let final_rows = order(target);
    let common = |id| before.contains_key(&(id, 1)) && after.contains_key(&(id, 1));
    let left = initial.iter().map(|n| n.0).filter(|&id| common(id));
    let right = final_rows.iter().map(|n| n.0).filter(|&id| common(id));
    let visible_move = left.ne(right);
    let stored_move = live
        .notes
        .iter()
        .map(|n| n.0)
        .filter(|&id| common(id))
        .ne(target.notes.iter().map(|n| n.0).filter(|&id| common(id)));
    if visible_move || stored_move {
        let (label, from, to) = if visible_move {
            ("Note order", initial, final_rows)
        } else {
            // The saved order can change even when last-edit sorting masks it.
            (
                "Saved note order",
                live.notes.iter().collect(),
                target.notes.iter().collect(),
            )
        };
        let list = |rows: Vec<&Note>| {
            rows.iter()
                .enumerate()
                .map(|(i, n)| format!("{}. {}", i + 1, title(n)))
                .collect::<Vec<_>>()
                .join("\n")
        };
        changes.push((
            label.into(),
            format!("Now\n{}\n\nAfter restore\n{}", list(from), list(to)),
        ));
    }
    changes
}

const HOME_ERROR: &str = "Incompatible Home layout";

/// Home serializes ordered lists, unordered sets and one map. Compare their
/// meanings, ignoring JSON whitespace and a HashSet's incidental iteration order.
fn layout(bytes: &[u8]) -> Result<BTreeMap<&'static str, String>, &'static str> {
    let mut fields = BTreeMap::new();
    if bytes.is_empty() {
        return Ok(fields);
    }
    let value: Value = serde_json::from_slice(bytes).map_err(|_| HOME_ERROR)?;
    for (key, value) in value.as_object().ok_or(HOME_ERROR)? {
        let label = match key.as_str() {
            "order" => "Home order",
            "recent" => "Recently opened",
            "hidden" => "Hidden apps",
            "new_apps" => "Apps marked new",
            "known_installed" if value.is_null() => continue,
            "known_installed" => "Apps known to Home",
            "sizes" => {
                let mut sizes = Vec::new();
                for (name, size) in value.as_object().ok_or(HOME_ERROR)? {
                    let size = match size.as_str() {
                        Some("Half") => "Half",
                        // Home's Layout::normalize_sizes migrates these on load.
                        Some("Full") => "Full (opens as Half)",
                        Some("Quarter") => "Quarter (opens as Half)",
                        _ => return Err(HOME_ERROR),
                    };
                    sizes.push(format!("{name} · {size}"));
                }
                if !sizes.is_empty() {
                    sizes.sort();
                    fields.insert("Tile sizes", sizes.join("\n"));
                }
                continue;
            }
            _ => return Err(HOME_ERROR),
        };
        let mut apps: Vec<_> = value
            .as_array()
            .ok_or(HOME_ERROR)?
            .iter()
            .map(|v| v.as_str().ok_or(HOME_ERROR))
            .collect::<Result<_, _>>()?;
        if !matches!(key.as_str(), "order" | "recent") {
            apps.sort_unstable();
            apps.dedup();
        }
        if !apps.is_empty() {
            fields.insert(label, apps.join(", "));
        } else if key == "known_installed" {
            fields.insert(label, "None".into());
        }
    }
    Ok(fields)
}

fn compare(before: BTreeMap<&str, String>, after: BTreeMap<&str, String>) -> Changes {
    let keys: BTreeSet<_> = before.keys().chain(after.keys()).copied().collect();
    keys.into_iter()
        .filter(|key| before.get(key) != after.get(key))
        .map(|key| {
            let default = match key {
                "Reduce Motion" => "Default (off)",
                "Touch Signals" => "Default (on)",
                _ => "Default",
            };
            let old = before.get(key).map_or(default, String::as_str);
            let new = after.get(key).map_or(default, String::as_str);
            (
                key.to_string(),
                format!("Now · {old}\nAfter restore · {new}"),
            )
        })
        .collect()
}

pub fn describe_home(live: &[u8], past: &[u8]) -> Result<Changes, &'static str> {
    Ok(compare(layout(live)?, layout(past)?))
}

fn preferences(bytes: &[u8]) -> BTreeMap<&'static str, String> {
    let mut fields = BTreeMap::new();
    for line in String::from_utf8_lossy(bytes).lines() {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let label = match key {
            "fp.haptics" => "Touch Signals",
            "fp.reduce" => "Reduce Motion",
            "time.city" => "Clock city",
            "time.24h" => "24-hour clock",
            "fp.theme" => "Theme",
            "fp.form" => "Appearance",
            _ => continue,
        };
        let text = match (key, value) {
            ("time.city", _) => value
                .parse::<usize>()
                .ok()
                .and_then(|i| violet::CITIES.get(i).copied())
                .unwrap_or(value),
            ("time.24h", "1" | "true") | (_, "on") => "On",
            ("time.24h", "0" | "false") | (_, "off") => "Off",
            _ => value,
        };
        fields.insert(label, text.to_owned());
    }
    fields
}

pub fn describe_settings(live: &[u8], past: &[u8]) -> Changes {
    compare(preferences(live), preferences(past))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn book(notes: &[(i64, i64, &str)]) -> Book {
        Book {
            revision: 7,
            notes: notes
                .iter()
                .map(|&(id, edit, text)| (id, edit, text.into()))
                .collect(),
        }
    }

    #[test]
    fn newest_intact_slot_wins_and_corruption_is_not_empty() {
        let good = br#"[7,[[1,2,"Kept"]]]"#.to_vec();
        let newer = br#"[8,[]]"#.to_vec();
        assert_eq!(
            read_book(&[newer.clone(), good.clone()]).unwrap().revision,
            8
        );
        let torn = b"[8,[[1".to_vec();
        assert_eq!(
            read_book(&[torn.clone(), good]).unwrap(),
            book(&[(1, 2, "Kept")])
        );
        assert!(read_book(&[torn, vec![]]).is_err());
        assert!(read_book(&[vec![], newer]).is_err());
        assert_eq!(read_book(&[vec![], vec![]]).unwrap(), Book::default());
    }

    #[test]
    fn one_item_can_revert_insert_and_delete_without_touching_siblings() {
        let live = book(&[(5, 7, "New"), (2, 6, "Same title\nLater")]);
        let past = book(&[(1, 2, "Same title\nDeleted"), (2, 5, "Same title\nEarlier")]);
        let reverted = merge(&live, &past, Some(2)).unwrap();
        assert_eq!(reverted.revision, 8);
        assert_eq!(
            reverted.notes,
            [live.notes[0].clone(), past.notes[1].clone()]
        );
        let preview = describe(&live, &reverted);
        assert_eq!(preview.len(), 1);
        assert!(
            preview[0].1.contains("Same title\nLater")
                && preview[0].1.contains("Same title\nEarlier")
        );
        let inserted = merge(&live, &past, Some(1)).unwrap();
        assert_eq!(&inserted.notes[1..], live.notes);
        let removed = merge(&live, &past, Some(5)).unwrap();
        assert_eq!(removed.notes, live.notes[1..]);
        assert_eq!(merge(&live, &past, None).unwrap().notes, past.notes);
        assert!(merge(&live, &past, Some(0)).is_err());
        assert!(merge(
            &Book {
                revision: u64::MAX,
                ..live
            },
            &past,
            None
        )
        .is_err());
    }

    #[test]
    fn duplicate_legacy_ids_cannot_overwrite_a_sibling() {
        let duplicate = book(&[(1, 4, "One"), (1, 4, "Two")]);
        let empty = Book::default();
        assert!(merge(&duplicate, &empty, Some(1)).is_err());
        assert!(merge(&empty, &duplicate, Some(1)).is_err());
        let full = merge(&empty, &duplicate, None).unwrap();
        assert_eq!(describe(&empty, &full).len(), 2);
        assert_eq!(describe(&full, &empty).len(), 2);
    }

    #[test]
    fn preview_accounts_for_order_when_edit_times_tie() {
        let first = book(&[(1, 9, "One"), (2, 9, "Two")]);
        let second = book(&[(2, 9, "Two"), (1, 9, "One")]);
        let changes = describe(&first, &second);
        assert_eq!(changes.len(), 1);
        assert!(changes[0].1.contains("1. Two\n2. One"));
        assert!(describe(&first, &merge(&first, &first, None).unwrap()).is_empty());
        let first = book(&[(1, 9, "One"), (2, 8, "Two")]);
        let second = book(&[(2, 8, "Two"), (1, 9, "One")]);
        assert_eq!(describe(&first, &second)[0].0, "Saved note order");
    }

    #[test]
    fn home_distinguishes_sequences_from_sets_and_fails_closed() {
        let now = br#"{"order":["a","b"],"hidden":["a","b"]}"#;
        let then = br#"{"order":["b","a"],"hidden":["b","a"]}"#;
        assert_eq!(
            describe_home(now, then).unwrap(),
            [(
                "Home order".into(),
                "Now · a, b\nAfter restore · b, a".into()
            )]
        );
        assert!(
            describe_home(&[], br#"{"hidden":[],"known_installed":null}"#)
                .unwrap()
                .is_empty()
        );
        assert!(describe_home(&[], br#"{"order":[2]}"#).is_err());
        assert!(describe_home(&[], br#"{"sizes":{"a":"Future"}}"#).is_err());
        assert!(describe_home(&[], br#"{"unrecognized":"other"}"#).is_err());
    }

    #[test]
    fn settings_diff_never_displays_values_outside_the_allowlist() {
        let before = b"fp.haptics=on\ntime.city=13\nfp.reduce=off\npasscode=private\n";
        let after = b"time.city=1\nfp.haptics=off\nfp.unlock=private\nfp.haptics.extra=private\n";
        let changes = describe_settings(before, after);
        assert_eq!(changes.len(), 3);
        assert!(changes
            .iter()
            .any(|(_, detail)| detail == "Now · London\nAfter restore · Oakland"));
        assert!(changes
            .iter()
            .any(|(_, detail)| detail == "Now · Off\nAfter restore · Default (off)"));
        assert!(!format!("{changes:?}").contains("private"));
    }
}
