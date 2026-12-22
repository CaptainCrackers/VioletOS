//! Background decoding of the embedded guest's latest framebuffer.
use eframe::egui;
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    thread::JoinHandle,
    time::Duration,
};
const WIDTH: usize = 720;
const HEIGHT: usize = 1600;
const FRAME: usize = WIDTH * HEIGHT * 3;
const HEADER: u64 = 16;

fn snapshot(
    reader: &mut (impl Read + Seek),
    previous: u64,
    pixels: &mut [u8],
) -> std::io::Result<Option<u64>> {
    let mut header = [0; 16];
    reader.seek(SeekFrom::Start(0))?;
    reader.read_exact(&mut header)?;
    let sequence = u64::from_le_bytes(header[..8].try_into().unwrap());
    let slot = u64::from_le_bytes(header[8..].try_into().unwrap());
    if sequence == 0 || sequence == previous || slot != sequence & 1 {
        return Ok(None);
    }
    reader.seek(SeekFrom::Start(HEADER + slot * FRAME as u64))?;
    reader.read_exact(pixels)?;
    let mut after = [0; 16];
    reader.seek(SeekFrom::Start(0))?;
    reader.read_exact(&mut after)?;
    // A writer can publish another frame during our copy. Drop that snapshot
    // rather than displaying a mixed frame or blocking input.
    Ok((header == after).then_some(sequence))
}

pub(super) struct FrameReader {
    latest: Arc<Mutex<Option<egui::ColorImage>>>,
    visible: Arc<AtomicBool>,
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}
impl FrameReader {
    pub(super) fn start(directory: PathBuf, ctx: egui::Context) -> Self {
        let latest = Arc::new(Mutex::new(None));
        let visible = Arc::new(AtomicBool::new(true));
        let stop = Arc::new(AtomicBool::new(false));
        let destination = latest.clone();
        let enabled = visible.clone();
        let cancelled = stop.clone();
        let thread = std::thread::spawn(move || {
            let mut file = None;
            let mut pixels = vec![0; FRAME];
            let mut sequence = 0;
            let mut modified = None;
            while !cancelled.load(Ordering::Relaxed) {
                if !enabled.load(Ordering::Relaxed) {
                    std::thread::sleep(Duration::from_millis(80));
                    continue;
                }
                if file.is_none() {
                    file = File::open(directory.join("frame.raw")).ok();
                    if file.is_some() {
                        let _ = std::fs::write(directory.join("frame-reader-v2"), b"1");
                    }
                }
                let frame = if let Some(reader) = file.as_mut() {
                    match snapshot(reader, sequence, &mut pixels) {
                        Ok(Some(next)) => {
                            sequence = next;
                            Some(egui::ColorImage::from_rgb([WIDTH, HEIGHT], &pixels))
                        }
                        _ => None,
                    }
                } else {
                    // Compatibility with older standalone launchers.
                    let path = directory.join("frame.png");
                    let time = std::fs::metadata(&path)
                        .and_then(|meta| meta.modified())
                        .ok();
                    if time.is_some() && time != modified {
                        image::open(&path).ok().map(|image| {
                            modified = time;
                            let rgba = image.into_rgba8();
                            egui::ColorImage::from_rgba_unmultiplied(
                                [rgba.width() as usize, rgba.height() as usize],
                                rgba.as_raw(),
                            )
                        })
                    } else {
                        None
                    }
                };
                if let Some(frame) = frame {
                    if let Ok(mut slot) = destination.lock() {
                        *slot = Some(frame);
                    }
                    ctx.request_repaint();
                }
                std::thread::sleep(Duration::from_millis(12));
            }
        });
        Self {
            latest,
            visible,
            stop,
            thread: Some(thread),
        }
    }
    pub(super) fn take(&self) -> Option<egui::ColorImage> {
        self.latest.lock().ok()?.take()
    }
    pub(super) fn visible(&self, visible: bool) {
        self.visible.store(visible, Ordering::Relaxed);
    }
}
impl Drop for FrameReader {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reads_only_new_committed_frame() {
        let mut data = vec![0u8; HEADER as usize + 2 * FRAME];
        data[..8].copy_from_slice(&1u64.to_le_bytes());
        data[8..16].copy_from_slice(&1u64.to_le_bytes());
        data[HEADER as usize + FRAME..].fill(42);
        let mut cursor = std::io::Cursor::new(data);
        let mut pixels = vec![0u8; FRAME];
        assert_eq!(snapshot(&mut cursor, 0, &mut pixels).unwrap(), Some(1));
        assert!(pixels.iter().all(|value| *value == 42));
        assert_eq!(snapshot(&mut cursor, 1, &mut pixels).unwrap(), None);
        // A partially written generation/slot header cannot be displayed.
        cursor.get_mut()[..8].copy_from_slice(&2u64.to_le_bytes());
        assert_eq!(snapshot(&mut cursor, 1, &mut pixels).unwrap(), None);
    }
}
