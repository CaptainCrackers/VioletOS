//! The disk the host tests run on, and the power-cut sweep.
//!
//! The disk keeps a log of every write and flush. From the log, `sweep`
//! rebuilds what the medium could hold had power been lost at each point:
//! the device may hold writes in a volatile cache until a flush returns, in
//! any order, so after a cut any subset of the unflushed sector writes may be
//! there, and the sector being written may be torn (its start new, its end
//! old). Each such image is handed to the caller, who mounts it and checks.
//! This is a model: what a real eMMC does on power loss is only established
//! on the handset.
use crate::blockdev::BlockDev;
use std::cell::RefCell;
use std::rc::Rc;

pub enum Op {
    Write { lba: u64, data: Vec<u8> },
    Flush,
}

#[derive(Default)]
pub struct State {
    /// What the running system reads: every write applied.
    pub image: Vec<u8>,
    pub log: Vec<Op>,
    pub recording: bool,
    /// The image when recording began (taken as durable).
    pub base: Vec<u8>,
    /// Writes and flushes so far, and the count at which they start failing.
    pub ops: usize,
    pub fail_at: Option<usize>,
    /// The flush after this many more answers an error, once; what was
    /// written stays written.
    pub fail_flush: Option<usize>,
    pub discarded: u64,
    /// Sectors read so far.
    pub reads: u64,
}

#[derive(Clone)]
pub struct TestDisk(pub Rc<RefCell<State>>);

impl TestDisk {
    pub fn new(sectors: usize) -> Self {
        Self::from_image(vec![0xa5; sectors * 512])
    }
    pub fn from_image(image: Vec<u8>) -> Self {
        TestDisk(Rc::new(RefCell::new(State { image, ..State::default() })))
    }
    /// Log from here on. Call when everything written so far is flushed.
    pub fn record(&self) {
        let mut s = self.0.borrow_mut();
        s.base = s.image.clone();
        s.log.clear();
        s.recording = true;
    }
    pub fn log_len(&self) -> usize {
        self.0.borrow().log.len()
    }
    pub fn fail_at(&self, op: Option<usize>) {
        let mut s = self.0.borrow_mut();
        s.ops = 0;
        s.fail_at = op;
    }
    pub fn image(&self) -> Vec<u8> {
        self.0.borrow().image.clone()
    }
    fn step(s: &mut State) -> Result<(), ()> {
        if s.fail_at.is_some_and(|at| s.ops >= at) {
            return Err(());
        }
        s.ops += 1;
        Ok(())
    }
}

impl BlockDev for TestDisk {
    fn sectors(&self) -> u64 {
        (self.0.borrow().image.len() / 512) as u64
    }
    fn read(&mut self, lba: u64, buf: &mut [u8]) -> Result<(), ()> {
        let mut s = self.0.borrow_mut();
        let at = lba as usize * 512;
        if buf.len() % 512 != 0 || at + buf.len() > s.image.len() || s.fail_at.is_some_and(|f| s.ops >= f) {
            return Err(());
        }
        buf.copy_from_slice(&s.image[at..at + buf.len()]);
        s.reads += (buf.len() / 512) as u64;
        Ok(())
    }
    fn write(&mut self, lba: u64, buf: &[u8]) -> Result<(), ()> {
        let mut s = self.0.borrow_mut();
        let at = lba as usize * 512;
        if buf.len() % 512 != 0 || at + buf.len() > s.image.len() {
            return Err(());
        }
        Self::step(&mut s)?;
        s.image[at..at + buf.len()].copy_from_slice(buf);
        if s.recording {
            s.log.push(Op::Write { lba, data: buf.to_vec() });
        }
        Ok(())
    }
    fn flush(&mut self) -> Result<(), ()> {
        let mut s = self.0.borrow_mut();
        Self::step(&mut s)?;
        s.fail_flush = match s.fail_flush {
            Some(0) => {
                s.fail_flush = None;
                return Err(());
            }
            n => n.map(|n| n - 1),
        };
        if s.recording {
            s.log.push(Op::Flush);
        }
        Ok(())
    }
    fn discard(&mut self, _lba: u64, sectors: u64) -> Result<(), ()> {
        self.0.borrow_mut().discarded += sectors;
        Ok(())
    }
}

pub struct Rng(pub u64);
impl Rng {
    pub fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    pub fn below(&mut self, n: u64) -> u64 {
        self.next() % n.max(1)
    }
}

/// Seeds per cut point: 2 by default, more with STORAGE_CRASH_SEEDS.
pub fn seeds() -> u64 {
    std::env::var("STORAGE_CRASH_SEEDS").ok().and_then(|v| v.parse().ok()).unwrap_or(2)
}

fn put(image: &mut [u8], lba: u64, sector: &[u8]) {
    let at = lba as usize * 512;
    image[at..at + 512].copy_from_slice(sector);
}
/// A torn sector: the first `split` bytes new, the rest as they were.
fn tear(image: &mut [u8], lba: u64, sector: &[u8], split: usize) {
    let at = lba as usize * 512;
    image[at..at + split].copy_from_slice(&sector[..split]);
}

fn apply(image: &mut [u8], op: &(u64, &[u8])) {
    let at = op.0 as usize * 512;
    image[at..at + op.1.len()].copy_from_slice(op.1);
}

fn emit_cut<'a>(
    durable: &[u8],
    pending: &[(u64, &'a [u8])],
    log_cut: Option<&'a Op>,
    cut: usize,
    rng: &mut Rng,
    dry_run: bool,
    mut check: impl FnMut(usize, Vec<u8>),
) -> usize {
    let n_seeds = seeds();
    let mut images = 0;
    let mut emit = |image: Option<Vec<u8>>| {
        images += 1;
        if let Some(img) = image {
            check(cut, img);
        }
    };
    let build_all = || {
        let mut all = durable.to_vec();
        for op in pending {
            apply(&mut all, op);
        }
        all
    };
    emit((!dry_run).then(|| durable.to_vec()));
    let all = if !dry_run && (!pending.is_empty() || matches!(log_cut, Some(Op::Write { .. }))) {
        Some(build_all())
    } else {
        None
    };
    if !pending.is_empty() {
        emit(all.clone());
    }
    if let Some(Op::Write { lba, data }) = log_cut {
        let n = data.len() / 512;
        for seed in 0..n_seeds {
            let whole = rng.below(n as u64 + 1) as usize;
            let tear_prefix = (whole < n && seed % 2 == 0).then(|| rng.below(512) as usize);
            if let Some(ref base_all) = all {
                let mut image = base_all.clone();
                for k in 0..whole {
                    put(&mut image, lba + k as u64, &data[k * 512..][..512]);
                }
                if let Some(split) = tear_prefix {
                    tear(&mut image, lba + whole as u64, &data[whole * 512..][..512], split);
                }
                emit(Some(image));
            } else {
                emit(None);
            }
            let torn = rng.below(n as u64) as usize;
            if let Some(ref base_all) = all {
                let mut image = base_all.clone();
                for k in 0..n {
                    let sector = &data[k * 512..][..512];
                    if k == torn {
                        tear(&mut image, lba + k as u64, sector, rng.below(512) as usize);
                    } else if rng.below(2) == 0 {
                        put(&mut image, lba + k as u64, sector);
                    }
                }
                emit(Some(image));
            } else {
                for k in 0..n {
                    if k == torn {
                        let _ = rng.below(512);
                    } else {
                        let _ = rng.below(2);
                    }
                }
                emit(None);
            }
        }
    }
    if pending.len() > 1 {
        let sectors: usize = pending.iter().map(|op| op.1.len() / 512).sum();
        for seed in 0..n_seeds {
            let keep = 1 + rng.below(3);
            let torn = rng.below(sectors as u64) as usize;
            if dry_run {
                let mut at = 0;
                for (_, data) in pending {
                    for _ in 0..data.len() / 512 {
                        if at == torn && seed % 2 == 0 {
                            let _ = rng.below(512);
                        } else {
                            let _ = rng.below(4);
                        }
                        at += 1;
                    }
                }
                emit(None);
            } else {
                let mut image = durable.to_vec();
                let mut at = 0;
                for (lba, data) in pending {
                    for k in 0..data.len() / 512 {
                        let sector = &data[k * 512..][..512];
                        if at == torn && seed % 2 == 0 {
                            tear(&mut image, lba + k as u64, sector, rng.below(512) as usize);
                        } else if rng.below(4) < keep {
                            put(&mut image, lba + k as u64, sector);
                        }
                        at += 1;
                    }
                }
                emit(Some(image));
            }
        }
        if matches!(log_cut, Some(Op::Flush)) {
            for skip in 0..pending.len() {
                if dry_run {
                    emit(None);
                    emit(None);
                } else {
                    let mut image = durable.to_vec();
                    for (k, op) in pending.iter().enumerate() {
                        if k != skip {
                            apply(&mut image, op);
                        }
                    }
                    emit(Some(image));
                    let mut image = durable.to_vec();
                    apply(&mut image, &pending[skip]);
                    emit(Some(image));
                }
            }
        }
    }
    images
}

/// For every point `cut` in the log (the first `cut` operations were issued
/// and operation `cut` was in flight), build the images a power cut there
/// could leave and pass each to `check(cut, image)`. Returns how many.
///   - nothing since the last flush reached the medium
///   - everything issued did, and the write in flight not at all
///   - everything issued did, and the write in flight partly: some of its
///     sectors, in order or not, one of them torn
///   - a random subset of all unflushed sectors did, one of them torn
///   - when the operation in flight is a flush: all unflushed writes but
///     one, and only one of them, for each of them in turn
pub fn sweep(base: &[u8], log: &[Op], mut check: impl FnMut(usize, Vec<u8>)) -> usize {
    let mut durable = base.to_vec();
    let mut pending: Vec<(u64, &[u8])> = Vec::new();
    let mut rng = Rng(0x9e3779b97f4a7c15);
    let mut images = 0;
    for cut in 0..=log.len() {
        images += emit_cut(&durable, &pending, log.get(cut), cut, &mut rng, false, &mut check);
        match log.get(cut) {
            Some(Op::Write { lba, data }) => pending.push((*lba, data)),
            Some(Op::Flush) => {
                for op in pending.drain(..) {
                    apply(&mut durable, &op);
                }
            }
            None => {}
        }
    }
    images
}

/// Parallel form of `sweep`, sharding `0..=log.len()` across host threads while
/// emitting the exact same `(cut, image)` set and RNG sequence as `sweep`.
pub fn sweep_par(base: &[u8], log: &[Op], check: impl Fn(usize, Vec<u8>) + Sync) -> usize {
    let total_cuts = log.len() + 1;
    let workers = std::thread::available_parallelism().map_or(4, |n| n.get()).min(16).min(total_cuts).max(1);
    if workers <= 1 || total_cuts < 8 {
        return sweep(base, log, |c, img| check(c, img));
    }
    let chunk = (total_cuts + workers - 1) / workers;
    let mut slices: Vec<(usize, usize, Vec<u8>, Vec<(u64, &[u8])>, u64)> = Vec::with_capacity(workers);
    let mut durable = base.to_vec();
    let mut pending: Vec<(u64, &[u8])> = Vec::new();
    let mut rng = Rng(0x9e3779b97f4a7c15);
    for cut in 0..=log.len() {
        if cut % chunk == 0 {
            let end = (cut + chunk).min(total_cuts);
            slices.push((cut, end, durable.clone(), pending.clone(), rng.0));
        }
        emit_cut(&durable, &pending, log.get(cut), cut, &mut rng, true, |_, _| {});
        match log.get(cut) {
            Some(Op::Write { lba, data }) => pending.push((*lba, data)),
            Some(Op::Flush) => {
                for op in pending.drain(..) {
                    apply(&mut durable, &op);
                }
            }
            None => {}
        }
    }
    let check_ref = &check;
    std::thread::scope(|s| {
        let handles: Vec<_> = slices
            .into_iter()
            .map(|(start, end, mut d, mut p, r0)| {
                s.spawn(move || {
                    let mut r = Rng(r0);
                    let mut count = 0;
                    for cut in start..end {
                        count += emit_cut(&d, &p, log.get(cut), cut, &mut r, false, |c, img| check_ref(c, img));
                        match log.get(cut) {
                            Some(Op::Write { lba, data }) => p.push((*lba, data)),
                            Some(Op::Flush) => {
                                for op in p.drain(..) {
                                    apply(&mut d, &op);
                                }
                            }
                            None => {}
                        }
                    }
                    count
                })
            })
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).sum()
    })
}
