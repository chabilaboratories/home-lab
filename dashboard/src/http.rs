//! A web server with only what the dashboard needs.
//!
//! No request here has a body, so a body is never read or stored. Every connection
//! has a time limit and carries one request.

use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

const LARGEST_HEAD: usize = 16 * 1024;
const MOST_CONNECTIONS: usize = 64;
const TIME_LIMIT: Duration = Duration::from_secs(5);

pub struct Request {
    pub method: String,
    pub path: String,
    headers: Vec<(String, String)>,
}

pub struct Response {
    pub status: u16,
    pub kind: &'static str,
    pub body: Vec<u8>,
}

impl Request {
    fn parse(head: &str) -> Option<Request> {
        let mut lines = head.split("\r\n");
        let mut first = lines.next()?.split(' ');
        let (method, target, version) = (first.next()?, first.next()?, first.next()?);
        if first.next().is_some() || !version.starts_with("HTTP/1.") || !target.starts_with('/') {
            return None;
        }
        let mut headers: Vec<(String, String)> = Vec::new();
        for line in lines.filter(|line| !line.is_empty()) {
            let (name, value) = line.split_once(':')?;
            if name.is_empty() || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') {
                return None;
            }
            let name = name.to_ascii_lowercase();
            // Two different answers to "who is asking" must never be possible.
            if ["host", "tailscale-user-login"].contains(&name.as_str())
                && headers.iter().any(|(n, _)| *n == name)
            {
                return None;
            }
            headers.push((name, value.trim().to_string()));
        }
        let path = target.split('?').next().unwrap_or_default();
        Some(Request { method: method.into(), path: path.into(), headers })
    }

    /// `name` must be in lower case.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(n, _)| n == name).map(|(_, value)| value.as_str())
    }
}

/// Answers requests from this PC, each on its own thread.
pub fn serve(listener: TcpListener, answer: impl Fn(&Request) -> Response + Send + Sync + 'static) -> ! {
    let (answer, open) = (Arc::new(answer), Arc::new(AtomicUsize::new(0)));
    loop {
        let Ok((stream, _)) = listener.accept() else {
            // Windows can refuse for a moment when it is short of resources.
            std::thread::sleep(Duration::from_millis(50));
            continue;
        };
        let place = Place::take(&open);
        let answer = Arc::clone(&answer);
        if let Some(place) = place {
            std::thread::spawn(move || {
                let _place = place;
                let _ = handle(stream, answer.as_ref());
            });
        }
    }
}

/// One of a limited number of connections, given back when it is dropped.
struct Place(Arc<AtomicUsize>);

impl Place {
    fn take(open: &Arc<AtomicUsize>) -> Option<Place> {
        let place = Place(Arc::clone(open));
        (open.fetch_add(1, Ordering::SeqCst) < MOST_CONNECTIONS).then_some(place)
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

fn handle(mut stream: TcpStream, answer: &dyn Fn(&Request) -> Response) -> io::Result<()> {
    stream.set_write_timeout(Some(TIME_LIMIT))?;
    let response = match read_head(&mut stream)?.as_deref().and_then(Request::parse) {
        Some(request) => answer(&request),
        None => Response { status: 400, kind: "text/plain", body: b"Bad request".to_vec() },
    };
    let head = format!(
        "HTTP/1.1 {} -\r\nContent-Type: {}\r\nContent-Length: {}\r\nConnection: close\r\n\
         Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n\
         Referrer-Policy: no-referrer\r\n\r\n",
        response.status,
        response.kind,
        response.body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(&response.body)?;
    stream.shutdown(Shutdown::Write)?;
    // Closing while the visitor is still sending can destroy the answer on its way,
    // so take what arrives in the next moment and throw it away.
    let end = Instant::now() + Duration::from_secs(1);
    let mut scrap = [0; 4096];
    while let Some(left) = end.checked_duration_since(Instant::now()).filter(|left| !left.is_zero()) {
        stream.set_read_timeout(Some(left))?;
        if stream.read(&mut scrap)? == 0 {
            break;
        }
    }
    Ok(())
}

/// Reads up to the empty line that ends the headers. `None` means it was not a usable
/// request.
fn read_head(stream: &mut TcpStream) -> io::Result<Option<String>> {
    let end = Instant::now() + TIME_LIMIT;
    let mut head = Vec::new();
    let mut part = [0; 2048];
    loop {
        if let Some(length) = head.windows(4).position(|w| w == b"\r\n\r\n") {
            head.truncate(length);
            return Ok(String::from_utf8(head).ok());
        }
        if head.len() > LARGEST_HEAD {
            return Ok(None);
        }
        let left = end.checked_duration_since(Instant::now()).filter(|left| !left.is_zero());
        stream.set_read_timeout(Some(left.ok_or(io::ErrorKind::TimedOut)?))?;
        match stream.read(&mut part)? {
            0 => return Ok(None),
            read => head.extend_from_slice(&part[..read]),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_a_request() {
        let head = "POST /api/apps/plex/pause?x=1 HTTP/1.1\r\nHost: localhost:8787\r\nX-HomeLab:  1 ";
        let request = Request::parse(head).unwrap();
        assert_eq!((request.method.as_str(), request.path.as_str()), ("POST", "/api/apps/plex/pause"));
        assert_eq!(
            (request.header("host"), request.header("x-homelab")),
            (Some("localhost:8787"), Some("1"))
        );
        assert_eq!(request.header("missing"), None);
    }

    #[test]
    fn refuses_unclear_requests() {
        for head in [
            "",
            "GET /",
            "GET / HTTP/2.0",
            "GET / extra HTTP/1.1",
            "GET http://localhost/ HTTP/1.1",
            "GET / HTTP/1.1\r\nHost: a\r\nhost: b",
            "GET / HTTP/1.1\r\nTailscale-User-Login: a\r\nTailscale-User-Login: b",
            "GET / HTTP/1.1\r\nHost : a",
            "GET / HTTP/1.1\r\nno colon",
        ] {
            assert!(Request::parse(head).is_none(), "accepted: {head:?}");
        }
    }
}
