//! Privileged client process for the system-wide Violet VPN packet device.
use std::{
    fs::{File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use wireguard_violet::{config::Config, engine::{Engine, PacketPort}};

const DEFAULT_CONFIG: &str = "/data/wireguard.conf";
const DEVICE: &str = "/dev/violet/vpn";

#[cfg(feature = "ui")]
#[path = "wireguard/ui.rs"]
mod ui;

struct Device(File);

impl Device {
    fn open(config: &Config) -> io::Result<Self> {
        config.policy().validate_device()?;
        let mut file = OpenOptions::new().read(true).write(true)
            .custom_flags(libc::O_NONBLOCK).open(DEVICE)?;
        let header = config.policy().device_header();
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match file.write(&header) {
                Ok(n) if n == header.len() => return Ok(Self(file)),
                Ok(_) => return Err(io::Error::new(io::ErrorKind::WriteZero, "short VPN device configuration write")),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(20));
                }
                Err(e) => return Err(e),
            }
        }
    }
}

impl PacketPort for Device {
    fn receive(&mut self, bytes: &mut [u8]) -> io::Result<usize> { self.0.read(bytes) }
    fn send(&mut self, bytes: &[u8]) -> io::Result<usize> { self.0.write(bytes) }
}

fn load_profile(path: &Path) -> io::Result<Config> {
    // The runtime authorizes this application's private data directory. The
    // caller supplying --config is responsible for equivalent protection.
    let config = Config::read(File::open(path)?)?;
    config.policy().validate_device()?;
    Ok(config)
}

fn start_engine(path: &Path) -> io::Result<Engine<Device>> {
    let config = load_profile(path)?;
    let port = Device::open(&config)?;
    let engine = Engine::new(config, port)?;
    println!("wireguard: route locked; awaiting authenticated peer");
    Ok(engine)
}

fn run() -> io::Result<()> {
    let mut args = std::env::args_os().skip(1);
    let mut path = PathBuf::from(DEFAULT_CONFIG);
    let mut daemon = false;
    let mut custom = false;
    while let Some(arg) = args.next() {
        if arg == "--daemon" && !daemon {
            daemon = true;
        } else if arg == "--config" && !custom {
            path = args.next().map(PathBuf::from).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "--config requires an owner-protected file"))?;
            custom = true;
        } else {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "usage: wireguard [--daemon [--config path]]"));
        }
    }
    if daemon { return start_engine(&path)?.run(); }
    if custom { return Err(io::Error::new(io::ErrorKind::InvalidInput, "--config is for explicit daemon mode")); }
    #[cfg(feature = "ui")]
    return ui::run();
    #[cfg(not(feature = "ui"))]
    Err(io::Error::new(io::ErrorKind::Unsupported, "this build requires explicit --daemon"))
}

fn main() {
    if let Err(error) = run() {
        // Error values contain no key material. Device close preserves the
        // route lock until the owner issues a separate privileged stop.
        eprintln!("wireguard: {error}");
        std::process::exit(1);
    }
}
