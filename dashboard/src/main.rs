//! Private status page and controls for the home lab.
//!
//! It listens on this PC only. Tailscale Serve makes it reachable from the
//! owner's other devices and adds the name of whoever is asking.

// Without this, a console window would stay open.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod app;
mod apps;
mod config;
mod http;
mod lab;
mod pc;
mod relay;
mod run;
mod tasks;

use config::Config;
use http::{Request, Response};
use serde_json::{Value, json};
use std::net::TcpListener;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

const PAGE: &str = include_str!("page.html");
const DOCS: &str = include_str!("../../docs/index.html");
const RELEASES: &str = include_str!("../../CHANGELOG.md");
const ICON: &[u8] = include_bytes!("icon.png");
const MANIFEST: &str = include_str!("manifest.webmanifest");

struct Dashboard {
    config: Arc<Config>,
    page: String,
    apps: Mutex<apps::Apps>,
    pc: Mutex<Value>,
    tasks: Mutex<Value>,
}

fn dashboard_page(config: &Config) -> String {
    let mut issues = String::new();
    if let Some(repo) = &config.repo {
        issues = format!("https://github.com/{repo}/issues/new");
        if let Some(project) = config.project {
            issues.push_str(&format!("?projects={}/{project}", config.board_owner()));
        }
    }
    let board = config.project.is_some();
    // The installer must distinguish this process from one already serving the port.
    let pid = std::process::id();
    PAGE.replace("<body>", &format!(r#"<body data-board="{board}" data-issues="{issues}" data-pid="{pid}">"#))
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn main() {
    if let Err(error) = start() {
        // There may be no console, so leave the reason where it can be found.
        eprintln!("homelab-dashboard: {error}");
        let _ = std::fs::write(Config::dir().join("dashboard-error.txt"), error);
        std::process::exit(1);
    }
}

fn start() -> Result<(), String> {
    let mut config = Config::load()?;
    let port = config.port;
    let listener =
        TcpListener::bind(("127.0.0.1", port)).map_err(|e| format!("cannot listen on port {port}: {e}"))?;
    config.port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let mut cpu = pc::Cpu::default();
    let app = Arc::new(Dashboard {
        page: dashboard_page(&config),
        config: Arc::new(config),
        apps: Mutex::default(),
        pc: Mutex::new(cpu.sample()),
        tasks: Mutex::new(Value::Null),
    });

    let watcher = Arc::clone(&app);
    std::thread::spawn(move || {
        let dir = Config::dir().join("apps");
        loop {
            let files = apps::read(&dir);
            {
                let mut apps = lock(&watcher.apps);
                match files {
                    Ok(files) => apps.reload(&watcher.config, files),
                    Err(e) => eprintln!("Cannot read apps: {e}"),
                }
                apps.close_idle();
            }
            std::thread::sleep(Duration::from_secs(2));
            *lock(&watcher.pc) = cpu.sample();
        }
    });
    if let Some(project) = app.config.project {
        let reader = Arc::clone(&app);
        std::thread::spawn(move || {
            loop {
                let result = tasks::load(&reader.config, project);
                {
                    let mut tasks = lock(&reader.tasks);
                    match result {
                        Ok(cards) => *tasks = json!({ "checked": lab::now(), "cards": cards }),
                        // Keep showing the last good list, with a note that it is old.
                        Err(error) if tasks.is_object() => tasks["error"] = json!(error),
                        Err(error) => *tasks = json!({ "error": error }),
                    }
                }
                std::thread::sleep(Duration::from_secs(120));
            }
        });
    }

    http::serve(listener, move |request| answer(&app, request))
}

/// Decides who may use the dashboard.
///
/// Tailscale Serve names the signed-in person, removes any name the visitor sent, and
/// marks the request as forwarded. It leaves the host as the visitor wrote it, so a
/// forwarded request needs both the owner's name and the exact name in `app_host`,
/// without a port. A request that was not forwarded
/// must come from a browser on this PC. Checking the host stops other websites from
/// reaching the dashboard through that browser, even if they send a name.
fn allowed(config: &Config, request: &Request) -> bool {
    let host = request.header("host").unwrap_or_default();
    let forwarded = request.header("x-forwarded-host").is_some();
    match request.header("tailscale-user-login") {
        Some(name) => {
            forwarded
                && !config.owner.is_empty()
                && !config.app_host.is_empty()
                && host.eq_ignore_ascii_case(&config.app_host)
                && name.eq_ignore_ascii_case(&config.owner)
        }
        None => {
            !forwarded && ["localhost", "127.0.0.1"].iter().any(|h| host == format!("{h}:{}", config.port))
        }
    }
}

fn answer(app: &Dashboard, request: &Request) -> Response {
    if !allowed(&app.config, request) {
        return text(403, "Not allowed");
    }
    let page = |kind, body: &[u8]| Response { status: 200, kind, body: body.into() };
    match (request.method.as_str(), request.path.as_str()) {
        ("GET", "/") => page("text/html; charset=utf-8", app.page.as_bytes()),
        ("GET", "/docs") => page("text/html; charset=utf-8", DOCS.as_bytes()),
        ("GET", "/releases.md") => page("text/plain; charset=utf-8", RELEASES.as_bytes()),
        ("GET", "/icon.png") => page("image/png", ICON),
        ("GET", "/manifest.webmanifest") => page("application/manifest+json", MANIFEST.as_bytes()),
        ("GET", "/api/state") => {
            let now = lab::now();
            let apps = lock(&app.apps).state(now);
            data(200, &json!({ "now": now, "pc": *lock(&app.pc), "apps": apps }))
        }
        ("GET", "/api/tasks") => data(200, &lock(&app.tasks)),
        // Another website cannot send this header without permission.
        ("POST", _) if request.header("x-homelab") != Some("1") => text(403, "Not allowed"),
        ("POST", path) => match lock(&app.apps).act(path, request.header("x-app-revision")) {
            Some((status, body)) => data(status, &body),
            None => text(404, "Not found"),
        },
        _ => text(404, "Not found"),
    }
}

fn text(status: u16, message: &str) -> Response {
    Response { status, kind: "text/plain", body: message.into() }
}

fn data(status: u16, body: &Value) -> Response {
    Response { status, kind: "application/json", body: body.to_string().into_bytes() }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_only_includes_configured_github_links() {
        let page = |settings| dashboard_page(&Config::parse(settings).unwrap());
        assert!(page("{}").contains(r#"data-board="false" data-issues="""#));
        assert!(page(r#"{"project":3}"#).contains(r#"data-board="true" data-issues="""#));
        assert!(
            page(r#"{"repo":"a/b"}"#)
                .contains(r#"data-board="false" data-issues="https://github.com/a/b/issues/new""#)
        );
        let both = page(r#"{"project":3,"repo":"a/b"}"#);
        assert!(
            both.contains(
                r#"data-board="true" data-issues="https://github.com/a/b/issues/new?projects=a/3""#
            )
        );
        assert!(both.contains(&format!(r#"data-pid="{}""#, std::process::id())));
    }

    #[test]
    fn release_notes_explain_how_to_keep_the_links_in_plain_text() {
        // About renders each release note as text, including any Markdown marks.
        assert!(!RELEASES.contains('`'));
        let links = RELEASES.lines().find(|line| line.contains("Add to task board")).unwrap();
        for phrase in ["add repo", "New feature", "Report a bug"] {
            assert!(links.contains(phrase), "{links}");
        }
    }

    #[test]
    fn docs_describe_starting_an_existing_vm() {
        let vm = DOCS.lines().find(|line| line.contains("plex/create-vm.ps1")).unwrap();
        assert!(vm.contains("starts an existing VM if needed"));
        assert!(!vm.contains("will not touch"));
    }

    /// Links are fine, but opening a page must not tell another company about it, and
    /// it has to look right without the internet. This finds the usual ways to do that.
    #[test]
    fn pages_load_nothing_from_other_sites() {
        for page in [PAGE, DOCS] {
            for tag in ["<link", "<script", "<img", "<iframe"] {
                for found in page.split(tag).skip(1) {
                    let tag = &found[..found.find('>').unwrap()];
                    assert!(!tag.contains("//"), "{tag}");
                }
            }
            for style in ["@import", "url(http", "url(//", "url('", "url(\""] {
                assert!(!page.contains(style), "{style}");
            }
        }
    }
}
