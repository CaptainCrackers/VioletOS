//! Explicit conversation requests for local Python app builds.
use crate::{secure, service, Result};
use std::{
    path::{Path, PathBuf},
    process::Command,
    sync::{atomic::AtomicBool, Arc},
    time::Duration,
};

pub(crate) struct BuiltApp {
    pub name: String,
    pub title: String,
    pub package: Vec<u8>,
}

#[derive(Clone, Debug)]
pub struct BuildArtifact {
    pub id: String,
    pub name: String,
    pub title: String,
    pub path: PathBuf,
    pub source: String,
}

fn build_identity(root: &Path, scope: &str, id: &str) -> (String, PathBuf) {
    let digest = secure::hex(&secure::sha256(&[scope.as_bytes(), id.as_bytes()]));
    (
        format!("app{}", &digest[..9]),
        root.join("generated-apps").join(&digest),
    )
}

pub(crate) fn artifact(
    root: &Path,
    scope: &str,
    id: &str,
    description: &str,
) -> Result<BuildArtifact> {
    let (name, directory) = build_identity(root, scope, id);
    let path = directory.join("app.vbdl");
    let size = std::fs::metadata(&path)?.len();
    if size == 0 || size > 8 << 20 {
        return Err("Generated package or source exceeds its size limit".into());
    }
    let title = app_title(description);
    let package = std::fs::read(&path)?;
    crate::install::validate_app(
        &name,
        &title,
        &package,
        &serde_json::json!({"arch":"aarch64","python":true,"python_https":true}),
    )?;
    let metadata = crate::bundle::parse_metadata(&package)?;
    let entrypoint = metadata
        .files
        .iter()
        .find(|entry| entry.path == metadata.entrypoint)
        .ok_or("Generated bundle entrypoint missing")?;
    if entrypoint.len > (128 << 10) + 32 {
        return Err("Generated source exceeds its size limit".into());
    }
    let source = std::str::from_utf8(
        package
            .get(entrypoint.offset as usize..entrypoint.offset as usize + entrypoint.len as usize)
            .ok_or("Generated source is outside the bundle")?,
    )?
    .to_owned();
    Ok(BuildArtifact {
        id: id.into(),
        name,
        title,
        path,
        source,
    })
}

/// Recognize explicit build commands without routing ordinary chat into installation.
pub(crate) fn request(text: &str) -> Option<&str> {
    let text = text.trim();
    let text = if text.to_ascii_lowercase().starts_with("violet,") {
        text[7..].trim_start()
    } else {
        text
    };
    let text = if text.to_ascii_lowercase().starts_with("please ") {
        &text[7..]
    } else {
        text
    };
    let lower = text.to_ascii_lowercase();
    for prefix in [
        "build me an app",
        "build an app",
        "build a violet app",
        "create me an app",
        "create an app",
        "make me an app",
        "make an app",
        "build app:",
        "create app:",
    ] {
        if let Some(rest) = lower.strip_prefix(prefix) {
            if rest.is_empty() || rest.starts_with([' ', ':', ',', '.', '-']) {
                let description = text[prefix.len()..].trim_start_matches(|c: char| {
                    c.is_whitespace() || matches!(c, ':' | ',' | '.' | '-')
                });
                return Some(description);
            }
        }
    }
    // Only an explicit app object triggers installation. Adjectives before
    // the noun are allowed, but phrases about apps (guides, lists, ideas)
    // remain ordinary conversation. Require the noun before any separator.
    for verb in ["build ", "create ", "make "] {
        if let Some(rest) = lower.strip_prefix(verb) {
            let rest = rest.strip_prefix("me ").unwrap_or(rest);
            let article = rest.strip_prefix("a ").or_else(|| rest.strip_prefix("an "));
            if let Some(object) = article {
                let words: Vec<_> = object.split_whitespace().take(6).collect();
                let app_at = words
                    .iter()
                    .position(|word| word.trim_end_matches([':', ',', '.', '-']) == "app");
                if let Some(index) = app_at {
                    let qualifiers = &words[..index];
                    // A short app name/type is fine; a preposition or a request
                    // for an explanation/list is not an app object.
                    if !qualifiers.iter().any(|word| {
                        matches!(
                            *word,
                            "list"
                                | "guide"
                                | "plan"
                                | "summary"
                                | "review"
                                | "comparison"
                                | "description"
                                | "proposal"
                                | "tutorial"
                                | "article"
                                | "of"
                                | "to"
                                | "about"
                                | "for"
                                | "on"
                                | "how"
                                | "and"
                        )
                    }) {
                        return Some(text[verb.len()..].trim_start_matches("me "));
                    }
                }
            }
        }
    }
    None
}

fn app_title(description: &str) -> String {
    // The upstream app catalog stores a maximum of 23 bytes for its title.
    let first = description
        .split(['.', '\n'])
        .next()
        .unwrap_or(description)
        .trim();
    let clean = first
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>();
    let clean = clean
        .strip_prefix("a ")
        .or_else(|| clean.strip_prefix("an "))
        .or_else(|| clean.strip_prefix("that "))
        .unwrap_or(&clean)
        .trim();
    let mut title = String::new();
    for c in clean.chars() {
        if title.len() + c.len_utf8() > 23 {
            break;
        }
        title.push(c);
    }
    if title.len() < clean.len() {
        if let Some((words, _)) = title.rsplit_once(' ') {
            title = words.to_owned();
        }
    }
    if title.trim().is_empty() {
        "Generated app".to_owned()
    } else {
        title
    }
}
pub(crate) fn build(
    model: &str,
    description: &str,
    root: &Path,
    scope: &str,
    id: &str,
    stopped: Arc<AtomicBool>,
) -> Result<BuiltApp> {
    if description.is_empty() {
        return Err(
            "Describe what the app should do, for example: Build me an app that counts taps."
                .into(),
        );
    }
    let (name, directory) = build_identity(root, scope, id);
    let title = app_title(description);
    std::fs::create_dir_all(&directory)?;
    let package = directory.join("app.vbdl");
    let executable = std::env::current_exe()?;
    let script = executable
        .ancestors()
        .map(|dir| dir.join("generate_app.py"))
        .find(|path| path.is_file())
        .ok_or("Local app generator is missing from the installation.")?;
    let host = script
        .parent()
        .ok_or("Invalid app generator directory")?
        .join("target/host-runtime/Scripts/python.exe");
    let mut command = Command::new(if host.is_file() {
        host
    } else {
        "python".into()
    });
    command
        .arg("-B")
        .arg(script)
        .arg(&package)
        .arg("--model")
        .arg(model)
        .arg("--service");
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000);
    }
    let response = service::run_process(
        command,
        description.as_bytes(),
        stopped,
        Duration::from_secs(300),
    )?;
    let response: serde_json::Value = serde_json::from_str(&response)?;
    if response["ok"] != true {
        return Err(response["error"]
            .as_str()
            .unwrap_or("App generator returned an invalid result")
            .to_owned()
            .into());
    }
    let package = std::fs::read(package)?;
    if package.is_empty() || package.len() > 8 << 20 {
        return Err("Generated application package is invalid.".into());
    }
    Ok(BuiltApp {
        name,
        title,
        package,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn review_displays_packaged_code_and_rejects_corruption() {
        let root = std::env::temp_dir().join(format!(
            "violet-artifact-{}",
            secure::hex(&secure::random::<8>())
        ));
        let (_, directory) = build_identity(&root, "scope", "turn");
        std::fs::create_dir_all(directory.join("app.source")).unwrap();
        let code = b"#!/bin/python3\nimport violet\n";
        let mut package =
            crate::bundle::encode_with("main.py", "", &[("main.py", 0o755, code)], true).unwrap();
        let path = directory.join("app.vbdl");
        std::fs::write(&path, &package).unwrap();
        std::fs::write(directory.join("app.source/main.py"), "edited source").unwrap();
        let review = artifact(&root, "scope", "turn", "Counter").unwrap();
        assert_eq!(review.source.as_bytes(), code);
        let last = package.len() - 1;
        package[last] ^= 1;
        std::fs::write(path, &package).unwrap();
        assert!(artifact(&root, "scope", "turn", "Counter").is_err());
        std::fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn recognizes_explicit_commands_only() {
        assert_eq!(request("Build me an app: a stopwatch"), Some("a stopwatch"));
        assert_eq!(
            request("Create an app that counts taps"),
            Some("that counts taps")
        );
        assert_eq!(request("Build app: timer"), Some("timer"));
        assert_eq!(request("Build an application for me"), None);
        assert_eq!(request("How can I build an app?"), None);
        assert_eq!(request("build an app"), Some(""));
        assert_eq!(request("Make a list of app recommendations"), None);
        assert_eq!(request("Create a guide to app development"), None);
        assert_eq!(request("Build a plan for an app"), None);
        assert_eq!(
            request("Violet, please build a timer app"),
            Some("a timer app")
        );
    }
    #[test]
    fn title_matches_handset_catalog_limit() {
        assert_eq!(
            app_title("a touch color switcher version four. More detail"),
            "touch color switcher"
        );
        assert!(app_title("😀😀😀😀😀😀😀😀").len() <= 23);
    }
}
