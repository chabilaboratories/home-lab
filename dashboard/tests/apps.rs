//! Runs the real program and checks it from the outside, the way a browser sees it.
//! Do not weaken these acceptance checks to make them pass.

use serde_json::{Value, json};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU16, Ordering};
use std::time::{Duration, Instant};

static NEXT: AtomicU16 = AtomicU16::new(0);

/// The dashboard running with its own settings folder.
struct Dashboard {
    process: Child,
    folder: PathBuf,
    port: u16,
}

impl Dashboard {
    fn start(apps: &[(&str, Value)]) -> Dashboard {
        let dashboard = Self::launch(apps, json!({"project": 1}));
        dashboard.wait("the program to start", 10, |_| true);
        dashboard
    }

    fn launch(apps: &[(&str, Value)], mut settings: Value) -> Dashboard {
        let port = 21000 + (std::process::id() % 20000) as u16 + NEXT.fetch_add(1, Ordering::SeqCst);
        let folder = std::env::temp_dir().join(format!("homelab test {port}"));
        std::fs::create_dir_all(folder.join("apps")).unwrap();
        settings["port"] = json!(port);
        settings["gh"] = json!("no-such-program");
        settings["vmrun"] = json!("no-such-program");
        settings["app_host"] = json!("pc.example.ts.net");
        settings["owner"] = json!("me@example.com");
        std::fs::write(folder.join("dashboard.json"), settings.to_string()).unwrap();
        for (name, app) in apps {
            std::fs::write(folder.join("apps").join(name), app.to_string()).unwrap();
        }
        let process = Command::new(env!("CARGO_BIN_EXE_homelab-dashboard"))
            .env("HOMELAB_DIR", &folder)
            .spawn()
            .unwrap();
        Dashboard { process, folder, port }
    }

    fn write(&self, name: &str, text: &str) {
        std::fs::write(self.folder.join("apps").join(name), text).unwrap();
    }

    fn request(&self, method: &str, path: &str, extra: &str) -> Option<(u16, String)> {
        let mut stream = TcpStream::connect(("127.0.0.1", self.port)).ok()?;
        stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let port = self.port;
        write!(
            stream,
            "{method} {path} HTTP/1.1\r\nHost: localhost:{port}\r\nContent-Length: 0\r\nConnection: close\r\n{extra}\r\n"
        )
        .ok()?;
        let mut text = String::new();
        stream.read_to_string(&mut text).ok()?;
        let status = text.get(9..12)?.parse().ok()?;
        let body = text.split_once("\r\n\r\n")?.1.to_string();
        Some((status, body))
    }

    fn state(&self) -> Option<Value> {
        let (status, body) = self.request("GET", "/api/state", "")?;
        (status == 200).then(|| serde_json::from_str(&body).expect("the state is JSON"))
    }

    /// Waits until the state looks right, or fails with the last state seen.
    fn wait(&self, what: &str, seconds: u64, check: impl Fn(&Value) -> bool) -> Value {
        let start = Instant::now();
        let mut last = None;
        while start.elapsed() < Duration::from_secs(seconds) {
            last = self.state();
            if let Some(state) = &last
                && check(state)
            {
                return last.unwrap();
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        panic!("waited {seconds} s for {what}. Last state: {last:#?}");
    }
}

impl Drop for Dashboard {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
        let _ = std::fs::remove_dir_all(&self.folder);
    }
}

#[test]
fn board_and_new_cards_are_independent() {
    for (settings, board, issues) in [
        (json!({}), false, ""),
        (json!({"project": 7}), true, ""),
        (json!({"repo": "my-lab/My_repo.1"}), false, "https://github.com/my-lab/My_repo.1/issues/new"),
        (
            json!({"project": 7, "repo": "my-lab/My_repo.1"}),
            true,
            "https://github.com/my-lab/My_repo.1/issues/new?projects=my-lab/7",
        ),
    ] {
        let dashboard = Dashboard::launch(&[], settings);
        dashboard.wait("the program to start", 10, |_| true);
        let (status, page) = dashboard.request("GET", "/", "").unwrap();
        assert_eq!(status, 200);
        assert!(page.contains(&format!(r#"data-pid="{}""#, dashboard.process.id())));
        assert!(page.contains(&format!(r#"data-board="{board}" data-issues="{issues}""#)));
        assert_eq!(page.matches("/issues/new").count(), usize::from(!issues.is_empty()));
        // The missing CLI must produce an error only when the reader actually runs.
        let tasks = || dashboard.request("GET", "/api/tasks", "").unwrap().1;
        if board {
            dashboard.wait("the board reader", 5, |_| tasks().contains("no-such-program"));
        } else {
            std::thread::sleep(Duration::from_millis(300));
            assert_eq!(tasks(), "null");
        }
    }
}

#[test]
fn bad_board_or_repository_names_the_setting() {
    for (key, values) in [
        ("project", json!([0, -1, 1.5, "7", "text", null, false])),
        (
            "repo",
            json!([
                false,
                null,
                1,
                "",
                "name",
                "a/",
                "/b",
                "a/b/c",
                "../b",
                "a/..",
                "-a/b",
                "a/b?x",
                "a/b#c",
                "a/b c",
                "a/b\n",
                "a/b%2fc",
                "a/b\"<script>"
            ]),
        ),
    ] {
        for value in values.as_array().unwrap() {
            let mut dashboard = Dashboard::launch(&[], json!({(key): value}));
            let start = Instant::now();
            while dashboard.process.try_wait().unwrap().is_none() {
                assert!(start.elapsed() < Duration::from_secs(5), "accepted {key} = {value}");
                std::thread::sleep(Duration::from_millis(20));
            }
            assert!(!dashboard.process.wait().unwrap().success());
            let reason = std::fs::read_to_string(dashboard.folder.join("dashboard-error.txt")).unwrap();
            assert!(reason.contains(key), "{key} = {value}: {reason}");
        }
    }
}

/// A web page that can be switched off.
struct Site {
    port: u16,
    on: Arc<AtomicBool>,
}

impl Site {
    fn start() -> Site {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let on = Arc::new(AtomicBool::new(true));
        let working = Arc::clone(&on);
        std::thread::spawn(move || {
            for mut stream in listener.incoming().flatten() {
                if working.load(Ordering::SeqCst) {
                    let _ = stream.read(&mut [0; 1024]);
                    let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
                }
            }
        });
        Site { port, on }
    }

    fn app(&self, name: &str) -> Value {
        json!({
            "name": name, "about": "A test page", "address": "127.0.0.1",
            "parts": [{ "name": "Page", "about": "The page", "port": self.port, "check": "/" }],
        })
    }
}

fn app<'a>(state: &'a Value, id: &str) -> &'a Value {
    let apps = state["apps"].as_array().expect("apps is a list");
    apps.iter().find(|a| a["id"] == id).unwrap_or(&Value::Null)
}

#[test]
fn a_new_app_needs_only_a_file_and_no_restart() {
    let (one, two) = (Site::start(), Site::start());
    let dashboard = Dashboard::start(&[("first.json", one.app("First"))]);
    let state = dashboard.wait("the first app to be up", 15, |s| app(s, "first")["state"] == "up");
    let first = app(&state, "first");
    assert_eq!(first["name"], "First");
    assert_eq!(first["parts"][0]["state"], "up");
    assert_eq!(first["parts"][0]["link"], format!("https://pc.example.ts.net:{}", one.port));
    assert_eq!(first["controls"], json!([]));

    dashboard.write("second.json", &two.app("Second").to_string());
    let state = dashboard.wait("the second app to appear", 15, |s| app(s, "second")["state"] == "up");
    assert_eq!(app(&state, "first")["state"], "up");

    std::fs::remove_file(dashboard.folder.join("apps").join("second.json")).unwrap();
    dashboard.wait("the second app to go away", 15, |s| app(s, "second").is_null());
}

#[test]
fn a_changed_file_is_read_again() {
    let site = Site::start();
    let dashboard = Dashboard::start(&[("site.json", site.app("Before"))]);
    dashboard.wait("the app", 15, |s| app(s, "site")["name"] == "Before");
    dashboard.write("site.json", &site.app("After").to_string());
    dashboard
        .wait("the new name", 15, |s| app(s, "site")["name"] == "After" && app(s, "site")["state"] == "up");
}

#[test]
fn one_broken_app_does_not_affect_the_others() {
    let (good, failing) = (Site::start(), Site::start());
    let dashboard =
        Dashboard::start(&[("good.json", good.app("Good")), ("failing.json", failing.app("Failing"))]);
    dashboard.write("typo.json", "{ \"name\": \"Typo\", ");
    dashboard.wait("both apps to be up", 15, |s| {
        app(s, "good")["state"] == "up" && app(s, "failing")["state"] == "up"
    });
    let state = dashboard.wait("the mistake to be reported", 15, |s| app(s, "typo")["state"] == "error");
    assert!(!app(&state, "typo")["error"].as_str().unwrap().is_empty());

    failing.on.store(false, Ordering::SeqCst);
    let state =
        dashboard.wait("the stopped page to show as down", 30, |s| app(s, "failing")["state"] == "down");
    assert_eq!(app(&state, "good")["state"], "up");
}

#[test]
fn a_file_can_only_use_what_the_dashboard_knows() {
    let site = Site::start();
    let change = |key: &str, value: Value| {
        let mut app = site.app("App");
        app[key] = value;
        app
    };
    let mut part = site.app("App");
    part["parts"][0]["command"] = json!("calc.exe");
    let mut user = site.app("App");
    user.as_object_mut().unwrap().remove("address");
    user["vm"] =
        json!({ "file": "a.vmx", "user": "-oProxyCommand=calc.exe", "key": "k", "known_hosts": "h" });
    let cases = [
        ("command", change("command", json!("calc.exe")), "command"),
        ("control", change("controls", json!(["format"])), "format"),
        ("details", change("details", json!("calc.exe")), "details"),
        ("power", change("controls", json!(["power"])), "power"),
        ("address", change("address", json!("-oProxyCommand=calc.exe")), "address"),
        ("part", part, "command"),
        ("user", user, "user"),
        ("noparts", change("parts", json!([])), "parts"),
    ];
    let files: Vec<_> = cases.iter().map(|(id, app, _)| (format!("{id}.json"), app.clone())).collect();
    let files: Vec<_> = files.iter().map(|(name, app)| (name.as_str(), app.clone())).collect();
    let dashboard = Dashboard::start(&files);
    let state = dashboard
        .wait("every file to be read", 15, |s| s["apps"].as_array().is_some_and(|a| a.len() == cases.len()));
    for (id, _, expected) in &cases {
        let found = app(&state, id);
        assert_eq!(found["state"], "error", "{id} was accepted");
        let error = found["error"].as_str().unwrap();
        assert!(error.contains(expected), "{id}: the message does not mention {expected}: {error}");
    }
}

#[test]
fn controls_work_only_where_they_are_listed() {
    let site = Site::start();
    let dashboard = Dashboard::start(&[("site.json", site.app("Site"))]);
    dashboard.wait("the app", 15, |s| app(s, "site")["state"] == "up");
    let post = |path: &str, extra: &str| dashboard.request("POST", path, extra).unwrap().0;
    let from_page = "X-Homelab: 1\r\n";
    assert_eq!(post("/api/apps/site/power/off", ""), 403);
    assert_eq!(post("/api/apps/site/power/off", from_page), 404);
    assert_eq!(post("/api/apps/site/pause", from_page), 404);
    assert_eq!(post("/api/apps/missing/power/off", from_page), 404);
    assert_eq!(post("/api/apps/..%2Fsite/pause", from_page), 404);
}

#[test]
fn the_plex_file_that_comes_with_the_dashboard_works() {
    let text = include_str!("../apps/plex.json");
    let mut plex: Value = serde_json::from_str(text).unwrap();
    // The real ports may be in use, so take free ones. Everything else is as shipped.
    let mut free = Vec::new();
    for part in plex["parts"].as_array_mut().unwrap() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        part["port"] = json!(listener.local_addr().unwrap().port());
        free.push(listener);
    }
    drop(free);
    let first = plex["parts"][0]["port"].clone();
    let mut neighbour = plex.clone();
    neighbour["name"] = json!("Neighbour");
    let dashboard = Dashboard::start(&[("plex.json", plex), ("neighbour.json", neighbour)]);
    // VMware is missing in this test, so nothing is known. It must not say up or off.
    let state = dashboard.wait("Plex", 15, |s| app(s, "plex")["state"] == "unknown");
    let plex = app(&state, "plex");
    let names: Vec<_> =
        plex["parts"].as_array().unwrap().iter().map(|p| p["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["Plex", "Seerr", "Radarr", "Sonarr", "Prowlarr", "qBittorrent", "Bazarr"]);
    assert!(plex["parts"].as_array().unwrap().iter().all(|p| p["state"] == "unknown"));
    assert_eq!(plex["parts"][0]["link"], format!("https://pc.example.ts.net:{first}/web/index.html"));
    assert_eq!(plex["controls"], json!(["power", "pause"]));
    // Turning off this VM would take the other app down too, and the page has to say so.
    assert_eq!(plex["shares_vm_with"], json!(["Neighbour"]));
    // The PC's own state is always there.
    assert!(state["pc"]["memory_total_gb"].as_f64().unwrap() > 0.5);
    assert!(state["pc"]["memory_free_gb"].as_f64().unwrap() > 0.0);
}

/// Sends exactly these bytes and returns the status, or None if there was no answer.
fn raw(port: u16, text: &str) -> Option<u16> {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).ok()?;
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    stream.write_all(text.as_bytes()).ok()?;
    let mut start = [0; 12];
    stream.read_exact(&mut start).ok()?;
    std::str::from_utf8(&start[9..]).ok()?.parse().ok()
}

#[test]
fn only_the_owner_and_this_pc_get_in() {
    let dashboard = Dashboard::start(&[]);
    let port = dashboard.port;
    let get = |headers: &[&str]| {
        let headers: String = headers.iter().map(|h| format!("{h}\r\n")).collect();
        raw(port, &format!("GET /api/state HTTP/1.1\r\n{headers}\r\n")).unwrap()
    };
    let (local, lan) = (format!("Host: localhost:{port}"), "Host: pc.example.ts.net");
    let (owner, other) = ("Tailscale-User-Login: Me@Example.com", "Tailscale-User-Login: friend@example.com");
    let forwarded = "X-Forwarded-Host: pc.example.ts.net";

    assert_eq!(get(&[&local]), 200, "this PC");
    assert_eq!(get(&[&format!("Host: 127.0.0.1:{port}")]), 200, "this PC by number");
    assert_eq!(get(&[lan, owner, forwarded]), 200, "the owner through Tailscale");

    assert_eq!(get(&[lan, other, forwarded]), 403, "someone else through Tailscale");
    assert_eq!(get(&[lan, forwarded]), 403, "a device without a name");
    assert_eq!(get(&[&local, forwarded]), 403, "a device without a name that claims to be this PC");
    assert_eq!(get(&["Host: evil.example:80", owner]), 403, "a website that knows the owner's name");
    assert_eq!(get(&["Host: evil.example:80", owner, forwarded]), 403, "the same, claiming to be forwarded");
    assert_eq!(get(&[&local, owner]), 403, "a name that Tailscale did not add");
    assert_eq!(get(&[lan, owner, owner, forwarded]), 400, "two names");
    assert_eq!(get(&["Host: evil.example"]), 403, "a website");
    assert_eq!(get(&[]), 403, "no host");
}

#[test]
fn large_and_unfinished_requests_do_no_harm() {
    let dashboard = Dashboard::start(&[]);
    let port = dashboard.port;
    let host = format!("Host: localhost:{port}");
    for length in ["9000000000000000000", "335544320000"] {
        let request =
            format!("POST /api/apps/x/pause HTTP/1.1\r\n{host}\r\nContent-Length: {length}\r\n\r\n");
        assert_eq!(raw(port, &request), Some(403));
    }
    let long = format!("GET / HTTP/1.1\r\n{host}\r\nX: {}\r\n\r\n", "a".repeat(100_000));
    assert_ne!(raw(port, &long), Some(200));
    // Visitors that never finish must not keep others waiting.
    let _slow: Vec<_> = (0..20)
        .map(|_| {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream.write_all(b"POST / HTTP/1.1\r\nContent-Le").unwrap();
            stream
        })
        .collect();
    let start = Instant::now();
    assert!(dashboard.state().is_some(), "the dashboard stopped answering");
    assert!(start.elapsed() < Duration::from_secs(2));
}
