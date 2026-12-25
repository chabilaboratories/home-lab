//! Settings that differ between computers. They live outside the repository
//! because they include private details such as the owner's sign-in name.

use serde_json::Value;
use std::path::{Path, PathBuf};

pub struct Config {
    pub port: u16,
    /// The Tailscale sign-in name that may use the dashboard from other devices.
    pub owner: String,
    /// The PC's Tailscale name. Empty for direct links to each app.
    pub app_host: String,
    pub vmrun: String,
    pub gh: String,
    pub project: Option<u64>,
    pub repo: Option<String>,
}

// The two path segments also go into an HTML attribute and a GitHub URL.
fn repository(repo: &str) -> bool {
    let Some((owner, name)) = repo.split_once('/') else { return false };
    (1..=39).contains(&owner.len())
        && owner.split('-').all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_alphanumeric()))
        && (1..=100).contains(&name.len())
        && !matches!(name, "." | "..")
        && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

fn default_vmrun(exists: impl Fn(&str) -> bool) -> &'static str {
    const PATHS: [&str; 2] = [
        r"C:\Program Files\VMware\VMware Workstation\vmrun.exe",
        r"C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe",
    ];
    PATHS.into_iter().find(|path| exists(path)).unwrap_or(PATHS[0])
}

impl Config {
    pub fn board_owner(&self) -> &str {
        self.repo.as_deref().and_then(|repo| repo.split_once('/')).map_or("@me", |(owner, _)| owner)
    }

    pub fn dir() -> PathBuf {
        if let Some(dir) = std::env::var_os("HOMELAB_DIR") {
            return PathBuf::from(dir);
        }
        let home = std::env::var_os("USERPROFILE").unwrap_or_default();
        PathBuf::from(home).join(".homelab")
    }

    pub fn load() -> Result<Config, String> {
        let path = Config::dir().join("dashboard.json");
        let text =
            std::fs::read_to_string(&path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
        Config::parse(&text).map_err(|e| format!("{}: {e}", path.display()))
    }

    pub fn parse(text: &str) -> Result<Config, String> {
        let json: Value =
            serde_json::from_str(text.trim_start_matches('\u{feff}')).map_err(|e| e.to_string())?;
        if !json.is_object() {
            return Err("settings must be an object".into());
        }
        let project = match json.get("project") {
            None => None,
            Some(value) => {
                Some(value.as_u64().filter(|n| *n > 0).ok_or("\"project\" must be a positive board number")?)
            }
        };
        let repo = match json.get("repo") {
            None => None,
            Some(value) => Some(
                value.as_str().filter(|s| repository(s)).ok_or("\"repo\" must be owner/name")?.to_owned(),
            ),
        };
        let home = std::env::var("USERPROFILE").unwrap_or_default();
        let text =
            |key: &str, default: &str| json[key].as_str().unwrap_or(default).replace("%USERPROFILE%", &home);
        let config = Config {
            port: json["port"].as_u64().and_then(|p| p.try_into().ok()).unwrap_or(8787),
            owner: text("owner", ""),
            app_host: text("app_host", ""),
            vmrun: text("vmrun", default_vmrun(|path| Path::new(path).is_file())),
            gh: text("gh", r"C:\Program Files\GitHub CLI\gh.exe"),
            project,
            repo,
        };
        Ok(config)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phone_example_sets_both_names() {
        let guide = include_str!("../README.md");
        let (_, phone) = guide.split_once("## Open it on your phone").unwrap();
        let (_, example) = phone.split_once("```json").unwrap();
        let (settings, _) = example.split_once("```").unwrap();
        let config = Config::parse(settings).unwrap();
        assert!(config.owner.contains('@'));
        assert!(config.app_host.ends_with(".ts.net"));
    }

    #[test]
    fn prefers_the_new_workstation_folder() {
        assert!(default_vmrun(|_| true).starts_with(r"C:\Program Files\"));
        assert!(default_vmrun(|path| path.contains("(x86)")).contains("(x86)"));
        assert_eq!(Config::parse(r#"{"vmrun":"custom.exe"}"#).unwrap().vmrun, "custom.exe");
    }

    #[test]
    fn works_with_or_without_a_board() {
        let config = Config::parse(r#"{"project": 2}"#).unwrap();
        assert_eq!((config.port, config.project), (8787, Some(2)));
        let paths = Config::parse(r#"{"project": 2, "gh": "%USERPROFILE%\\gh.exe"}"#).unwrap();
        assert!(!paths.gh.contains('%'));
        let local = Config::parse("{}").unwrap();
        assert_eq!((local.project, local.repo), (None, None));
        assert!(Config::parse("[]").is_err());
    }
}
