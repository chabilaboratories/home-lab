//! Runs other programs with a time limit and without opening console windows.

use std::io::Read;
use std::os::windows::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::mpsc::{Receiver, channel};
use std::time::{Duration, Instant};

const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Returns what the program printed, or why it failed.
pub fn run(program: &str, args: &[&str], limit: Duration) -> Result<String, String> {
    let name = program.rsplit(['\\', '/']).next().unwrap_or(program);
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .creation_flags(CREATE_NO_WINDOW)
        .spawn()
        .map_err(|e| format!("{name} did not start: {e}"))?;

    // Read on other threads, because a program stops when its pipe is full.
    let out = read(child.stdout.take().expect("stdout is piped"));
    let err = read(child.stderr.take().expect("stderr is piped"));

    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if start.elapsed() < limit => std::thread::sleep(Duration::from_millis(25)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("{name} took longer than {} s", limit.as_secs()));
            }
            Err(e) => return Err(format!("{name}: {e}")),
        }
    };

    // A helper that the program left running can hold the pipe open, so give up
    // on the output instead of waiting for it.
    let grace = Duration::from_secs(2);
    let out = out.recv_timeout(grace).map_err(|_| format!("{name} left its output open"))?;
    if status.success() {
        return Ok(out);
    }
    // vmrun reports errors on standard output.
    let err = err.recv_timeout(grace).unwrap_or_default();
    let detail = if err.trim().is_empty() { out } else { err };
    Err(format!("{name}: {}", detail.trim().lines().last().unwrap_or("failed")))
}

fn read(mut pipe: impl Read + Send + 'static) -> Receiver<String> {
    let (send, receive) = channel();
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        let _ = pipe.read_to_end(&mut bytes);
        let _ = send.send(String::from_utf8_lossy(&bytes).into_owned());
    });
    receive
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn returns_output_and_errors() {
        let limit = Duration::from_secs(10);
        assert_eq!(run("cmd", &["/c", "echo hello"], limit).unwrap().trim(), "hello");
        assert!(run("cmd", &["/c", "echo no 1>&2 & exit 3"], limit).unwrap_err().contains("no"));
        assert!(run("no-such-program", &[], limit).unwrap_err().contains("did not start"));
    }

    #[test]
    fn does_not_wait_for_a_helper_that_keeps_the_output_open() {
        let start = Instant::now();
        let _ = run("cmd", &["/c", "start /b ping -n 15 127.0.0.1"], Duration::from_secs(10));
        assert!(start.elapsed() < Duration::from_secs(8));
    }

    #[test]
    fn stops_a_program_that_takes_too_long() {
        let start = Instant::now();
        let result = run("ping", &["-n", "20", "127.0.0.1"], Duration::from_millis(300));
        assert!(result.unwrap_err().contains("longer"));
        assert!(start.elapsed() < Duration::from_secs(5));
    }
}
