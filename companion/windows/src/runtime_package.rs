//! Verify installable Violet Python runtimes before sending them to a handset.
use crate::Result;
use flate2::read::GzDecoder;
use std::{collections::HashSet, fs, io::Read, path::PathBuf};

const MAX_PACKAGE: usize = 8 << 20;
const MAX_ARCHIVE: usize = 64 << 20;

fn hexadecimal(field: &[u8]) -> Result<usize> {
    Ok(usize::from_str_radix(std::str::from_utf8(field)?, 16)?)
}

fn aligned(end: usize) -> usize {
    (end + 3) & !3
}

pub fn validate(data: &[u8], arch: &str) -> Result<()> {
    if data.len() <= 8 || data.len() > MAX_PACKAGE || &data[..4] != b"VGZ1" {
        return Err("Expected a Violet Python VGZ1 package up to 8 MiB".into());
    }
    let packed = u32::from_le_bytes(data[4..8].try_into()?) as usize;
    if packed != data.len() - 8 {
        return Err("Python runtime package length mismatch".into());
    }
    let mut archive = Vec::new();
    GzDecoder::new(&data[8..])
        .take((MAX_ARCHIVE + 1) as u64)
        .read_to_end(&mut archive)?;
    if archive.len() > MAX_ARCHIVE {
        return Err("Python runtime archive exceeds 64 MiB".into());
    }
    let (class, machine) = match arch {
        "aarch64" => (2, 183u16),
        "aarch32" => (1, 40u16),
        _ => return Err("Phone did not report a supported Python runtime architecture".into()),
    };
    let mut at = 0;
    let mut names = HashSet::new();
    let mut files = HashSet::new();
    loop {
        let header = archive
            .get(at..at + 110)
            .ok_or("Truncated Python runtime CPIO header")?;
        if &header[..6] != b"070701" {
            return Err("Unsupported Python runtime CPIO format".into());
        }
        let mode = hexadecimal(&header[14..22])?;
        let size = hexadecimal(&header[54..62])?;
        let name_len = hexadecimal(&header[94..102])?;
        let name_start = at + 110;
        let name_end = name_start
            .checked_add(name_len)
            .ok_or("Invalid CPIO name length")?;
        let name_bytes = archive
            .get(name_start..name_end)
            .ok_or("Truncated CPIO name")?;
        let name = std::str::from_utf8(name_bytes.strip_suffix(&[0]).ok_or("Invalid CPIO name")?)?;
        let start = aligned(name_end);
        let end = start.checked_add(size).ok_or("Invalid CPIO file length")?;
        let content = archive.get(start..end).ok_or("Truncated CPIO file")?;
        at = aligned(end);
        if name == "TRAILER!!!" {
            if size != 0
                || archive
                    .get(at..)
                    .is_none_or(|tail| tail.iter().any(|b| *b != 0))
            {
                return Err("Invalid Python runtime archive trailer".into());
            }
            break;
        }
        let directory = mode & 0o170000 == 0o040000;
        let regular = mode & 0o170000 == 0o100000;
        let allowed = if directory {
            matches!(name, "bin" | "lib" | "lib/python3.12") || name.starts_with("lib/python3.12/")
        } else {
            regular
                && (matches!(name, "bin/python3" | "lib/python312.zip")
                    || name.starts_with("lib/python3.12/"))
        };
        if !allowed
            || name.split('/').any(|part| {
                part.is_empty() || matches!(part, "." | "..") || part.contains(['\\', '\0'])
            })
            || !names.insert(name)
        {
            return Err(format!("Unexpected or duplicate Python runtime entry: {name}").into());
        }
        if regular {
            files.insert(name);
        }
        if name == "bin/python3"
            && (content.len() < 20
                || &content[..4] != b"\x7fELF"
                || content[4] != class
                || content[5] != 1
                || u16::from_le_bytes(content[18..20].try_into()?) != machine
                || mode & 0o111 == 0)
        {
            return Err(
                "Python runtime binary architecture or executable mode does not match the phone"
                    .into(),
            );
        }
        if name == "lib/python3.12/violet-https-v1" && content != b"1\n" {
            return Err("Python runtime lacks the Violet HTTPS capability marker".into());
        }
    }
    for required in [
        "bin/python3",
        "lib/python3.12/violet-https-v1",
        "lib/python3.12/violet.py",
        "lib/python3.12/violet_font.bin",
        "lib/python3.12/os.py",
    ] {
        if !files.contains(required) {
            return Err(format!("Python runtime is missing {required}").into());
        }
    }
    Ok(())
}

/// Locate a prepared runtime for this handset. The optional explicit path supports
/// developer builds and 32-bit phones without downloading anything on demand.
pub fn load(arch: &str) -> Result<Vec<u8>> {
    if !matches!(arch, "aarch64" | "aarch32") {
        return Err("Phone does not identify its architecture".into());
    }
    let filename = format!("python-package-https-v1-{arch}.vgz");
    let executable = std::env::current_exe()?;
    let candidates = executable.ancestors().flat_map(|dir| {
        [
            dir.join("python-runtime").join(&filename),
            dir.join("build").join(&filename),
        ]
    });
    let path = std::env::var_os("VIOLET_WINDOWS_PYTHON_PACKAGE").map(PathBuf::from).or_else(|| candidates.into_iter().find(|p| p.is_file())).ok_or_else(|| format!("Missing {filename}. Run companion/windows/prepare_python_runtime.py for the official AArch64 guest, or set VIOLET_WINDOWS_PYTHON_PACKAGE to a trusted matching VGZ1 runtime."))?;
    let mut data = Vec::new();
    fs::File::open(path)?
        .take((MAX_PACKAGE + 1) as u64)
        .read_to_end(&mut data)?;
    validate(&data, arch)?;
    Ok(data)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_invalid_packages() {
        assert!(validate(b"not a package", "aarch64").is_err());
        assert!(validate(b"VGZ1\x00\x00\x00\x00invalid", "aarch64").is_err());
    }

    #[test]
    #[ignore = "requires the prepared official guest runtime"]
    fn prepared_runtime_matches_architecture() {
        let data = load("aarch64").unwrap();
        assert!(validate(&data, "aarch64").is_ok());
        assert!(validate(&data, "aarch32").is_err());
    }
}
