//! Reloads app files and coordinates checks and actions. File reads, network
//! checks and external programs all run without holding the list lock.

use crate::app::App;
use crate::config::Config;
use crate::relay::{Connections, Relay};
use crate::{lab, lock};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::hash::{BuildHasher, RandomState};
use std::io::ErrorKind;
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// After this, an old failure would only contradict the live status.
const SHOW_ERROR: Duration = Duration::from_secs(300);

type Files = BTreeMap<String, Result<App, String>>;

pub fn read(path: &Path) -> std::io::Result<Files> {
    let mut files = Files::new();
    let dir = match fs::read_dir(path) {
        Ok(dir) => dir,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(files),
        Err(e) => return Err(e),
    };
    for entry in dir {
        let entry = entry?;
        let name = entry.file_name();
        let Some(id) = name.to_str().and_then(|s| s.strip_suffix(".json")) else { continue };
        let app = fs::read_to_string(entry.path())
            .map_err(|e| format!("Cannot read {id}.json: {e}"))
            .and_then(|s| App::parse(id, &s));
        files.insert(id.to_string(), app);
    }
    Ok(files)
}

#[derive(Default)]
pub struct Apps {
    entries: BTreeMap<String, Result<Arc<Worker>, String>>,
    // Each dashboard starts with a fresh seed, even when it reads the same files.
    run: RandomState,
    next: u64,
    /// Lets Tailscale reach the apps through this PC, by port. Two apps that want the
    /// same port at different addresses cannot both have it, so the first one does.
    relays: BTreeMap<u16, (String, std::io::Result<Relay>)>,
    connections: Arc<Connections>,
}

struct Worker {
    config: Arc<Config>,
    app: App,
    status: Mutex<Status>,
    wake: Condvar,
}

#[derive(Default)]
struct Status {
    revision: String,
    removed: bool,
    /// The file has changed, but an action is still running.
    outdated: bool,
    outside: lab::Outside,
    inside: Option<lab::Inside>,
    // Discard checks that started before an action changed the app.
    version: u64,
    running: Option<&'static str>,
    /// Why the last action failed, and when.
    error: Option<(String, Instant)>,
}

impl Worker {
    fn new(config: Arc<Config>, app: App) -> Arc<Self> {
        Arc::new(Self { config, app, status: Mutex::default(), wake: Condvar::new() })
    }

    fn watch(self: &Arc<Self>, check: fn(&Self)) {
        let worker = self.clone();
        std::thread::spawn(move || {
            while !lock(&worker.status).removed {
                let start = Instant::now();
                check(&worker);
                let delay = Duration::from_secs(10).saturating_sub(start.elapsed());
                let _ = worker.wake.wait_timeout_while(
                    lock(&worker.status),
                    delay.max(Duration::from_secs(1)),
                    |s| !s.removed,
                );
            }
        });
    }

    fn outside(&self) {
        let version = lock(&self.status).version;
        let result = lab::look_outside(&self.config, &self.app);
        let mut status = lock(&self.status);
        if status.version == version {
            if status.outside.address != result.address {
                status.inside = None;
                self.wake.notify_all();
            }
            status.outside = result;
        }
    }

    fn inside(&self) {
        let Some(vm) = &self.app.vm else { return };
        let (version, address) = {
            // Wait for the first outside check to find an address, or for removal.
            let status = self
                .wake
                .wait_while(lock(&self.status), |s| {
                    !s.removed && s.outside.address.is_none() && s.running.is_none()
                })
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if status.removed {
                return;
            }
            (status.version, status.outside.address.clone())
        };
        // Keep the last good answer until it expires.
        let Some(result) = address.as_ref().and_then(|a| lab::look_inside(vm, a)) else { return };
        let mut status = lock(&self.status);
        if status.version == version && status.outside.address == address {
            status.inside = Some(result);
        }
    }

    fn act(&self, action: &str) {
        let vm = self.app.vm.as_ref().expect("controls require a VM");
        let result = match action {
            "starting" => lab::power_on(&self.config, vm, &self.app.parts[0]),
            "stopping" => lab::power_off(&self.config, vm),
            "pausing" => lab::pause(&self.config, vm, true),
            "resuming" => lab::pause(&self.config, vm, false),
            _ => unreachable!("unknown action"),
        };
        {
            let mut status = lock(&self.status);
            status.version += 1;
            status.inside = None;
        }
        self.outside();
        if self.app.media {
            self.inside();
        }
        let mut status = lock(&self.status);
        status.running = None;
        status.error = result.err().map(|error| (error, Instant::now()));
    }
}

impl Apps {
    pub fn reload(&mut self, config: &Arc<Config>, mut files: Files) {
        let mut changed = BTreeSet::new();
        self.entries.retain(|id, entry| {
            let Ok(worker) = entry else { return false };
            let mut status = lock(&worker.status);
            status.outdated = !matches!(files.get(id), Some(Ok(app)) if app == &worker.app);
            if status.running.is_some() || !status.outdated {
                files.remove(id);
                return true;
            }
            if let Some(vm) = &worker.app.vm {
                changed.insert(vm.file.to_ascii_lowercase());
            }
            status.removed = true;
            worker.wake.notify_all();
            false
        });
        for (id, file) in files {
            let entry = file.map(|app| {
                if let Some(vm) = &app.vm {
                    changed.insert(vm.file.to_ascii_lowercase());
                }
                Worker::new(config.clone(), app)
            });
            self.entries.insert(id, entry);
        }
        // Close conflicting relays before a local app makes its first health check.
        self.pass_on(config.port);
        for worker in self.entries.values().flatten() {
            let mut status = lock(&worker.status);
            let new = status.revision.is_empty();
            // A shutdown question covers every app on the VM, including those without controls.
            let vm = worker.app.vm.as_ref();
            if new || vm.is_some_and(|vm| changed.contains(&vm.file.to_ascii_lowercase())) {
                self.next += 1;
                status.revision = format!("{}-{}", self.run.hash_one(()), self.next);
            }
            if new {
                worker.watch(Worker::outside);
                if worker.app.media {
                    worker.watch(Worker::inside);
                }
            }
        }
    }

    pub fn close_idle(&self) {
        self.connections.close_idle();
    }

    /// Makes the relays match the apps. This runs again every few seconds, so a port
    /// that was taken is picked up once it is free.
    fn pass_on(&mut self, dashboard: u16) {
        let mut local = BTreeSet::from([dashboard]);
        let mut wanted = BTreeMap::new();
        for app in self.entries.values().flatten().map(|worker| &worker.app) {
            if let Some(address) = app.elsewhere() {
                for part in &app.parts {
                    wanted.entry(part.port).or_insert(address);
                }
            } else if app.address.is_some() || app.vm.as_ref().is_some_and(|vm| vm.address.is_some()) {
                // A local app owns its port even when nothing is listening.
                local.extend(app.parts.iter().map(|part| part.port));
            }
        }
        wanted.retain(|port, _| !local.contains(port));
        self.relays
            .retain(|port, (address, relay)| relay.is_ok() && wanted.get(port) == Some(&address.as_str()));
        for (port, address) in wanted {
            self.relays.entry(port).or_insert_with(|| {
                (address.to_string(), Relay::start(port, address, self.connections.clone()))
            });
        }
    }

    fn reachable(&self, worker: &Worker, port: u16, errors: &mut Vec<String>) -> bool {
        let Some(address) = worker.app.elsewhere() else {
            return worker.app.vm.is_none() || worker.config.app_host.is_empty();
        };
        match self.relays.get(&port) {
            Some((to, Ok(_))) if to == address => return true,
            // Windows can report an exclusive bind as access denied.
            Some((_, Err(e))) if !matches!(e.kind(), ErrorKind::AddrInUse | ErrorKind::PermissionDenied) => {
                errors.push(format!("Cannot use port {port} on this PC. {e}"));
            }
            _ => errors.push(format!("Port {port} is in use on this PC.")),
        }
        false
    }

    fn neighbours<'a>(&'a self, worker: &'a Arc<Worker>) -> impl Iterator<Item = &'a Arc<Worker>> {
        self.entries.values().flatten().filter(move |other| {
            let machines = worker.app.vm.as_ref().zip(other.app.vm.as_ref());
            !Arc::ptr_eq(worker, other) && machines.is_some_and(|(a, b)| a.file.eq_ignore_ascii_case(&b.file))
        })
    }

    pub fn state(&self, now: u64) -> Vec<Value> {
        let mut apps = Vec::new();
        for (id, entry) in &self.entries {
            let (order, mut view) = match entry {
                Ok(worker) => {
                    let status = lock(&worker.status);
                    let mut errors = Vec::new();
                    if let Some((error, at)) = &status.error
                        && at.elapsed() < SHOW_ERROR
                    {
                        errors.push(error.clone());
                    }
                    let mut view = lab::describe(
                        &worker.config,
                        &worker.app,
                        &status.outside,
                        status.inside.as_ref(),
                        now,
                        |port| self.reachable(worker, port, &mut errors),
                    );
                    view["revision"] = json!(status.revision);
                    view["running"] = json!(status.running);
                    view["error"] = json!((!errors.is_empty()).then(|| errors.join(" ")));
                    let shared: Vec<_> = self.neighbours(worker).map(|w| &w.app.name).collect();
                    view["shares_vm_with"] = json!(shared);
                    (worker.app.order, view)
                }
                Err(e) => (
                    f64::INFINITY,
                    json!({
                        "name": id, "about": "", "state": "error", "summary": e, "error": e,
                        "controls": [], "parts": [], "checked": 0, "shares_vm_with": [],
                        "running": null, "vm": null, "vpn": null, "paused": null, "details": null,
                    }),
                ),
            };
            view["id"] = json!(id);
            apps.push((order, view));
        }
        apps.sort_by(|(a, x), (b, y)| {
            a.total_cmp(b).then_with(|| x["name"].as_str().cmp(&y["name"].as_str()))
        });
        apps.into_iter().map(|(_, view)| view).collect()
    }

    /// Starts an action. `revision` is the one shown to whoever asked for it.
    pub fn act(&mut self, path: &str, revision: Option<&str>) -> Option<(u16, Value)> {
        let (id, path) = path.strip_prefix("/api/apps/")?.split_once('/')?;
        let (control, action) = match path {
            "power/on" => ("power", "starting"),
            "power/off" => ("power", "stopping"),
            "pause" => ("pause", "pausing"),
            "resume" => ("pause", "resuming"),
            _ => return None,
        };
        let worker = self.entries.get(id)?.as_ref().ok()?;
        if !worker.app.controls.iter().any(|c| c == control) {
            return None;
        }
        let mut status = lock(&worker.status);
        if revision != Some(&status.revision) || status.outdated {
            return Some((
                409,
                json!({ "error": "The dashboard or apps have changed. Check and try again." }),
            ));
        }
        if let Some(running) = status.running {
            return Some((409, json!({ "error": format!("Still {running}") })));
        }
        if self.neighbours(worker).any(|w| lock(&w.status).running.is_some()) {
            return Some((409, json!({ "error": "Another app is busy with the same VM" })));
        }
        status.running = Some(action);
        status.error = None;
        let worker = worker.clone();
        std::thread::spawn(move || worker.act(action));
        Some((202, json!({ "running": action })))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    fn config() -> Arc<Config> {
        Arc::new(
            Config::parse(r#"{"project":1,"vmrun":"no-such-program","app_host":"pc.example.ts.net"}"#)
                .unwrap(),
        )
    }

    /// Asks the way the page does, with the revision that is on screen.
    fn act(apps: &mut Apps, path: &str) -> Option<(u16, Value)> {
        let id = path.split('/').nth(3).unwrap();
        let state = apps.state(lab::now());
        let revision = state.iter().find(|a| a["id"] == id).and_then(|a| a["revision"].as_str());
        apps.act(path, revision)
    }

    fn wait_for(done: impl Fn() -> bool) {
        let start = Instant::now();
        while !done() {
            assert!(start.elapsed() < Duration::from_secs(5));
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn on_vm(name: &str, file: &Path) -> Result<App, String> {
        let text = json!({
            "name": name, "about": "", "controls": ["power"],
            "vm": { "file": file, "user": "test", "key": "k", "known_hosts": "h" },
            "parts": [{ "name": "Page", "about": "", "port": 8080, "check": "/" }]
        });
        App::parse(name, &text.to_string())
    }

    #[test]
    fn a_restart_invalidates_the_first_shutdown_question() {
        let config = config();
        let start = |file: &str| {
            let mut apps = Apps::default();
            let app = on_vm("one", &std::env::temp_dir().join(file));
            apps.reload(&config, Files::from([("one".into(), app)]));
            apps
        };
        let mut first = start("first.vmx");
        let state = first.state(0);
        let asked = state[0]["revision"].as_str().unwrap();
        first.reload(&config, Files::new());
        let mut next = start("second.vmx");
        assert_ne!(next.state(0)[0]["revision"], asked);
        assert_eq!(next.act("/api/apps/one/power/off", Some(asked)).unwrap().0, 409);
        next.reload(&config, Files::new());
    }

    #[test]
    fn an_edit_during_an_action_stops_the_next_one() {
        let config = config();
        let mut apps = Apps::default();
        let file = std::env::temp_dir().join("busy.vmx");
        apps.reload(&config, Files::from([("one".into(), on_vm("one", &file))]));
        let one = apps.entries["one"].as_ref().unwrap().clone();
        lock(&one.status).running = Some("pausing");
        let edited = || Files::from([("one".into(), on_vm("edited", &file))]);
        apps.reload(&config, edited());
        lock(&one.status).running = None;
        assert_eq!(act(&mut apps, "/api/apps/one/power/off").unwrap().0, 409);
        apps.reload(&config, edited());
        let app = apps.entries["one"].as_ref().unwrap();
        assert_eq!(app.app.name, "edited");
        assert!(!lock(&app.status).outdated);
        apps.reload(&config, Files::new());
    }

    #[test]
    fn a_shutdown_question_covers_every_app_on_the_vm() {
        let config = config();
        let mut apps = Apps::default();
        let file = std::env::temp_dir().join("shared.vmx");
        let files = |other: Option<&str>| {
            let mut files = Files::from([("one".into(), on_vm("one", &file))]);
            if let Some(name) = other {
                files.insert("two".into(), on_vm(name, &file));
            }
            files
        };
        apps.reload(&config, files(None));
        let mut shown = apps.state(0)[0]["revision"].clone();
        let first = shown.clone();
        for other in [Some("two"), Some("renamed"), None] {
            apps.reload(&config, files(other));
            let current = apps.state(0)[0]["revision"].clone();
            assert_ne!(current, shown);
            assert_eq!(apps.act("/api/apps/one/power/off", shown.as_str()).unwrap().0, 409);
            apps.reload(&config, files(other));
            assert_eq!(apps.state(0)[0]["revision"], current);
            shown = current;
        }
        assert_ne!(shown, first);
        apps.reload(&config, Files::new());
    }

    #[test]
    fn a_junction_counts_as_the_same_vm_in_apps_and_in_the_running_list() {
        let dir = std::env::temp_dir().join(format!("dashboard junction {}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        fs::create_dir(dir.join("real")).unwrap();
        let real = dir.join("real/test.vmx");
        let alias = dir.join("alias/test.vmx");
        fs::write(&real, "").unwrap();
        let made = std::process::Command::new("cmd")
            .args(["/d", "/c", "mklink", "/J", "alias", "real"])
            .current_dir(&dir)
            .output()
            .unwrap();
        assert!(made.status.success(), "{made:?}");
        let config = config();
        let mut apps = Apps::default();
        apps.reload(
            &config,
            Files::from([
                ("one".into(), on_vm("one", &real)),
                ("two".into(), on_vm("two", &alias)),
                ("missing".into(), on_vm("missing", &dir.join("absent/test.vmx"))),
            ]),
        );
        let one = apps.entries["one"].as_ref().unwrap().clone();
        let two = apps.entries["two"].as_ref().unwrap();
        let vm = two.app.vm.as_ref().unwrap();
        assert!(!vm.file.starts_with(r"\\?\"));
        assert!(vm.same_file(real.to_str().unwrap()));
        assert!(one.app.vm.as_ref().unwrap().same_file(alias.to_str().unwrap()));
        assert!(apps.entries["missing"].is_ok());
        assert_eq!(apps.state(0)[1]["shares_vm_with"], json!(["two"]));
        lock(&one.status).running = Some("starting");
        assert_eq!(act(&mut apps, "/api/apps/two/power/off").unwrap().0, 409);
        lock(&one.status).running = None;
        apps.reload(&config, Files::new());
        fs::remove_dir(dir.join("alias")).unwrap();
        fs::remove_file(real).unwrap();
        fs::remove_dir(dir.join("real")).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    fn remote(port: u16) -> (String, Result<App, String>) {
        let mut app = on_vm("remote", &std::env::temp_dir().join("remote.vmx")).unwrap();
        app.vm.as_mut().unwrap().address = Some("192.0.2.1".into());
        app.parts[0].port = port;
        ("remote".into(), Ok(app))
    }

    #[test]
    fn the_dashboard_port_is_reserved_even_before_anyone_listens() {
        let mut config = config();
        let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        Arc::get_mut(&mut config).unwrap().port = port;
        let mut apps = Apps::default();
        apps.reload(&config, Files::from([remote(port)]));
        assert!(apps.relays.is_empty());
        assert!(TcpListener::bind(("127.0.0.1", port)).is_ok());
        let state = apps.state(0);
        assert!(state[0]["parts"][0]["link"].is_null());
        assert_eq!(state[0]["error"], format!("Port {port} is in use on this PC."));
        apps.reload(&config, Files::new());
    }

    #[test]
    fn a_busy_port_is_reported_until_a_reload_can_take_it() {
        let other = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = other.local_addr().unwrap().port();
        let mut apps = Apps::default();
        let config = config();
        for _ in 0..2 {
            apps.reload(&config, Files::from([remote(port)]));
            let state = apps.state(0);
            assert!(state[0]["parts"][0]["link"].is_null());
            assert_eq!(state[0]["error"], format!("Port {port} is in use on this PC."));
        }
        drop(other);
        apps.reload(&config, Files::from([remote(port)]));
        let state = apps.state(0);
        assert_eq!(state[0]["parts"][0]["link"], format!("https://pc.example.ts.net:{port}"));
        assert!(state[0]["error"].is_null());
        apps.reload(&config, Files::new());
    }

    #[test]
    fn a_stopped_local_app_reserves_its_port_before_the_first_check() {
        let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let mut apps = Apps::default();
        let config = config();
        apps.reload(&config, Files::from([remote(port)]));
        assert!(apps.relays[&port].1.is_ok());
        for id in ["z", "a"] {
            let text = json!({ "name": "local", "about": "", "address": "127.0.0.1",
                "parts": [{ "name": "Page", "about": "", "port": port, "check": "/" }] });
            apps.reload(&config, Files::from([remote(port), (id.into(), App::parse(id, &text.to_string()))]));
            let state = apps.state(lab::now());
            assert!(state[1]["parts"][0]["link"].is_null());
            assert!(state[0]["parts"][0]["link"].is_string());
            assert!(TcpListener::bind(("127.0.0.1", port)).is_ok());
        }
        apps.reload(&config, Files::new());
    }

    // Keep the same free ports across reloads without trying the installed apps' ports.
    fn plex_files() -> impl Fn() -> Files {
        // The folder has more apps. These tests are about Plex and what they add to it.
        let read_apps = || {
            let mut files = read(Path::new("apps")).unwrap();
            files.retain(|id, _| id == "plex");
            files
        };
        let files = read_apps();
        let parts = &files["plex"].as_ref().unwrap().parts;
        let free: Vec<_> = parts.iter().map(|_| TcpListener::bind("127.0.0.1:0").unwrap()).collect();
        let ports: Vec<_> = free.iter().map(|s| s.local_addr().unwrap().port()).collect();
        move || {
            let mut files = read_apps();
            let plex = files.get_mut("plex").unwrap().as_mut().unwrap();
            plex.vm.as_mut().unwrap().address = Some("192.0.2.1".into());
            for (part, port) in plex.parts.iter_mut().zip(&ports) {
                part.port = *port;
            }
            files
        }
    }

    #[test]
    fn editing_one_app_changes_its_order_and_controls() {
        let config = config();
        let mut apps = Apps::default();
        let read_apps = plex_files();
        let files = |order, controls| {
            let mut files = read_apps();
            let mut app = read_apps().remove("plex").unwrap().unwrap();
            app.name = "Another".into();
            app.order = order;
            app.controls = controls;
            files.insert("another".into(), Ok(app));
            files
        };
        apps.reload(&config, files(2.0, vec!["power".into()]));
        let plex = apps.entries["plex"].as_ref().unwrap().clone();
        assert_eq!(apps.state(lab::now())[0]["id"], "plex");
        assert!(act(&mut apps, "/api/apps/another/pause").is_none());
        apps.reload(&config, files(0.0, vec![]));
        assert_eq!(apps.state(lab::now())[0]["id"], "another");
        assert!(act(&mut apps, "/api/apps/another/power/on").is_none());
        assert!(Arc::ptr_eq(&plex, apps.entries["plex"].as_ref().unwrap()));
        apps.reload(&config, Files::new());
    }

    #[test]
    fn a_running_action_keeps_its_app_and_reserves_the_vm() {
        let config = config();
        let read_apps = plex_files();
        let mut files = read_apps();
        let mut neighbour = read_apps().remove("plex").unwrap().unwrap();
        neighbour.name = "Other".into();
        neighbour.vm.as_mut().unwrap().file.make_ascii_uppercase();
        files.insert("other".into(), Ok(neighbour));
        let mut apps = Apps::default();
        apps.reload(&config, files);
        let state = apps.state(lab::now());
        assert_eq!(state[0]["id"], "other");
        assert_eq!(state[1]["shares_vm_with"], json!(["Other"]));
        assert_eq!(state[1]["state"], "unknown");

        let plex = apps.entries["plex"].as_ref().unwrap().clone();
        lock(&plex.status).running = Some("starting");
        assert_eq!(act(&mut apps, "/api/apps/plex/pause").unwrap().0, 409);
        assert_eq!(act(&mut apps, "/api/apps/other/power/off").unwrap().0, 409);
        assert!(act(&mut apps, "/api/apps/other/command").is_none());
        apps.reload(&config, Files::from([("plex".into(), Err("bad edit".into()))]));
        assert_eq!(apps.state(lab::now())[0]["running"], "starting");
        apps.reload(&config, Files::new());
        assert_eq!(apps.entries.len(), 1);

        lock(&plex.status).running = None;
        apps.reload(&config, Files::from([("plex".into(), Err("bad edit".into()))]));
        assert_eq!(apps.state(lab::now())[0]["error"], "bad edit");
        assert!(act(&mut apps, "/api/apps/plex/power/on").is_none());
        wait_for(|| Arc::strong_count(&plex) == 1);
    }

    #[test]
    fn an_action_failure_survives_an_unchanged_file() {
        let config = config();
        let mut apps = Apps::default();
        let files = plex_files();
        apps.reload(&config, files());
        assert_eq!(act(&mut apps, "/api/apps/plex/power/off").unwrap().0, 202);
        wait_for(|| apps.state(lab::now())[0]["running"].is_null());
        apps.reload(&config, files());
        assert_eq!(lock(&apps.entries["plex"].as_ref().unwrap().status).version, 1);
        let state = apps.state(lab::now());
        assert!(state[0]["error"].as_str().unwrap().contains("no-such-program"));
        apps.reload(&config, Files::new());
        assert!(apps.state(lab::now()).is_empty());
    }

    #[test]
    fn a_confirmed_action_never_reaches_a_changed_app() {
        let config = config();
        let mut apps = Apps::default();
        let read_apps = plex_files();
        apps.reload(&config, read_apps());
        let state = apps.state(lab::now());
        let shown = state[0]["revision"].as_str().unwrap();
        let mut files = read_apps();
        let app = files.get_mut("plex").unwrap().as_mut().unwrap();
        app.vm.as_mut().unwrap().file = r"C:\other.vmx".into();
        apps.reload(&config, files);
        for revision in [Some(shown), None, Some("")] {
            assert_eq!(apps.act("/api/apps/plex/power/off", revision).unwrap().0, 409);
        }
        assert_eq!(apps.state(lab::now())[0]["running"], Value::Null);
        apps.reload(&config, Files::new());
    }

    #[test]
    fn any_action_keeps_other_apps_off_the_same_vm() {
        let config = config();
        let read_apps = plex_files();
        let mut files = read_apps();
        files.insert("other".into(), read_apps().remove("plex").unwrap());
        let mut apps = Apps::default();
        apps.reload(&config, files);
        lock(&apps.entries["plex"].as_ref().unwrap().status).running = Some("stopping");
        assert_eq!(act(&mut apps, "/api/apps/other/pause").unwrap().0, 409);
        lock(&apps.entries["plex"].as_ref().unwrap().status).running = None;
        apps.reload(&config, Files::new());
    }

    #[test]
    fn two_apps_cannot_share_a_port_at_different_addresses() {
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let app = |id: &str, address: &str| {
            let text = json!({ "name": id, "about": "", "address": address,
                "parts": [{ "name": "Page", "about": "", "port": port, "check": "/" }] });
            (id.to_string(), App::parse(id, &text.to_string()))
        };
        let expected = format!("https://pc.example.ts.net:{port}");
        let link = |apps: &Apps, i: usize| apps.state(lab::now())[i]["parts"][0]["link"].clone();
        let mut apps = Apps::default();
        apps.reload(
            &config(),
            Files::from([app("a", "192.0.2.1"), app("b", "192.0.2.2"), app("c", "192.0.2.1")]),
        );
        assert_eq!(link(&apps, 0), expected);
        assert_eq!(link(&apps, 1), Value::Null, "this would open the other app");
        assert_eq!(link(&apps, 2), expected, "the same address is fine");
        // Once the others are gone, the port is free for the one that is left.
        apps.reload(&config(), Files::from([app("b", "192.0.2.2")]));
        assert_eq!(link(&apps, 0), expected);
        apps.reload(&config(), Files::new());
    }
}
