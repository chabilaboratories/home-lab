//! Checks one app from this PC and, for media, from inside its VM.

use crate::app::{App, Machine, Part};
use crate::config::Config;
use crate::run::run;
use serde_json::{Value, json};
use std::io::{Read, Write};
use std::net::{Ipv6Addr, TcpStream, ToSocketAddrs};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const STALE: u64 = 45;

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

#[derive(Clone, Copy, Default, PartialEq, Debug)]
enum Vm {
    Up,
    Off,
    #[default]
    Unknown,
}

/// What can be seen from this PC.
#[derive(Default)]
pub struct Outside {
    checked: u64,
    vm: Vm,
    pub address: Option<String>,
    parts: Vec<bool>,
}

/// What the VM says about itself. This is slower, so it is checked separately.
pub struct Inside {
    checked: u64,
    details: Value,
}

fn vm_running(config: &Config, vm: &Machine) -> Result<bool, String> {
    let list = run(&config.vmrun, &["-T", "ws", "list"], Duration::from_secs(10))?;
    Ok(list.lines().any(|line| vm.same_file(line.trim())))
}

fn vm_address(config: &Config, vm: &Machine) -> Option<String> {
    if vm.address.is_some() {
        return vm.address.clone();
    }
    let args = ["-T", "ws", "readVariable", &vm.file, "guestVar", "ip"];
    let address = run(&config.vmrun, &args, Duration::from_secs(10)).ok()?;
    Some(address.trim().parse::<std::net::Ipv4Addr>().ok()?.to_string())
}

fn ssh(vm: &Machine, address: &str, command: &'static str, limit: Duration) -> Result<String, String> {
    let known_hosts = format!("UserKnownHostsFile=\"{}\"", vm.known_hosts);
    let target = format!("{}@{address}", vm.user);
    #[rustfmt::skip]
    let args = [
        "-i", &vm.key, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
        "-o", "StrictHostKeyChecking=yes", "-o", &known_hosts, "-o", "LogLevel=ERROR",
        &target, command,
    ];
    run("ssh", &args, limit)
}

fn host_port(host: &str, port: u16) -> String {
    if host.parse::<Ipv6Addr>().is_ok() { format!("[{host}]:{port}") } else { format!("{host}:{port}") }
}

fn answers(address: &str, port: u16, path: &str) -> bool {
    let limit = Duration::from_secs(4);
    let Ok(mut targets) = (address, port).to_socket_addrs() else { return false };
    let Some(mut stream) = targets.find_map(|t| TcpStream::connect_timeout(&t, limit).ok()) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(limit));
    let _ = stream.set_write_timeout(Some(limit));
    let host = host_port(address, port);
    let request = format!("GET {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n");
    let mut start = [0; 12];
    stream.write_all(request.as_bytes()).is_ok() && stream.read_exact(&mut start).is_ok() && healthy(&start)
}

/// A page, a redirect or a request to sign in. Anything else is a fault.
fn healthy(status_line: &[u8]) -> bool {
    status_line.starts_with(b"HTTP/1.")
        && matches!(status_line.get(9..12), Some([b'2' | b'3', _, _] | b"401"))
}

pub fn look_outside(config: &Config, app: &App) -> Outside {
    let checked = now();
    let (vm, address) = match &app.vm {
        None => (Vm::Up, app.address.clone()),
        Some(machine) => match vm_running(config, machine) {
            Ok(true) => (Vm::Up, vm_address(config, machine)),
            Ok(false) => (Vm::Off, None),
            Err(_) => (Vm::Unknown, None),
        },
    };
    let parts = match &address {
        None => Vec::new(),
        Some(address) => std::thread::scope(|scope| {
            let checks: Vec<_> =
                app.parts.iter().map(|p| scope.spawn(move || answers(address, p.port, &p.check))).collect();
            checks.into_iter().map(|check| check.join().unwrap_or(false)).collect()
        }),
    };
    Outside { checked, vm, address, parts }
}

pub fn look_inside(vm: &Machine, address: &str) -> Option<Inside> {
    let checked = now();
    let text = ssh(vm, address, "media/status.sh", Duration::from_secs(20)).ok()?;
    let details = serde_json::from_str(&text).ok()?;
    Some(Inside { checked, details })
}

/// Combines both checks into what the page shows.
pub fn describe(
    config: &Config,
    app: &App,
    outside: &Outside,
    inside: Option<&Inside>,
    now: u64,
    mut reachable: impl FnMut(u16) -> bool,
) -> Value {
    let stale = now.saturating_sub(outside.checked) > 60;
    let vm = if stale { Vm::Unknown } else { outside.vm };
    let fresh = inside.filter(|i| vm == Vm::Up && now.saturating_sub(i.checked) <= STALE);
    let details = fresh.map_or(&Value::Null, |i| &i.details);
    let paused = details["paused"].as_bool();
    let vpn = app.media.then(|| match details["vpn"].as_str() {
        _ if vm == Vm::Off => "off",
        Some("healthy") => "up",
        Some("unhealthy" | "starting") => "down",
        _ => "unknown",
    });
    let machine = app.vm.as_ref().map(|_| match vm {
        Vm::Up => "up",
        Vm::Off => "off",
        Vm::Unknown => "unknown",
    });
    let (scheme, host) = match config.app_host.as_str() {
        "" => ("http", outside.address.as_deref().or(app.address.as_deref())),
        host => ("https", Some(host)),
    };
    let mut down = Vec::new();
    let parts: Vec<Value> = app
        .parts
        .iter()
        .enumerate()
        .map(|(index, part)| {
            let state = match vm {
                Vm::Off => "off",
                Vm::Unknown => "unknown",
                Vm::Up if outside.address.is_none() => "unknown",
                Vm::Up if part.pauses && paused == Some(true) => "paused",
                Vm::Up if outside.parts[index] => "up",
                Vm::Up => {
                    down.push(&part.name);
                    "down"
                }
            };
            // A link that would open something else is worse than none.
            let usable = reachable(part.port);
            let link = host.filter(|_| usable);
            let link = link.map(|h| {
                let dashboard = part.port == config.port && app.vm.is_none() && app.elsewhere().is_none();
                if dashboard && !config.app_host.is_empty() {
                    format!("https://{h}{}", part.open)
                } else {
                    format!("{scheme}://{}{}", host_port(h, part.port), part.open)
                }
            });
            json!({ "name": part.name, "about": part.about, "state": state, "link": link })
        })
        .collect();
    let (state, summary) = match vm {
        _ if stale && outside.checked != 0 => ("unknown", "Status is out of date".into()),
        Vm::Off => ("off", "The virtual machine is off".into()),
        Vm::Unknown if outside.checked == 0 => ("unknown", "Checking".into()),
        Vm::Unknown => ("unknown", "VMware did not answer".into()),
        Vm::Up if outside.address.is_none() => ("unknown", "Waiting for the VM's address".into()),
        Vm::Up if vpn == Some("down") => ("down", "NordVPN is not connected".into()),
        Vm::Up if down.len() == 1 => ("down", format!("{} is down", down[0])),
        Vm::Up if !down.is_empty() => ("down", format!("{} parts are down", down.len())),
        Vm::Up if vpn == Some("unknown") => ("unknown", "NordVPN status is unknown".into()),
        Vm::Up if paused == Some(true) => ("paused", "Downloads are paused".into()),
        Vm::Up => ("up", "Everything is running".into()),
    };
    json!({
        "name": app.name, "about": app.about, "state": state, "summary": summary, "checked": outside.checked,
        "vm": machine, "vpn": vpn, "paused": paused, "details": details, "controls": app.controls, "parts": parts,
    })
}

/// Waits until `done` says so. Returns false if the time runs out first.
fn wait(limit: Duration, mut done: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < limit {
        if done() {
            return true;
        }
        std::thread::sleep(Duration::from_secs(2));
    }
    false
}

pub fn power_on(config: &Config, vm: &Machine, first: &Part) -> Result<(), String> {
    if !vm_running(config, vm)? {
        run(&config.vmrun, &["-T", "ws", "start", &vm.file, "nogui"], Duration::from_secs(90))?;
    }
    let ready = wait(Duration::from_secs(240), || {
        vm_address(config, vm).is_some_and(|address| answers(&address, first.port, &first.check))
    });
    if ready {
        Ok(())
    } else {
        Err(format!("The VM started, but {} did not answer within 4 minutes", first.name))
    }
}

/// Asks the guest to shut down. It never cuts the power.
pub fn power_off(config: &Config, vm: &Machine) -> Result<(), String> {
    if !vm_running(config, vm)? {
        return Ok(());
    }
    // vmrun waits for the shutdown and may give up early, so check for ourselves.
    let asked = run(&config.vmrun, &["-T", "ws", "stop", &vm.file, "soft"], Duration::from_secs(150));
    if wait(Duration::from_secs(60), || vm_running(config, vm) == Ok(false)) {
        return Ok(());
    }
    let why = asked.err().map(|e| format!(" ({e})")).unwrap_or_default();
    Err(format!("The VM did not shut down, and nothing was forced{why}"))
}

pub fn pause(config: &Config, vm: &Machine, paused: bool) -> Result<(), String> {
    let address = vm_address(config, vm).ok_or("The VM is not running")?;
    // A setup that was interrupted leaves a note to start downloads again. From here on,
    // the person's choice counts.
    let command = if paused {
        "cd media && rm -f config/qbittorrent/.setup-resume && sudo docker compose stop qbittorrent"
    } else {
        "cd media && rm -f config/qbittorrent/.setup-resume && sudo docker compose start qbittorrent"
    };
    ssh(vm, &address, command, Duration::from_secs(60)).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plex(outside: &Outside, inside: Option<&Inside>, now: u64) -> Value {
        let config = Config::parse(r#"{"project": 1}"#).unwrap();
        let app = App::parse("plex", include_str!("../apps/plex.json")).unwrap();
        describe(&config, &app, outside, inside, now, |_| true)
    }

    fn running() -> Outside {
        Outside { checked: 100, vm: Vm::Up, address: Some("192.0.2.1".into()), parts: vec![true; 7] }
    }

    #[test]
    fn a_login_page_counts_as_up_but_an_error_does_not() {
        for good in [b"HTTP/1.1 200", b"HTTP/1.1 307", b"HTTP/1.1 401"] {
            assert!(healthy(good));
        }
        for bad in [b"HTTP/1.1 404", b"HTTP/1.1 502", b"SSH-2.0-Open"] {
            assert!(!healthy(bad));
        }
        assert!(!healthy(b"HTTP/1."));
    }

    #[test]
    fn nothing_listening_is_down() {
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        assert!(!answers("127.0.0.1", port, "/"));
        assert!(!answers("not an address", port, "/"));
    }

    #[test]
    fn the_readme_example_links_directly_to_the_guide() {
        let mut examples =
            include_str!("../README.md").split("```json").skip(1).map(|s| s.split_once("```").unwrap().0);
        let mut config = Config::parse(examples.next().unwrap()).unwrap();
        let mut app = App::parse("guide", examples.next().unwrap()).unwrap();
        assert_eq!(app.parts[0].port, config.port);
        assert_eq!(app.parts[0].check, "/docs");
        let outside = Outside { checked: 100, vm: Vm::Up, address: app.address.clone(), parts: vec![true] };
        let state = describe(&config, &app, &outside, None, 101, |_| true);
        assert_eq!(state["state"], "up");
        assert_eq!(state["parts"][0]["link"], "http://127.0.0.1:8787/docs");
        assert_eq!(state["controls"], json!([]));
        for key in ["vm", "vpn", "paused", "details"] {
            assert_eq!(state.get(key), Some(&Value::Null));
        }

        config.app_host = "pc.example.ts.net".into();
        let state = describe(&config, &app, &outside, None, 101, |_| true);
        assert_eq!(state["parts"][0]["link"], "https://pc.example.ts.net/docs");

        app.address = Some("192.0.2.1".into());
        let outside = Outside { address: app.address.clone(), ..outside };
        let state = describe(&config, &app, &outside, None, 101, |_| true);
        assert_eq!(state["parts"][0]["link"], "https://pc.example.ts.net:8787/docs");
    }

    #[test]
    fn old_details_become_unknown() {
        let inside = Inside { checked: 100, details: json!({ "vpn": "healthy", "paused": false }) };
        let fresh = plex(&running(), Some(&inside), 110);
        assert_eq!((&fresh["vpn"], &fresh["paused"]), (&json!("up"), &json!(false)));
        let old = plex(&running(), Some(&inside), 146);
        assert_eq!((&old["vpn"], &old["paused"]), (&json!("unknown"), &Value::Null));
        assert_eq!(old["state"], "unknown");
        let stale = plex(&running(), Some(&inside), 200);
        assert_eq!(stale["state"], "unknown");
        assert_eq!(stale["parts"][0]["state"], "unknown");
    }

    #[test]
    fn a_pause_is_not_shown_as_a_fault_and_off_is_not_shown_as_up() {
        let inside = Inside { checked: 100, details: json!({ "vpn": "healthy", "paused": true }) };
        let mut outside = running();
        outside.parts[5] = false;
        let paused = plex(&outside, Some(&inside), 100);
        assert_eq!(paused["parts"][5]["state"], "paused");
        assert_eq!(paused["state"], "paused");
        assert_eq!(plex(&outside, None, 100)["parts"][5]["state"], "down");
        outside.parts[0] = false;
        assert_eq!(plex(&outside, Some(&inside), 100)["state"], "down");
        outside.vm = Vm::Off;
        let off = plex(&outside, Some(&inside), 100);
        assert_eq!((&off["vpn"], &off["parts"][0]["state"]), (&json!("off"), &json!("off")));
        assert_eq!(off["state"], "off");
        outside.vm = Vm::Unknown;
        assert_eq!(plex(&outside, None, 100)["parts"][0]["state"], "unknown");
    }

    #[test]
    fn a_disconnected_vpn_takes_precedence_over_pause() {
        let inside = Inside { checked: 100, details: json!({ "vpn": "unhealthy", "paused": true }) };
        let app = plex(&running(), Some(&inside), 100);
        assert_eq!(app["state"], "down");
        assert!(app["summary"].as_str().unwrap().contains("VPN"));
    }
}
