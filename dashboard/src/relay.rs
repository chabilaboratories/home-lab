//! Passes connections on this PC on to an app somewhere else.
//!
//! On Windows, Tailscale Serve sends anything that is not on this PC out through
//! the home network, so it cannot reach a VM's private address itself. This
//! listens on this PC only.

use crate::lock;
use std::io::{self, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::os::windows::io::{AsRawSocket, RawHandle};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const MOST_CONNECTIONS: usize = 256;
const IDLE_LIMIT: Duration = Duration::from_secs(3600);

/// Listens until it is dropped. Connections that are already open carry on.
pub struct Relay {
    listener: Arc<TcpListener>,
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

#[derive(Clone)]
enum Target {
    App(String, u16),
    #[cfg(test)]
    Local(u16),
}

// A host name can resolve to this relay, even through an IPv4-mapped IPv6 address.
fn targets(address: &str, port: u16) -> io::Result<impl Iterator<Item = SocketAddr>> {
    Ok((address, port).to_socket_addrs()?.filter(|a| {
        let ip = a.ip().to_canonical();
        !ip.is_loopback() && !ip.is_unspecified()
    }))
}

impl Target {
    fn connect(&self) -> io::Result<TcpStream> {
        let (address, port) = match self {
            Self::App(address, port) => (address, *port),
            #[cfg(test)]
            Self::Local(port) => return TcpStream::connect(("127.0.0.1", *port)),
        };
        targets(address, port)?
            .find_map(|a| TcpStream::connect_timeout(&a, Duration::from_secs(5)).ok())
            .ok_or(io::ErrorKind::NotConnected.into())
    }
}

impl Relay {
    /// Passes connections on `127.0.0.1:port` to the same port at `address`.
    pub fn start(port: u16, address: &str, open: Arc<Connections>) -> io::Result<Relay> {
        Self::listen(port, Target::App(address.to_string(), port), open)
    }

    fn listen(port: u16, target: Target, open: Arc<Connections>) -> io::Result<Relay> {
        let listener = Arc::new(TcpListener::bind(("127.0.0.1", port))?);
        let socket = listener.clone();
        let stop = Arc::new(AtomicBool::new(false));
        let stopped = Arc::clone(&stop);
        let thread = std::thread::Builder::new().spawn(move || {
            while !stopped.load(Ordering::SeqCst) {
                let Ok((client, _)) = socket.accept() else { continue };
                if stopped.load(Ordering::SeqCst) {
                    break;
                }
                if let Some(connection) = open.take() {
                    let target = target.clone();
                    let _ = std::thread::Builder::new().spawn(move || connection.pass(client, target));
                }
            }
        })?;
        Ok(Relay { listener, stop, thread: Some(thread) })
    }
}

impl Drop for Relay {
    /// Frees the port before returning, so that an edited app can use it at once.
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let Some(thread) = self.thread.take() else { return };
        // The thread may still be between the check and accept, so keep trying, but not
        // for ever: the rest of the dashboard waits for this.
        let start = Instant::now();
        while !thread.is_finished() {
            if start.elapsed() > Duration::from_secs(1) {
                return;
            }
            cancel(&*self.listener);
            std::thread::sleep(Duration::from_millis(1));
        }
        let _ = thread.join();
    }
}

/// Ends whatever another thread is waiting for on this socket.
fn cancel(socket: &impl AsRawSocket) {
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn CancelIoEx(file: RawHandle, overlapped: *mut std::ffi::c_void) -> i32;
    }
    // SAFETY: the reference keeps the socket open during the call.
    unsafe { CancelIoEx(socket.as_raw_socket() as RawHandle, std::ptr::null_mut()) };
}

/// Closes a connection, even while another thread is using it. On Windows, shutdown
/// alone does not end a read that has started while the other side stays open.
fn end(socket: &TcpStream) {
    let _ = socket.shutdown(Shutdown::Both);
    cancel(socket);
}

#[derive(Default)]
pub struct Connections(Mutex<Vec<Arc<Transfer>>>);

struct Transfer {
    sockets: OnceLock<(TcpStream, TcpStream)>,
    active: Mutex<Instant>,
}

struct Connection {
    open: Arc<Connections>,
    transfer: Arc<Transfer>,
}

impl Connections {
    // Count the client before starting a thread or looking up the app's address.
    fn take(self: &Arc<Self>) -> Option<Connection> {
        let mut open = lock(&self.0);
        if open.len() >= MOST_CONNECTIONS {
            return None;
        }
        let transfer = Arc::new(Transfer { sockets: OnceLock::new(), active: Mutex::new(Instant::now()) });
        open.push(transfer.clone());
        Some(Connection { open: self.clone(), transfer })
    }

    pub fn close_idle(&self) {
        self.expire(IDLE_LIMIT);
    }

    fn expire(&self, limit: Duration) {
        for transfer in lock(&self.0).iter() {
            if let Some((client, server)) = transfer.sockets.get()
                && lock(&transfer.active).elapsed() >= limit
            {
                end(client);
                end(server);
            }
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        lock(&self.open.0).retain(|t| !Arc::ptr_eq(t, &self.transfer));
    }
}

impl Connection {
    fn pass(self, client: TcpStream, target: Target) -> io::Result<()> {
        let server = target.connect()?;
        let (client, server) = self.transfer.sockets.get_or_init(|| (client, server));
        let active = &self.transfer.active;
        std::thread::scope(|scope| {
            std::thread::Builder::new().spawn_scoped(scope, || one_way(client, server, active))?;
            one_way(server, client, active);
            Ok(())
        })
    }
}

/// A finished upload can still have a reply on its way. Only an error ends both directions.
fn one_way(mut from: &TcpStream, mut to: &TcpStream, active: &Mutex<Instant>) {
    if copy(&mut from, &mut to, active).is_ok() {
        let _ = to.shutdown(Shutdown::Write);
    } else {
        end(to);
        end(from);
    }
}

fn copy(from: &mut impl Read, to: &mut impl Write, active: &Mutex<Instant>) -> io::Result<()> {
    let mut part = [0; 16 * 1024];
    loop {
        let read = from.read(&mut part)?;
        if read == 0 {
            return Ok(());
        }
        *lock(active) = Instant::now();
        to.write_all(&part[..read])?;
        *lock(active) = Instant::now();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn free_port() -> u16 {
        TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
    }

    fn relay_to(port: u16) -> Relay {
        Relay::listen(0, Target::Local(port), Arc::default()).unwrap()
    }

    fn closed(mut client: TcpStream) {
        client.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        match client.read(&mut [0; 1]) {
            Ok(0) => {}
            Err(e) if e.kind() == io::ErrorKind::ConnectionReset => {}
            result => panic!("expected the relay to close the connection, got {result:?}"),
        }
    }

    #[test]
    fn short_writes_preserve_every_byte_but_a_timeout_ends_the_copy() {
        struct Slow<'a> {
            active: &'a Mutex<Instant>,
            bytes: Vec<u8>,
            timeout: bool,
        }

        impl Write for Slow<'_> {
            fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
                if self.timeout {
                    self.timeout = false;
                    return Err(io::ErrorKind::TimedOut.into());
                }
                *lock(self.active) = Instant::now() - Duration::from_secs(2);
                self.bytes.push(bytes[0]);
                Ok(1)
            }

            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        let active = Mutex::new(Instant::now());
        let mut slow = Slow { active: &active, bytes: Vec::new(), timeout: false };
        copy(&mut &b"answer"[..], &mut slow, &active).unwrap();
        assert_eq!(slow.bytes, b"answer");
        assert!(lock(&active).elapsed() < Duration::from_secs(1));
        slow.timeout = true;
        let error = copy(&mut &b"more"[..], &mut slow, &active).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::TimedOut);
        assert_eq!(slow.bytes, b"answer");
    }

    #[test]
    fn a_blocked_reply_expires_after_the_upload_ends() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let open = Arc::new(Connections::default());
        let relay =
            Relay::listen(0, Target::Local(listener.local_addr().unwrap().port()), open.clone()).unwrap();
        let client = TcpStream::connect(relay.listener.local_addr().unwrap()).unwrap();
        client.shutdown(Shutdown::Write).unwrap();
        let (mut server, _) = listener.accept().unwrap();
        assert_eq!(server.read(&mut [0]).unwrap(), 0);
        let limit = Duration::from_millis(200);
        let start = Instant::now();
        let answer = std::thread::spawn(move || while server.write_all(&[0; 65536]).is_ok() {});
        while !lock(&open.0).is_empty() && start.elapsed() < Duration::from_secs(5) {
            open.expire(limit);
            std::thread::sleep(Duration::from_millis(10));
        }
        let finished = lock(&open.0).is_empty();
        drop(client);
        answer.join().unwrap();
        assert!(start.elapsed() >= limit);
        assert!(finished, "the relay kept waiting for a client that never read the reply");
    }

    #[test]
    fn the_limit_counts_clients_even_before_the_app_answers() {
        let open = Arc::new(Connections::default());
        let mut places: Vec<_> = (0..256).map(|_| open.take().unwrap()).collect();
        assert!(open.take().is_none());
        places.pop();
        assert!(open.take().is_some());
        drop(places);
        assert!(lock(&open.0).is_empty());
    }

    #[test]
    fn a_full_relay_closes_the_next_client_at_once() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let open = Arc::new(Connections::default());
        let _places: Vec<_> = (0..256).map(|_| open.take().unwrap()).collect();
        let relay =
            Relay::listen(0, Target::Local(listener.local_addr().unwrap().port()), open.clone()).unwrap();
        closed(TcpStream::connect(relay.listener.local_addr().unwrap()).unwrap());
    }

    #[test]
    fn a_name_cannot_relay_to_loopback_even_on_another_port() {
        let port = free_port();
        for name in ["localhost", "127.0.0.1", "127.0.0.2", "::1", "::ffff:127.0.0.1"] {
            assert_eq!(targets(name, port).unwrap().next(), None, "{name}");
        }
        assert_eq!(targets("192.0.2.1", port).unwrap().count(), 1);
    }

    #[test]
    fn passes_both_ways_and_ends_cleanly() {
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let relay = relay_to(server.local_addr().unwrap().port());
        let answers = std::thread::spawn(move || {
            let (mut stream, _) = server.accept().unwrap();
            let mut request = Vec::new();
            stream.read_to_end(&mut request).unwrap();
            stream.write_all(&vec![b'x'; 300_000]).unwrap();
            request
        });
        let mut client = TcpStream::connect(relay.listener.local_addr().unwrap()).unwrap();
        client.write_all(b"hello").unwrap();
        client.shutdown(Shutdown::Write).unwrap();
        let mut answer = Vec::new();
        client.read_to_end(&mut answer).unwrap();
        assert_eq!(answer.len(), 300_000);
        assert_eq!(answers.join().unwrap(), b"hello");
    }

    #[test]
    fn closes_the_connection_when_the_app_is_off() {
        let open = Arc::new(Connections::default());
        let relay = Relay::listen(0, Target::Local(free_port()), open.clone()).unwrap();
        closed(TcpStream::connect(relay.listener.local_addr().unwrap()).unwrap());
        let start = Instant::now();
        while !lock(&open.0).is_empty() {
            assert!(start.elapsed() < Duration::from_secs(1));
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn does_not_connect_to_itself() {
        let relay = Relay::start(free_port(), "localhost", Arc::default()).unwrap();
        closed(TcpStream::connect(relay.listener.local_addr().unwrap()).unwrap());
    }

    #[test]
    fn frees_its_port_when_dropped() {
        let relay = relay_to(free_port());
        let port = relay.listener.local_addr().unwrap().port();
        assert!(Relay::start(port, "192.0.2.1", Arc::default()).is_err());
        drop(relay);
        assert!(Relay::start(port, "192.0.2.1", Arc::default()).is_ok());
    }
}
