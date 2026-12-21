//! Read optional presentation data only on inspection, never during search.
//! Metadata is descriptive. The installer independently verifies its bytes.
use super::*;
use serde_json::json;

pub struct Shot {
    pub w: usize,
    pub h: usize,
    pub pixels: Vec<u32>,
}
pub struct Details {
    pub repo: String,
    pub license: String,
    pub commit: String,
    pub release: Option<ReleaseAsset>,
    pub notes: String,
    pub manifest: Option<String>,
    pub screenshots: Vec<Shot>,
}

fn api(repo: &str, path: &str) -> Result<json::Val, String> {
    let res = http_get_follow(
        &format!("https://api.github.com/repos/{repo}{path}"),
        &[("User-Agent", "VioletOS")],
    )?;
    match res.status {
        200 => json::parse(&res.body),
        403 | 429 => Err("GitHub rate limit reached. Try later".into()),
        _ => Err(format!("GitHub returned HTTP {}", res.status)),
    }
}

fn photo(bytes: Vec<u8>) -> Option<Shot> {
    let mut d = jpeg_decoder::Decoder::new(bytes.as_slice());
    d.read_info().ok()?;
    let info = d.info()?;
    if u32::from(info.width) * u32::from(info.height) > 4_000_000
        || info.pixel_format != jpeg_decoder::PixelFormat::RGB24
    {
        return None;
    }
    let (w, h) = d.scale(260, 520).ok()?;
    let w = w as usize;
    let h = h as usize;
    let rgb = d.decode().ok()?;
    let pixels = rgb
        .chunks_exact(3)
        .map(|p| violet::rgb(p[0], p[1], p[2]))
        .collect::<Vec<_>>();
    (pixels.len() == w * h && w * h > 0).then_some(Shot { w, h, pixels })
}

fn read(repo: &str, pkg: &str, installed: Option<String>) -> Result<Details, String> {
    let meta = api(repo, "")?;
    if !meta
        .get("full_name")
        .and_then(json::Val::as_str)
        .is_some_and(|s| s.eq_ignore_ascii_case(repo))
    {
        return Err("Repository identity changed".into());
    }
    let license = meta
        .get("license")
        .and_then(|v| v.get("spdx_id"))
        .and_then(json::Val::as_str)
        .filter(|s| *s != "NOASSERTION")
        .unwrap_or("Not specified")
        .to_owned();
    let releases = api(repo, "/releases?per_page=8")?;
    let mut release = None;
    let mut notes = String::new();
    for r in releases.as_arr().ok_or("Invalid release list")? {
        if r.get("draft") == Some(&json::Val::Bool(true)) {
            continue;
        }
        if let Some(a) = pick_asset_in_release(r, pkg, TargetArch::current())? {
            notes = r
                .get("body")
                .and_then(json::Val::as_str)
                .unwrap_or_default()
                .chars()
                .take(1000)
                .collect();
            release = Some(a);
            break;
        }
    }
    // Remixes start at the installed commit when known, even when there is
    // a newer release. Never silently swap in the moving branch tip.
    let commit = if let Some(pin) = installed.filter(|s| versions::is_commit(s)) {
        pin
    } else if let Some(tag) = release.as_ref().and_then(|a| a.tag.as_deref()) {
        versions::resolve_ref(repo, "tags", tag)?
    } else {
        versions::resolve_ref(
            repo,
            "heads",
            meta.get("default_branch")
                .and_then(json::Val::as_str)
                .ok_or("No default branch")?,
        )?
    };
    let root = format!("https://raw.githubusercontent.com/{repo}/{commit}");
    let manifest = versions::read_bounded(&format!("{root}/manifest.txt"), 2048)
        .ok()
        .flatten()
        .and_then(|b| String::from_utf8(b).ok());
    let mut screenshots = Vec::new();
    for path in ["screenshot.jpg", "screenshots/1.jpg", "screenshots/2.jpg"] {
        if let Ok(Some(data)) = versions::read_bounded(&format!("{root}/{path}"), 900_000) {
            if let Some(shot) = photo(data) {
                screenshots.push(shot);
            }
        }
        if screenshots.len() == 2 {
            break;
        }
    }
    Ok(Details {
        repo: repo.to_owned(),
        license,
        commit,
        release,
        notes,
        manifest,
        screenshots,
    })
}

pub fn spawn(tx: Sender<WorkerMsg>, key: String, repo: String, pkg: String, pin: Option<String>) {
    std::thread::spawn(move || {
        let result = read(&repo, &pkg, pin);
        let _ = tx.send(WorkerMsg::Detail { key, result });
    });
}

impl Details {
    pub fn handoff(&self, id: &str, title: &str, fork: bool) -> bool {
        let path = "/tmp/.store-copy";
        let job = json!({"repo":self.repo, "commit":self.commit,"title":title,"original":id,
            "license":self.license,"fork":fork});
        if fs::write(path, job.to_string()).is_err() {
            return false;
        }
        if violet::faceplate::request_open("agent").is_ok() {
            return true;
        }
        let _ = fs::remove_file(path);
        false
    }
}
