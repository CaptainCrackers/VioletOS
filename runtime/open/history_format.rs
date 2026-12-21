//! Shared by the trusted Runtime and Settings. No paths, manifests or capabilities on the wire.
//! Snapshot version changes when a participant's storage schema changes.
extern crate alloc;
use self::alloc::{string::String, vec::Vec};

pub const WINDOW: &str = "/tmp/.time-machine";
pub const LIMIT: usize = 192 * 1024;
pub const SLOTS: usize = 6;
pub const UNDO: usize = SLOTS;
pub const LIVE: usize = SLOTS + 1;
pub const PREFS: &[&str] = &[
    "fp.haptics",
    "fp.reduce",
    "time.city",
    "time.24h",
    "fp.theme",
    "fp.form",
];
pub const BAD: &str = "Incompatible checkpoint";
pub type Result<T> = core::result::Result<T, &'static str>;

#[derive(Clone, Default, Debug, PartialEq, Eq)]
pub struct Snapshot {
    pub seq: u64,
    pub date: i64,
    pub notes: [Vec<u8>; 2],
    pub home: Vec<u8>,
    pub prefs: Vec<u8>,
    // Only digests are returned to Settings. Executables never cross the bridge.
    pub apps: Vec<(String, Vec<u8>)>,
}
fn put(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(bytes);
}
fn take<'a>(bytes: &mut &'a [u8], n: usize) -> Result<&'a [u8]> {
    let (value, rest) = bytes.split_at_checked(n).ok_or(BAD)?;
    *bytes = rest;
    Ok(value)
}
fn get<'a>(bytes: &mut &'a [u8]) -> Result<&'a [u8]> {
    let n = u32::from_le_bytes(take(bytes, 4)?.try_into().unwrap()) as usize;
    take(bytes, n)
}
impl Snapshot {
    pub fn encode(&self) -> Result<Vec<u8>> {
        let mut out = Vec::from(*b"VTM1");
        out.extend_from_slice(&self.seq.to_le_bytes());
        out.extend_from_slice(&self.date.to_le_bytes());
        for data in [&self.notes[0], &self.notes[1], &self.home, &self.prefs] {
            put(&mut out, data)
        }
        for (name, app) in &self.apps {
            put(&mut out, name.as_bytes());
            put(&mut out, app)
        }
        if self.apps.len() > 128 || out.len() > LIMIT {
            return Err("Checkpoint too large");
        }
        Ok(out)
    }
    pub fn decode(mut bytes: &[u8]) -> Result<Self> {
        if bytes.len() > LIMIT || take(&mut bytes, 4)? != b"VTM1" {
            return Err(BAD);
        }
        let mut s = Self {
            seq: u64::from_le_bytes(take(&mut bytes, 8)?.try_into().unwrap()),
            date: i64::from_le_bytes(take(&mut bytes, 8)?.try_into().unwrap()),
            notes: [get(&mut bytes)?.to_vec(), get(&mut bytes)?.to_vec()],
            home: get(&mut bytes)?.to_vec(),
            prefs: get(&mut bytes)?.to_vec(),
            apps: Vec::new(),
        };
        while !bytes.is_empty() {
            if s.apps.len() >= 128 {
                return Err(BAD);
            }
            let name = core::str::from_utf8(get(&mut bytes)?).map_err(|_| BAD)?;
            if name.is_empty() || name.len() > 64 || s.apps.iter().any(|(n, _)| n == name) {
                return Err(BAD);
            }
            s.apps.push((String::from(name), get(&mut bytes)?.to_vec()))
        }
        Ok(s)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn incompatible_or_torn_records_fail_closed() {
        let s = Snapshot::default();
        let mut data = s.encode().unwrap();
        assert_eq!(Snapshot::decode(&data).unwrap(), s);
        for i in 0..data.len() {
            assert!(Snapshot::decode(&data[..i]).is_err())
        }
        data[3] = b'9';
        assert!(Snapshot::decode(&data).is_err());
        assert!(Snapshot {
            home: vec![0; LIMIT],
            ..s
        }
        .encode()
        .is_err());
    }
}
