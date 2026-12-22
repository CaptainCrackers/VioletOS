//! Public VioletOS GitHub catalog. Downloads are staged for explicit handset
//! installation, never executed on Windows and never built from host scripts.
use super::{card, palette};
use eframe::egui::{self, RichText};
use serde_json::{json, Value};
use std::{
    path::{Path, PathBuf},
    process::Command,
    sync::mpsc,
};
use violet_windows_companion::{install, secure, Result};

const SEARCH: &str = "https://api.github.com/search/repositories?q=topic:violetos&sort=stars&order=desc&per_page=100";
const MAX_APP: u64 = 8 * 1024 * 1024;
const MAX_JSON: u64 = 4 * 1024 * 1024;

#[derive(Clone, Debug)]
struct Repository {
    name: String,
    description: String,
    stars: u64,
}
#[derive(Clone, Debug)]
struct Asset {
    name: String,
    url: String,
    size: u64,
    digest: String,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Arch {
    Arm64,
    Arm32,
}
impl Arch {
    fn label(self) -> &'static str {
        match self {
            Self::Arm64 => "ARM64",
            Self::Arm32 => "ARM32",
        }
    }
    fn protocol(self) -> &'static str {
        match self {
            Self::Arm64 => "aarch64",
            Self::Arm32 => "aarch32",
        }
    }
}
#[derive(Debug)]
pub(super) struct Prepared {
    pub name: String,
    pub title: String,
    pub path: PathBuf,
}

fn repo_name(value: &str) -> bool {
    let Some((owner, name)) = value.split_once('/') else {
        return false;
    };
    [owner, name].iter().all(|part| {
        !part.is_empty()
            && *part != "."
            && *part != ".."
            && part.len() <= 100
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    })
}
fn catalog(bytes: &[u8]) -> Result<Vec<Repository>> {
    let doc: Value = serde_json::from_slice(bytes)?;
    let items = doc["items"].as_array().ok_or("Invalid community catalog")?;
    let mut repos = Vec::new();
    for item in items.iter().take(100) {
        let Some(name) = item["full_name"].as_str().filter(|name| repo_name(name)) else {
            continue;
        };
        if item["private"] == true
            || item["archived"] == true
            || !item["topics"]
                .as_array()
                .is_some_and(|topics| topics.iter().any(|topic| topic == "violetos"))
        {
            continue;
        }
        repos.push(Repository {
            name: name.into(),
            description: item["description"]
                .as_str()
                .unwrap_or("")
                .chars()
                .take(300)
                .collect(),
            stars: item["stargazers_count"].as_u64().unwrap_or(0),
        });
    }
    Ok(repos)
}

fn asset(repo: &str, tag: &str, value: &Value) -> Option<Asset> {
    let name = value["name"].as_str()?;
    let digest = value["digest"].as_str()?.strip_prefix("sha256:")?;
    let size = value["size"].as_u64()?;
    let url = value["browser_download_url"].as_str()?;
    let parsed = url::Url::parse(url).ok()?;
    if parsed.scheme() != "https"
        || parsed.host_str() != Some("github.com")
        || parsed.port().is_some()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
    {
        return None;
    }
    let mut expected =
        url::Url::parse(&format!("https://github.com/{repo}/releases/download/")).ok()?;
    expected
        .path_segments_mut()
        .ok()?
        .pop_if_empty()
        .push(tag)
        .push(name);
    if parsed != expected
        || digest.len() != 64
        || !digest.bytes().all(|b| b.is_ascii_hexdigit())
        || !(1..=MAX_APP).contains(&size)
    {
        return None;
    }
    Some(Asset {
        name: name.into(),
        url: url.into(),
        size,
        digest: digest.to_ascii_lowercase(),
    })
}
fn choose_release(repo: &str, bytes: &[u8], arch: Arch) -> Result<(Asset, Option<Asset>)> {
    let releases: Vec<Value> = serde_json::from_slice(bytes)?;
    for release in releases.iter().take(20) {
        if release["draft"] == true || release["prerelease"] == true {
            continue;
        }
        let Some(tag) = release["tag_name"].as_str() else {
            continue;
        };
        let Some(assets) = release["assets"].as_array() else {
            continue;
        };
        let assets: Vec<_> = assets
            .iter()
            .filter_map(|value| asset(repo, tag, value))
            .collect();
        let mut candidates = Vec::new();
        for asset in &assets {
            let lower = asset.name.to_ascii_lowercase();
            let arm64 = lower.contains("aarch64") || lower.contains("arm64");
            let arm32 = ["aarch32", "arm32", "armv7", "armhf"]
                .iter()
                .any(|part| lower.contains(part));
            if lower.contains("x86")
                || lower.contains("amd64")
                || (arch == Arch::Arm64 && arm32 && !arm64)
                || (arch == Arch::Arm32 && arm64 && !arm32)
            {
                continue;
            }
            let score = if lower.ends_with(".vbdl") {
                30
            } else if lower.ends_with(".elf") {
                25
            } else if lower == "main.py" {
                12
            } else if lower.ends_with(".py") {
                8
            } else {
                continue;
            };
            let score = score
                + if (arch == Arch::Arm64 && arm64) || (arch == Arch::Arm32 && arm32) {
                    10
                } else {
                    0
                };
            candidates.push((score, asset.clone()));
        }
        if let Some((_, chosen)) = candidates.into_iter().max_by_key(|(score, _)| *score) {
            let manifest = assets
                .into_iter()
                .find(|asset| asset.name == "manifest.txt" && asset.size <= 16 * 1024);
            return Ok((chosen, manifest));
        }
    }
    Err("No compatible stable release with a verified .vbdl, .elf or Python asset was found. Browse the repository for source or other builds.".into())
}

fn curl(url: &str, max: u64, redirect: bool) -> Result<Vec<u8>> {
    let mut command = Command::new(if cfg!(windows) { "curl.exe" } else { "curl" });
    command.args([
        "--disable",
        "--fail",
        "--silent",
        "--show-error",
        "--proto",
        "=https",
        "--proto-redir",
        "=https",
        "--max-time",
        "45",
        "--max-filesize",
        &max.to_string(),
        "--user-agent",
        "Violet-Windows-Companion",
        "--header",
        "Accept: application/vnd.github+json",
    ]);
    if redirect {
        command.args(["--location", "--max-redirs", "3"]);
    }
    command.arg(url);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000);
    }
    let output = command.output()?;
    if !output.status.success() {
        return Err("GitHub request failed or was rate-limited. Try refreshing later.".into());
    }
    if output.stdout.len() as u64 > max {
        return Err("GitHub response exceeded the size limit.".into());
    }
    Ok(output.stdout)
}
fn download(asset: &Asset) -> Result<Vec<u8>> {
    let bytes = curl(&asset.url, asset.size, true)?;
    if bytes.len() as u64 != asset.size || secure::hex(&secure::sha256(&[&bytes])) != asset.digest {
        return Err("Release asset failed its published SHA-256 or size check.".into());
    }
    Ok(bytes)
}
fn app_identity(repo: &str) -> (String, String) {
    let digest = secure::hex(&secure::sha256(&[repo.to_ascii_lowercase().as_bytes()]));
    let name = format!("com{}", &digest[..9]);
    let leaf = repo.split('/').next_back().unwrap_or(repo);
    let text = leaf
        .strip_prefix("violetos-")
        .or_else(|| leaf.strip_prefix("violet-"))
        .unwrap_or(leaf)
        .replace(['-', '_'], " ");
    let title = text.chars().take(23).collect();
    (name, title)
}
fn prepare(root: &Path, repo: &Repository, arch: Arch) -> Result<Prepared> {
    if !repo_name(&repo.name) {
        return Err("Invalid repository identity".into());
    }
    let metadata = curl(
        &format!("https://api.github.com/repos/{}", repo.name),
        MAX_JSON,
        false,
    )?;
    let metadata: Value = serde_json::from_slice(&metadata)?;
    if metadata["full_name"] != repo.name
        || metadata["private"] == true
        || metadata["archived"] == true
        || !metadata["topics"]
            .as_array()
            .is_some_and(|topics| topics.iter().any(|topic| topic == "violetos"))
    {
        return Err("Repository is no longer a public VioletOS catalog entry.".into());
    }
    let releases = curl(
        &format!(
            "https://api.github.com/repos/{}/releases?per_page=20",
            repo.name
        ),
        MAX_JSON,
        false,
    )?;
    let (asset, manifest) = choose_release(&repo.name, &releases, arch)?;
    let data = download(&asset)?;
    let (name, title) = app_identity(&repo.name);
    let directory = root
        .join("community-apps")
        .join(&name)
        .join(secure::hex(&secure::random::<8>()));
    std::fs::create_dir_all(&directory)?;
    let path = directory.join("app.pkg");
    if asset.name.to_ascii_lowercase().ends_with(".py") {
        let source = directory.join("source");
        std::fs::create_dir(&source)?;
        std::fs::write(source.join("main.py"), data)?;
        if let Some(manifest) = manifest {
            std::fs::write(source.join("manifest.txt"), download(&manifest)?)?;
        }
        let exe = std::env::current_exe()?;
        let builder = exe
            .ancestors()
            .map(|dir| dir.join("build_python.py"))
            .find(|path| path.is_file())
            .ok_or("Python packager missing")?;
        let host = builder
            .parent()
            .ok_or("Invalid Python packager directory")?
            .join("target/host-runtime/Scripts/python.exe");
        let mut command = Command::new(if host.is_file() {
            host
        } else {
            PathBuf::from("python")
        });
        command
            .arg("-B")
            .arg(builder)
            .arg(source)
            .arg(&path)
            .arg("--bundle");
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x08000000);
        }
        if !command.output()?.status.success() {
            return Err("Could not package the verified Python source.".into());
        }
    } else {
        std::fs::write(&path, data)?;
    }
    let package = std::fs::read(&path)?;
    install::validate_app(
        &name,
        &title,
        &package,
        &json!({"arch":arch.protocol(),"python":true,"python_https":true}),
    )?;
    Ok(Prepared { name, title, path })
}

enum Update {
    Catalog(Result<Vec<Repository>>),
    Prepared(Result<Prepared>),
}
pub(super) struct CommunityPage {
    repositories: Vec<Repository>,
    query: String,
    arch: Arch,
    busy: bool,
    status: String,
    tx: mpsc::Sender<Update>,
    rx: mpsc::Receiver<Update>,
    prepared: Option<Prepared>,
}
impl CommunityPage {
    pub(super) fn new() -> Self {
        let (tx, rx) = mpsc::channel();
        Self {
            repositories: Vec::new(),
            query: String::new(),
            arch: Arch::Arm64,
            busy: false,
            status: "".into(),
            tx,
            rx,
            prepared: None,
        }
    }
    pub(super) fn show(&mut self, ui: &mut egui::Ui, root: &Path) -> Option<Prepared> {
        while let Ok(update) = self.rx.try_recv() {
            self.busy = false;
            match update {
                Update::Catalog(Ok(repos)) => {
                    self.status = format!("{} public repositories", repos.len());
                    self.repositories = repos;
                }
                Update::Prepared(Ok(prepared)) => {
                    self.status = "Verified package ready to install on your phone.".into();
                    self.prepared = Some(prepared);
                }
                Update::Catalog(Err(error)) | Update::Prepared(Err(error)) => {
                    self.status = error.to_string()
                }
            }
        }
        ui.heading("Community apps");
        ui.label(RichText::new("Discover public projects tagged violetos. Download a published release for your phone.").color(palette(ui).muted));
        let refresh = ui
            .add_enabled(!self.busy, egui::Button::new("Refresh catalog"))
            .clicked();
        if refresh || (!self.busy && self.status.is_empty()) {
            self.busy = true;
            self.status = "Searching GitHub…".into();
            let tx = self.tx.clone();
            std::thread::spawn(move || {
                let result = curl(SEARCH, MAX_JSON, false).and_then(|bytes| catalog(&bytes));
                let _ = tx.send(Update::Catalog(result));
            });
        }
        ui.horizontal_wrapped(|ui| {
            ui.add(
                egui::TextEdit::singleline(&mut self.query)
                    .hint_text("Search apps")
                    .desired_width(ui.available_width().min(200.0)),
            );
            egui::ComboBox::from_id_salt("community-arch")
                .selected_text(self.arch.label())
                .show_ui(ui, |ui| {
                    for arch in [Arch::Arm64, Arch::Arm32] {
                        ui.selectable_value(&mut self.arch, arch, arch.label());
                    }
                });
        });
        if self.busy {
            ui.spinner();
            ui.ctx()
                .request_repaint_after(std::time::Duration::from_millis(100));
        }
        if !self.status.is_empty() {
            ui.label(RichText::new(&self.status).color(palette(ui).muted));
        }
        let mut prepared = None;
        if let Some(app) = &self.prepared {
            let selected = card(ui)
                .show(ui, |ui| {
                    ui.label(RichText::new(&app.title).strong());
                    ui.label(
                        "Review and install this package on your paired phone from Your apps.",
                    );
                    ui.button("Use package").clicked()
                })
                .inner;
            if selected {
                prepared = self.prepared.take();
            }
        }
        let query = self.query.to_lowercase();
        let mut selection = None;
        for repo in self.repositories.iter().filter(|repo| {
            query.is_empty()
                || repo.name.to_lowercase().contains(&query)
                || repo.description.to_lowercase().contains(&query)
        }) {
            card(ui).show(ui, |ui| {
                ui.label(RichText::new(&repo.name).strong().size(16.0));
                ui.label(&repo.description);
                ui.horizontal_wrapped(|ui| {
                    ui.label(
                        RichText::new(format!("{} stars", repo.stars))
                            .small()
                            .color(palette(ui).muted),
                    );
                    ui.hyperlink_to("Repository", format!("https://github.com/{}", repo.name));
                    if ui
                        .add_enabled(!self.busy, egui::Button::new("Get release"))
                        .clicked()
                    {
                        selection = Some(repo.clone());
                    }
                });
            });
        }
        if let Some(repo) = selection {
            self.busy = true;
            self.status = format!("Checking releases for {}…", repo.name);
            let root = root.to_owned();
            let arch = self.arch;
            let tx = self.tx.clone();
            std::thread::spawn(move || {
                let _ = tx.send(Update::Prepared(prepare(&root, &repo, arch)));
            });
        }
        prepared
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    #[ignore = "downloads an actual public VioletOS release"]
    fn real_community_python_release() {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("target/community-acceptance");
        let repos = catalog(&curl(SEARCH, MAX_JSON, false).unwrap()).unwrap();
        assert!(!repos.is_empty());
        let repo = repos
            .iter()
            .find(|repo| {
                repo.name
                    .eq_ignore_ascii_case("Leanderlorenzo/violetos-pebbles")
            })
            .unwrap();
        let prepared = prepare(&root, repo, Arch::Arm64).unwrap();
        println!(
            "Prepared {} {} {}",
            prepared.name,
            prepared.title,
            prepared.path.display()
        );
    }
    #[test]
    fn catalog_rejects_untrusted_repository_identity() {
        let data = json!({"items":[{"full_name":"owner/violet-app","topics":["violetos"]},{"full_name":"owner/../bad","topics":["violetos"]},{"full_name":"owner/not-tagged","topics":[]} ]});
        let repos = catalog(&serde_json::to_vec(&data).unwrap()).unwrap();
        assert_eq!(repos.len(), 1);
        assert_eq!(repos[0].name, "owner/violet-app");
    }
    #[test]
    fn select_verified_matching_asset_only() {
        let release_asset = |name: &str, url: String| json!({"name":name,"browser_download_url":url,"size":42,"digest":format!("sha256:{}", "a".repeat(64))});
        let good = |name: &str| {
            release_asset(
                name,
                format!("https://github.com/owner/app/releases/download/v1/{name}"),
            )
        };
        let releases = json!([{"tag_name":"v1","assets":[good("arm32.elf"),good("arm64.elf"),release_asset("wrong.vbdl","https://example.com/evil".into())]}]);
        assert_eq!(
            choose_release(
                "owner/app",
                &serde_json::to_vec(&releases).unwrap(),
                Arch::Arm64
            )
            .unwrap()
            .0
            .name,
            "arm64.elf"
        );
        assert_eq!(
            choose_release(
                "owner/app",
                &serde_json::to_vec(&releases).unwrap(),
                Arch::Arm32
            )
            .unwrap()
            .0
            .name,
            "arm32.elf"
        );
    }
}
