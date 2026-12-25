//! One file describes what to check. Only the dashboard chooses programs and commands.

use serde_json::Value;
use std::net::IpAddr;
use std::path::Path;

#[derive(Debug, PartialEq)]
pub struct App {
    // Even an edit that parses the same invalidates an open shutdown question.
    source: String,
    pub name: String,
    pub about: String,
    pub order: f64,
    pub address: Option<String>,
    pub vm: Option<Machine>,
    pub media: bool,
    pub controls: Vec<String>,
    pub parts: Vec<Part>,
}

#[derive(Debug, PartialEq)]
pub struct Machine {
    pub file: String,
    pub user: String,
    pub key: String,
    pub known_hosts: String,
    /// The VM's address inside this PC, which is the same in any home. Without it,
    /// VMware is asked for the current address.
    pub address: Option<String>,
}

#[derive(Debug, PartialEq)]
pub struct Part {
    pub name: String,
    pub about: String,
    pub port: u16,
    pub check: String,
    pub open: String,
    pub pauses: bool,
}

fn keys(value: &Value, field: &str, allowed: &[&str]) -> Result<(), String> {
    let object = value.as_object().ok_or_else(|| format!("{field} must be an object"))?;
    for key in object.keys() {
        if !allowed.contains(&key.as_str()) {
            return Err(format!("Unknown key {key} in {field}"));
        }
    }
    Ok(())
}

fn text<'a>(value: &'a Value, key: &str) -> Result<&'a str, String> {
    value[key].as_str().ok_or_else(|| format!("{key} must be a string"))
}

fn host(address: &str) -> bool {
    address.parse::<IpAddr>().is_ok()
        || (address.len() <= 253
            && address.split('.').all(|label| {
                (1..=63).contains(&label.len())
                    && !label.starts_with('-')
                    && !label.ends_with('-')
                    && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            }))
}

impl Machine {
    // A disconnected drive must not prevent the other apps from loading.
    // vmrun expects ordinary drive or UNC paths, even after canonicalization.
    fn path(file: &Path) -> String {
        let resolved = file.canonicalize().unwrap_or_else(|_| file.to_owned());
        let path = resolved.to_string_lossy();
        if let Some(share) = path.strip_prefix(r"\\?\UNC\") {
            return format!(r"\\{share}");
        }
        path.strip_prefix(r"\\?\").unwrap_or(&path).replace('/', "\\")
    }

    fn parse(vm: &Value) -> Result<Self, String> {
        const LOCAL_FILE: &str = "The VM file must be on this PC";
        keys(vm, "vm", &["file", "user", "key", "known_hosts", "address"])?;
        let home = std::env::var("USERPROFILE").unwrap_or_default();
        let path = |key: &str| -> Result<String, String> {
            let path = text(vm, key)?.replace("%USERPROFILE%", &home);
            // Reject network paths before canonicalize can contact the other PC.
            if key == "file" && matches!(path.trim_start().as_bytes(), [b'\\' | b'/', b'\\' | b'/', ..]) {
                return Err(LOCAL_FILE.into());
            }
            if path.trim().is_empty()
                || path.trim_start().starts_with(['-', '/'])
                || path.contains(['"', '\r', '\n', '\0'])
            {
                return Err(format!("Invalid vm.{key} path"));
            }
            Ok(path)
        };
        let user = text(vm, "user")?;
        if user.is_empty()
            || user.starts_with('-')
            || !user.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        {
            return Err("Invalid vm.user".into());
        }
        let file = std::path::absolute(path("file")?).map_err(|e| format!("Invalid vm.file: {e}"))?;
        let file = Self::path(&file);
        if file.starts_with(r"\\") {
            return Err(LOCAL_FILE.into());
        }
        Ok(Self {
            file,
            user: user.into(),
            key: path("key")?,
            known_hosts: path("known_hosts")?,
            address: match vm.get("address") {
                None => None,
                Some(_) => Some(text(vm, "address")?.to_string())
                    .filter(|a| a.parse::<std::net::Ipv4Addr>().is_ok())
                    .ok_or("vm.address must be an IPv4 address")?
                    .into(),
            },
        })
    }

    pub fn same_file(&self, other: &str) -> bool {
        self.file.eq_ignore_ascii_case(&Self::path(Path::new(other)))
    }
}

impl Part {
    fn parse(part: &Value) -> Result<Self, String> {
        keys(part, "part", &["name", "about", "port", "check", "open", "pauses"])?;
        let port = part["port"]
            .as_u64()
            .and_then(|n| u16::try_from(n).ok())
            .filter(|&p| p != 0)
            .ok_or("port must be between 1 and 65535")?;
        let path = |key: &str| -> Result<String, String> {
            let path = text(part, key)?;
            if !path.starts_with('/') || path.chars().any(|c| c.is_whitespace() || c.is_control()) {
                return Err(format!("{key} must be a path starting with /"));
            }
            Ok(path.into())
        };
        Ok(Self {
            name: text(part, "name")?.into(),
            about: text(part, "about")?.into(),
            port,
            check: path("check")?,
            open: if part.get("open").is_some() { path("open")? } else { String::new() },
            pauses: match part.get("pauses") {
                None => false,
                Some(value) => value.as_bool().ok_or("pauses must be true or false")?,
            },
        })
    }
}

impl App {
    /// Where the app is, if that is known and is not this PC.
    pub fn elsewhere(&self) -> Option<&str> {
        let address = self.address.as_deref().or_else(|| self.vm.as_ref()?.address.as_deref())?;
        let here = address == "localhost"
            || address.parse::<IpAddr>().is_ok_and(|ip| ip.to_canonical().is_loopback());
        (!here).then_some(address)
    }
    pub fn parse(id: &str, source: &str) -> Result<Self, String> {
        if id.is_empty() || !id.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-') {
            return Err("The file name must use only lower-case letters, digits and hyphens".into());
        }
        // Windows programs often start a UTF-8 file with this mark.
        let contents = source.trim_start_matches('\u{feff}');
        let app: Value = serde_json::from_str(contents).map_err(|e| e.to_string())?;
        keys(&app, "app", &["name", "about", "parts", "order", "address", "vm", "details", "controls"])?;
        let (address, vm) = match (app.get("address"), app.get("vm")) {
            (Some(_), None) => {
                let address = text(&app, "address")?;
                if !host(address) {
                    return Err("address must be an IP address or a host name".into());
                }
                (Some(address.to_ascii_lowercase()), None)
            }
            (None, Some(vm)) => (None, Some(Machine::parse(vm)?)),
            _ => return Err("Set exactly one of address and vm".into()),
        };
        let media = match app.get("details") {
            None => false,
            Some(value) if value == "media" && vm.is_some() => true,
            Some(_) => return Err("details must be media and needs vm".into()),
        };
        let mut controls = Vec::new();
        if let Some(list) = app.get("controls") {
            for item in list.as_array().ok_or("controls must be a list")? {
                let control = match item.as_str() {
                    Some("power") if vm.is_none() => return Err("controls: power needs vm".into()),
                    Some("pause") if !media => return Err("controls: pause needs media details".into()),
                    Some(known @ ("power" | "pause")) => known,
                    _ => return Err(format!("Unknown value {item} in controls")),
                };
                controls.push(control.to_string());
            }
        }
        let parts =
            app["parts"].as_array().filter(|p| !p.is_empty()).ok_or("parts needs at least one entry")?;
        Ok(Self {
            source: source.into(),
            name: text(&app, "name")?.into(),
            about: text(&app, "about")?.into(),
            order: match app.get("order") {
                Some(value) => value.as_f64().ok_or("order must be a number")?,
                None => f64::INFINITY,
            },
            address,
            vm,
            media,
            controls,
            parts: parts.iter().map(Part::parse).collect::<Result<_, _>>()?,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const PLEX: &str = include_str!("../apps/plex.json");

    #[test]
    fn books_opens_the_search_and_shares_one_port() {
        let app = App::parse("books", include_str!("../apps/books.json")).unwrap();
        assert_eq!(app.parts[0].open, "/app/find-books");
        assert!(app.parts.iter().all(|part| part.port == 8083));
    }

    #[test]
    fn every_spelling_of_this_pc_is_here() {
        for (address, elsewhere) in
            [("127.0.0.1", false), ("::1", false), ("::ffff:127.0.0.1", false), ("192.0.2.1", true)]
        {
            let app = json!({ "name": "a", "about": "", "address": address,
                "parts": [{ "name": "Page", "about": "", "port": 80, "check": "/" }] });
            assert_eq!(
                App::parse("a", &app.to_string()).unwrap().elsewhere().is_some(),
                elsewhere,
                "{address}"
            );
        }
    }

    #[test]
    fn the_vm_file_must_be_on_this_pc() {
        for file in [r"\\other\share\test.vmx", "//other/share/test.vmx", r"\/other/share/test.vmx"] {
            let vm = json!({ "file": file, "user": "test", "key": "k", "known_hosts": "h" });
            assert_eq!(Machine::parse(&vm).unwrap_err(), "The VM file must be on this PC");
        }
    }

    #[test]
    fn paths_and_host_names() {
        let vm = App::parse("plex-2", PLEX).unwrap().vm.unwrap();
        assert!(!vm.key.contains("%USERPROFILE%"));
        assert!(vm.same_file(&vm.file.to_uppercase().replace('\\', "/")));
        let alias = PLEX.replace("plex.vmx", "nested/../plex.vmx");
        assert!(vm.same_file(&App::parse("other", &alias).unwrap().vm.unwrap().file));
        for address in ["localhost", "my-pc.test", "127.0.0.1", "::1"] {
            assert!(host(address));
        }
        for address in ["-o", "host:80", "http://example.org", "a..b", "a b", "user@host"] {
            assert!(!host(address));
        }
    }

    #[test]
    fn file_errors_name_the_setting() {
        assert!(App::parse("Bad_file", PLEX).is_err());
        for (pointer, value, key) in [
            ("/vm/file", json!(" -T"), "file"),
            ("/vm/user", json!("a@b"), "user"),
            ("/details", Value::Null, "details"),
            ("/parts/0/port", json!(65536), "port"),
            ("/parts/0/check", json!("/\r\n"), "check"),
            ("/parts/0/open", json!("javascript:alert(1)"), "open"),
            ("/parts/5/pauses", json!("yes"), "pauses"),
        ] {
            let mut app: Value = serde_json::from_str(PLEX).unwrap();
            *app.pointer_mut(pointer).unwrap() = value;
            assert!(App::parse("plex", &app.to_string()).unwrap_err().contains(key));
        }
        let mut app: Value = serde_json::from_str(PLEX).unwrap();
        assert!(App::parse("plex", &format!("\u{feff}{app}")).is_ok());
        app["vm"]["address"] = json!("-oProxyCommand=x");
        assert!(App::parse("plex", &app.to_string()).unwrap_err().contains("address"));
        app["vm"]["address"] = json!("192.0.2.1");
        app["vm"]["command"] = json!("echo");
        assert!(App::parse("plex", &app.to_string()).unwrap_err().contains("command"));
        app["vm"].as_object_mut().unwrap().remove("command");
        app.as_object_mut().unwrap().remove("details");
        assert!(App::parse("plex", &app.to_string()).unwrap_err().contains("pause"));
        app["address"] = json!("localhost");
        assert!(App::parse("plex", &app.to_string()).unwrap_err().contains("address"));
    }
}
