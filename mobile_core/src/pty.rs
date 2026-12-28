//! Low-level PTY session management for XunCode.
//!
//! The Android app previously pumped terminal output through `BufferedReader`
//! in Kotlin (decoding char-by-char) and used a non-PTY `/system/bin/sh`
//! fallback with a blocking 300 ms startup probe. This module spawns a real
//! PTY pair (`posix_openpt` + `fork`/`exec` via `Command`), keeps a raw byte
//! pipe, pumps output in non-blocking chunks and applies `TIOCSWINSZ` on
//! resize so full-screen tools (vim, htop, top) work correctly.

use std::ffi::CString;
use std::fs::File;
use std::io::{self, ErrorKind};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

/// UTF-8 decoder state for a byte stream that may split multi-byte
/// characters between two `read()` calls.
#[derive(Default)]
pub struct Utf8Carry {
    pending: Vec<u8>,
}

impl Utf8Carry {
    pub fn push(&mut self, bytes: &[u8]) -> String {
        let mut buf = std::mem::take(&mut self.pending);
        buf.extend_from_slice(bytes);
        let (text, rest) = split_utf8(&buf);
        self.pending = rest;
        text
    }

    pub fn flush(&mut self) -> String {
        let buf = std::mem::take(&mut self.pending);
        if buf.is_empty() {
            String::new()
        } else {
            String::from_utf8_lossy(&buf).into_owned()
        }
    }
}

/// Split a byte slice into a valid UTF-8 prefix and an incomplete trailing
/// sequence that must be kept for the next chunk. Invalid bytes in the middle
/// are replaced with U+FFFD (lossy).
pub fn split_utf8(bytes: &[u8]) -> (String, Vec<u8>) {
    match std::str::from_utf8(bytes) {
        Ok(s) => (s.to_owned(), Vec::new()),
        Err(e) => {
            let valid = e.valid_up_to();
            if e.error_len().is_none() {
                // Incomplete sequence at the very end: keep it for later.
                let text = String::from_utf8_lossy(&bytes[..valid]).into_owned();
                return (text, bytes[valid..].to_vec());
            }
            // There is a real invalid sequence somewhere. Keep only a
            // possible incomplete sequence at the very end.
            let cut = trailing_incomplete_start(bytes);
            let text = String::from_utf8_lossy(&bytes[..cut]).into_owned();
            (text, bytes[cut..].to_vec())
        }
    }
}

fn trailing_incomplete_start(bytes: &[u8]) -> usize {
    let len = bytes.len();
    let max_back = len.min(3);
    for back in 1..=max_back {
        let idx = len - back;
        let b = bytes[idx];
        if b & 0xC0 == 0x80 {
            continue; // continuation byte: keep scanning back
        }
        let need = if b & 0x80 == 0x00 {
            1
        } else if b & 0xE0 == 0xC0 {
            2
        } else if b & 0xF0 == 0xE0 {
            3
        } else if b & 0xF8 == 0xF0 {
            4
        } else {
            0 // invalid leading byte
        };
        if need > back && need > 0 {
            return idx;
        }
        break;
    }
    len
}

pub struct PtyOptions {
    pub program: String,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    pub cwd: Option<String>,
    pub cols: u16,
    pub rows: u16,
}

struct PtyInner {
    fd: Arc<OwnedFd>,
    pid: i32,
    killed: AtomicBool,
    writer_tx: Mutex<Option<Sender<Vec<u8>>>>,
}

pub struct PtySession {
    inner: Arc<PtyInner>,
}

impl PtySession {
    pub fn spawn<D, E>(
        options: PtyOptions,
        on_data: D,
        on_exit: E,
    ) -> io::Result<Arc<Self>>
    where
        D: Fn(&str) + Send + Sync + 'static,
        E: Fn(i32) + Send + Sync + 'static,
    {
        let (fd, slave_name) = open_pty_pair()?;
        set_winsize(fd.as_raw_fd(), options.cols, options.rows);

        // Open the slave path separately for each stdio handle. Opening with
        // O_NOCTTY keeps the parent (our process) from acquiring a controlling
        // terminal; the child calls setsid() + TIOCSCTTY in pre_exec.
        let slave_c = CString::new(slave_name)
            .map_err(|_| io::Error::new(ErrorKind::InvalidInput, "invalid pty name"))?;
        let slave_fd = unsafe {
            libc::open(
                slave_c.as_ptr(),
                libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC,
            )
        };
        if slave_fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let slave = unsafe { OwnedFd::from_raw_fd(slave_fd) };

        let stdin_fd = dup_cloexec(slave.as_raw_fd())?;
        let stdout_fd = dup_cloexec(slave.as_raw_fd())?;
        let stderr_fd = dup_cloexec(slave.as_raw_fd())?;

        let mut command = Command::new(&options.program);
        command.args(&options.args);
        for (k, v) in &options.env {
            command.env(k, v);
        }
        if let Some(cwd) = &options.cwd {
            command.current_dir(cwd);
        }
        command.stdin(Stdio::from(unsafe { File::from_raw_fd(stdin_fd) }));
        command.stdout(Stdio::from(unsafe { File::from_raw_fd(stdout_fd) }));
        command.stderr(Stdio::from(unsafe { File::from_raw_fd(stderr_fd) }));

        unsafe {
            command.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(io::Error::last_os_error());
                }
                // Claim the slave PTY as the controlling terminal for the new
                // session. EPERM just means another session owns it; not fatal.
                if libc::ioctl(0, libc::TIOCSCTTY as _, 0usize) < 0 {
                    let e = io::Error::last_os_error();
                    if e.raw_os_error() != Some(libc::EPERM) {
                        return Err(e);
                    }
                }
                Ok(())
            });
        }

        let child = match command.spawn() {
            Ok(c) => c,
            Err(e) => {
                drop(slave);
                return Err(e);
            }
        };
        drop(slave);
        let pid = child.id() as i32;
        // Dropping Child on Unix does not wait/reap; the reader thread owns
        // waitpid(pid) so no zombie is left behind.
        drop(child);

        set_nonblocking(fd.as_raw_fd())?;

        let (writer_tx, writer_rx) = mpsc::channel::<Vec<u8>>();
        let inner = Arc::new(PtyInner {
            fd,
            pid,
            killed: AtomicBool::new(false),
            writer_tx: Mutex::new(Some(writer_tx)),
        });

        // Writer thread: keeps input off the caller's thread (MethodChannel
        // handlers run on the UI thread).
        {
            let fd = Arc::clone(&inner.fd);
            thread::Builder::new()
                .name(format!("pty-write-{pid}"))
                .spawn(move || {
                    while let Ok(bytes) = writer_rx.recv() {
                        if write_all_fd(fd.as_raw_fd(), &bytes).is_err() {
                            break;
                        }
                    }
                })
                .ok();
        }

        // Reader thread: poll the master fd, decode UTF-8 incrementally and
        // forward text chunks. No sleeps, no char-by-char BufferedReader.
        {
            let inner = Arc::clone(&inner);
            thread::Builder::new()
                .name(format!("pty-read-{pid}"))
                .spawn(move || {
                    let mut carry = Utf8Carry::default();
                    let mut buf = [0u8; 32768];
                    loop {
                        let mut pfd = libc::pollfd {
                            fd: inner.fd.as_raw_fd(),
                            events: libc::POLLIN,
                            revents: 0,
                        };
                        let pr = unsafe { libc::poll(&mut pfd, 1, 200) };
                        if pr < 0 {
                            let e = io::Error::last_os_error();
                            if e.kind() == ErrorKind::Interrupted {
                                continue;
                            }
                            break;
                        }
                        if pr == 0 {
                            continue;
                        }
                        let n = unsafe {
                            libc::read(
                                inner.fd.as_raw_fd(),
                                buf.as_mut_ptr() as *mut libc::c_void,
                                buf.len(),
                            )
                        };
                        if n > 0 {
                            let text = carry.push(&buf[..n as usize]);
                            if !text.is_empty() {
                                on_data(&text);
                            }
                        } else if n == 0 {
                            break;
                        } else {
                            let e = io::Error::last_os_error();
                            match e.kind() {
                                ErrorKind::WouldBlock | ErrorKind::Interrupted => continue,
                                _ => break, // EIO when the slave side closed
                            }
                        }
                    }
                    let tail = carry.flush();
                    if !tail.is_empty() {
                        on_data(&tail);
                    }
                    // Stop the writer thread.
                    if let Ok(mut guard) = inner.writer_tx.lock() {
                        guard.take();
                    }
                    let code = wait_child(inner.pid);
                    on_exit(code);
                })
                .ok();
        }

        Ok(Arc::new(PtySession { inner }))
    }

    pub fn pid(&self) -> i32 {
        self.inner.pid
    }

    pub fn write(&self, data: &[u8]) -> bool {
        if self.inner.killed.load(Ordering::Relaxed) {
            return false;
        }
        if let Ok(guard) = self.inner.writer_tx.lock() {
            if let Some(tx) = guard.as_ref() {
                return tx.send(data.to_vec()).is_ok();
            }
        }
        false
    }

    pub fn resize(&self, cols: u16, rows: u16) -> bool {
        if cols == 0 || rows == 0 {
            return false;
        }
        if !set_winsize(self.inner.fd.as_raw_fd(), cols, rows) {
            return false;
        }
        unsafe {
            libc::kill(-self.inner.pid, libc::SIGWINCH);
            libc::kill(self.inner.pid, libc::SIGWINCH);
        }
        true
    }

    pub fn kill(&self) {
        if self.inner.killed.swap(true, Ordering::SeqCst) {
            return;
        }
        if let Ok(mut guard) = self.inner.writer_tx.lock() {
            guard.take();
        }
        let pid = self.inner.pid;
        unsafe {
            libc::kill(-pid, libc::SIGHUP);
            libc::kill(-pid, libc::SIGTERM);
            libc::kill(pid, libc::SIGTERM);
        }
        // Escalate to SIGKILL shortly after in case the guest ignores SIGTERM.
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(150));
            if process_alive(pid) {
                unsafe {
                    libc::kill(-pid, libc::SIGKILL);
                    libc::kill(pid, libc::SIGKILL);
                }
            }
        });
    }
}

fn open_pty_pair() -> io::Result<(Arc<OwnedFd>, String)> {
    let master = unsafe { libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC) };
    if master < 0 {
        return Err(io::Error::last_os_error());
    }
    let master = unsafe { OwnedFd::from_raw_fd(master) };
    if unsafe { libc::grantpt(master.as_raw_fd()) } != 0
        || unsafe { libc::unlockpt(master.as_raw_fd()) } != 0
    {
        return Err(io::Error::last_os_error());
    }
    let slave_name = unsafe {
        let name = libc::ptsname(master.as_raw_fd());
        if name.is_null() {
            return Err(io::Error::last_os_error());
        }
        std::ffi::CStr::from_ptr(name).to_string_lossy().into_owned()
    };
    Ok((Arc::new(master), slave_name))
}

fn dup_cloexec(fd: RawFd) -> io::Result<RawFd> {
    let dup = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0) };
    if dup < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(dup)
    }
}

fn set_nonblocking(fd: RawFd) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    if unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn set_winsize(fd: RawFd, cols: u16, rows: u16) -> bool {
    let ws = libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    unsafe { libc::ioctl(fd, libc::TIOCSWINSZ as _, &ws as *const libc::winsize) == 0 }
}

fn write_all_fd(fd: RawFd, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLOUT,
            revents: 0,
        };
        let pr = unsafe { libc::poll(&mut pfd, 1, 500) };
        if pr < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        if pr == 0 {
            continue;
        }
        let n = unsafe {
            libc::write(
                fd,
                bytes.as_ptr() as *const libc::c_void,
                bytes.len(),
            )
        };
        if n > 0 {
            bytes = &bytes[n as usize..];
        } else if n == 0 {
            return Err(io::Error::new(ErrorKind::WriteZero, "pty write returned 0"));
        } else {
            let e = io::Error::last_os_error();
            match e.kind() {
                ErrorKind::WouldBlock | ErrorKind::Interrupted => continue,
                _ => return Err(e),
            }
        }
    }
    Ok(())
}

fn wait_child(pid: i32) -> i32 {
    let mut status: libc::c_int = 0;
    loop {
        let r = unsafe { libc::waitpid(pid, &mut status, 0) };
        if r < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == ErrorKind::Interrupted {
                continue;
            }
            return -1;
        }
        if libc::WIFEXITED(status) {
            return libc::WEXITSTATUS(status);
        }
        if libc::WIFSIGNALED(status) {
            return 128 + libc::WTERMSIG(status);
        }
        return -1;
    }
}

fn process_alive(pid: i32) -> bool {
    let r = unsafe { libc::kill(pid, 0) };
    if r == 0 {
        return true;
    }
    io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[test]
    fn utf8_split_preserves_multibyte_sequence() {
        let bytes = "привет".as_bytes();
        // Cut in the middle of the 2-byte 'п' (0xD0 0xBF).
        let (first, rest) = split_utf8(&bytes[..1]);
        assert!(first.is_empty());
        assert_eq!(rest, vec![0xD0]);
        let mut carry = Utf8Carry::default();
        let mut out = carry.push(&bytes[..1]);
        out.push_str(&carry.push(&bytes[1..]));
        assert_eq!(out, "привет");
    }

    #[test]
    fn utf8_invalid_bytes_are_replaced() {
        let (text, rest) = split_utf8(&[b'a', 0xFF, b'b']);
        assert!(rest.is_empty());
        assert!(text.starts_with('a'));
        assert!(text.ends_with('b'));
    }

    #[test]
    fn pty_runs_command_and_streams_output() {
        let (tx, rx) = mpsc::channel::<(bool, i32)>();
        let out = Arc::new(Mutex::new(String::new()));
        let out_cb = Arc::clone(&out);
        let session = PtySession::spawn(
            PtyOptions {
                program: "/bin/sh".to_string(),
                args: vec!["-c".to_string(), "printf hello-pty".to_string()],
                env: vec![],
                cwd: None,
                cols: 80,
                rows: 24,
            },
            move |chunk| {
                out_cb.lock().unwrap().push_str(chunk);
            },
            move |code| {
                let _ = tx.send((true, code));
            },
        )
        .expect("spawn pty");
        let (exited, code) = rx
            .recv_timeout(Duration::from_secs(10))
            .expect("child exit callback");
        assert!(exited);
        assert_eq!(code, 0);
        let text = out.lock().unwrap().clone();
        assert!(text.contains("hello-pty"), "output was {text:?}");
        assert!(session.pid() > 0);
    }

    #[test]
    fn pty_can_be_killed() {
        let (tx, rx) = mpsc::channel::<i32>();
        let session = PtySession::spawn(
            PtyOptions {
                program: "/bin/sh".to_string(),
                args: vec!["-c".to_string(), "sleep 30".to_string()],
                env: vec![],
                cwd: None,
                cols: 80,
                rows: 24,
            },
            |_| {},
            move |code| {
                let _ = tx.send(code);
            },
        )
        .expect("spawn pty");
        session.kill();
        rx.recv_timeout(Duration::from_secs(5))
            .expect("killed process should exit");
    }
}
