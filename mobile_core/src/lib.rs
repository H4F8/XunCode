//! Native Android terminal backend for XunCode.
//!
//! Replaces the old Kotlin PRoot/AXS session handling with a real PTY pair
//! driven from Rust. Exposed to Kotlin through JNI (`com.xunkal1.xuncode.NativeTerminal`).
//! All terminal sessions (PRoot + Alpine and the `/system/bin/sh` fallback) run
//! over a PTY with raw byte pumping, incremental UTF-8 decoding and proper
//! `TIOCSWINSZ`/`SIGWINCH` resizing.

mod pty;

use std::collections::HashMap;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use jni::objects::{GlobalRef, JObject, JString, JValue};
use jni::sys::{jboolean, jint};
use jni::{JNIEnv, JavaVM};

use pty::{PtyOptions, PtySession};

// ── PRoot / shell command templates ────────────────────────────────────────

pub const PROOT_LOADER_ENV: &str = "PROOT_LOADER";
pub const PROOT_LOADER_32_ENV: &str = "PROOT_LOADER_32";
pub const PROOT_TMP_ENV: &str = "PROOT_TMP_DIR";

/// Builds the argument vector passed to `libproot.so`.
///
/// Mirrored from the previous Kotlin backend:
/// `-0 --link2symlink -r <rootfs> -w /home/user -b /dev -b /proc -b /sys ...`
/// followed by a guest-side `/usr/bin/env` invocation so Android host paths
/// do not leak into Alpine.
pub fn build_proot_args(rootfs: &str, shared: &str) -> Vec<String> {
    vec![
        "-0".to_string(),
        "--link2symlink".to_string(),
        "-r".to_string(),
        rootfs.to_string(),
        "-w".to_string(),
        "/home/user".to_string(),
        "-b".to_string(),
        "/dev".to_string(),
        "-b".to_string(),
        "/proc".to_string(),
        "-b".to_string(),
        "/sys".to_string(),
        "-b".to_string(),
        "/dev/urandom:/dev/random".to_string(),
        "-b".to_string(),
        "/proc/self/fd:/dev/fd".to_string(),
        "-b".to_string(),
        format!("{shared}:/sdcard/XunCode"),
        "-b".to_string(),
        format!("{shared}:/home/user"),
        "/usr/bin/env".to_string(),
        "HOME=/home/user".to_string(),
        "TMPDIR=/tmp".to_string(),
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin".to_string(),
        "/bin/sh".to_string(),
        "-l".to_string(),
    ]
}

/// Builds the environment overrides for a PRoot session.
pub fn build_proot_env(
    loader: &str,
    loader32: Option<&str>,
    internal_tmp: &str,
    proot_tmp: &str,
) -> Vec<(String, String)> {
    let mut env = vec![
        ("HOME".to_string(), internal_tmp.to_string()),
        ("TERM".to_string(), "xterm-256color".to_string()),
        ("PS1".to_string(), "alpine:\\w# ".to_string()),
        ("LANG".to_string(), "C.UTF-8".to_string()),
        ("COLORTERM".to_string(), "truecolor".to_string()),
        ("PROOT_NO_SECCOMP".to_string(), "1".to_string()),
        (PROOT_LOADER_ENV.to_string(), loader.to_string()),
        (PROOT_TMP_ENV.to_string(), proot_tmp.to_string()),
        ("TMPDIR".to_string(), proot_tmp.to_string()),
        ("XUNCODE_HOME".to_string(), "/sdcard/XunCode".to_string()),
    ];
    if let Some(l32) = loader32 {
        if !l32.is_empty() {
            env.push((PROOT_LOADER_32_ENV.to_string(), l32.to_string()));
        }
    }
    env
}

pub fn build_shell_env(home: &str) -> Vec<(String, String)> {
    vec![
        ("HOME".to_string(), home.to_string()),
        ("PWD".to_string(), home.to_string()),
        ("TERM".to_string(), "xterm-256color".to_string()),
        ("PS1".to_string(), "$ ".to_string()),
        ("COLORLTERM".to_string(), "truecolor".to_string()),
    ]
}

pub const LIMITED_SHELL_BANNER: &str =
    "[terminal] limited Android shell — proot not available\n";

// ── JNI callback plumbing ──────────────────────────────────────────────────

struct CallbackState {
    vm: JavaVM,
    /// Global ref to the `NativeTerminal` Kotlin singleton (instance methods
    /// `onOutput(id, data)` and `onExit(id, code)` are called on it).
    callback: GlobalRef,
}

static CALLBACK: OnceLock<CallbackState> = OnceLock::new();
static SESSIONS: OnceLock<Mutex<HashMap<String, Arc<PtySession>>>> = OnceLock::new();
static LAST_ERROR: Mutex<String> = Mutex::new(String::new());

fn sessions() -> &'static Mutex<HashMap<String, Arc<PtySession>>> {
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn set_last_error(msg: impl Into<String>) {
    if let Ok(mut g) = LAST_ERROR.lock() {
        *g = msg.into();
    }
}

fn deliver_output(id: &str, text: &str) {
    let Some(state) = CALLBACK.get() else { return };
    let Ok(mut env) = state.vm.attach_current_thread() else {
        return;
    };
    let _ = env.with_local_frame(8, |env| -> jni::errors::Result<()> {
        let jid = env.new_string(id)?;
        let jtext = env.new_string(text)?;
        let _ = env.call_method(
            state.callback.as_obj(),
            "onOutput",
            "(Ljava/lang/String;Ljava/lang/String;)V",
            &[JValue::Object(&jid), JValue::Object(&jtext)],
        );
        Ok(())
    });
}

fn deliver_exit(id: &str, code: i32) {
    let Some(state) = CALLBACK.get() else { return };
    let Ok(mut env) = state.vm.attach_current_thread() else {
        return;
    };
    let _ = env.with_local_frame(8, |env| -> jni::errors::Result<()> {
        let jid = env.new_string(id)?;
        let _ = env.call_method(
            state.callback.as_obj(),
            "onExit",
            "(Ljava/lang/String;I)V",
            &[JValue::Object(&jid), JValue::Int(code)],
        );
        Ok(())
    });
}

fn jstr(env: &mut JNIEnv, s: &JString) -> String {
    env.get_string(s)
        .map(|v| v.into())
        .unwrap_or_default()
}

// ── Session management ─────────────────────────────────────────────────────

fn spawn_tracked<P>(id: String, options: PtyOptions, mut post_spawn: P) -> bool
where
    P: FnMut(&str) -> Option<String>,
{
    if id.is_empty() {
        set_last_error("empty session id");
        return false;
    }
    let mut map = match sessions().lock() {
        Ok(g) => g,
        Err(_) => {
            set_last_error("session registry poisoned");
            return false;
        }
    };
    if let Some(old) = map.remove(&id) {
        old.kill();
    }

    let id_out = id.clone();
    let id_exit = id.clone();
    let wait_id = id.clone();
    let spawned_pid = Arc::new(AtomicI32::new(0));
    let pid_for_exit = Arc::clone(&spawned_pid);
    let result = PtySession::spawn(
        options,
        move |chunk| deliver_output(&id_out, chunk),
        move |code| {
            deliver_exit(&id_exit, code);
            let pid = pid_for_exit.load(Ordering::Relaxed);
            if let Ok(mut g) = sessions().lock() {
                // Only remove if it's still our session (same pid); a
                // restarted session with the same id must survive.
                let ours = g.get(&wait_id).map(|s| s.pid() == pid).unwrap_or(false);
                if ours {
                    g.remove(&wait_id);
                }
            }
        },
    );
    match result {
        Ok(session) => {
            spawned_pid.store(session.pid(), Ordering::Relaxed);
            if let Some(banner) = post_spawn(&id) {
                deliver_output(&id, &banner);
            }
            map.insert(id, session);
            set_last_error("");
            true
        }
        Err(e) => {
            set_last_error(format!("pty spawn failed: {e}"));
            false
        }
    }
}

// ── JNI entry points ───────────────────────────────────────────────────────

/// Registers the Kotlin callback singleton and caches the JavaVM.
///
/// Kotlin declaration:
/// `external fun nativeInit()` inside `object NativeTerminal`.
#[no_mangle]
pub extern "system" fn Java_com_xunkal1_xuncode_NativeTerminal_nativeInit(
    mut env: JNIEnv,
    this: JObject,
) {
    let Ok(vm) = env.get_java_vm() else { return };
    let Ok(callback) = env.new_global_ref(&this) else {
        return;
    };
    let _ = CALLBACK.set(CallbackState { vm, callback });
}

/// Spawns an Alpine PRoot session over a PTY.
///
/// Returns `1` on success and `0` on failure (details in `nativeLastError()`).
#[no_mangle]
pub extern "system" fn Java_com_xunkal1_xuncode_NativeTerminal_nativeCreateProot(
    mut env: JNIEnv,
    _this: JObject,
    id: JString,
    rootfs: JString,
    shared: JString,
    proot: JString,
    loader: JString,
    loader32: JString,
    internal_tmp: JString,
    proot_tmp: JString,
    cols: jint,
    rows: jint,
) -> jint {
    let id = jstr(&mut env, &id);
    let rootfs = jstr(&mut env, &rootfs);
    let shared = jstr(&mut env, &shared);
    let proot = jstr(&mut env, &proot);
    let loader = jstr(&mut env, &loader);
    let loader32 = jstr(&mut env, &loader32);
    let internal_tmp = jstr(&mut env, &internal_tmp);
    let proot_tmp = jstr(&mut env, &proot_tmp);

    if !std::path::Path::new(&proot).is_file() {
        set_last_error("proot binary missing from APK");
        return 0;
    }
    if !std::path::Path::new(&loader).is_file() {
        set_last_error("proot loader missing from APK");
        return 0;
    }

    let loader32_opt = if !loader32.is_empty() && std::path::Path::new(&loader32).is_file() {
        Some(loader32.as_str())
    } else {
        None
    };

    let options = PtyOptions {
        program: proot,
        args: build_proot_args(&rootfs, &shared),
        env: build_proot_env(&loader, loader32_opt, &internal_tmp, &proot_tmp),
        cwd: None,
        cols: normalize_dim(cols, 80),
        rows: normalize_dim(rows, 24),
    };

    if spawn_tracked(id, options, |_| None) {
        1
    } else {
        0
    }
}

/// Spawns the limited `/system/bin/sh` fallback over a PTY.
#[no_mangle]
pub extern "system" fn Java_com_xunkal1_xuncode_NativeTerminal_nativeCreateShell(
    mut env: JNIEnv,
    _this: JObject,
    id: JString,
    shell: JString,
    home: JString,
    cols: jint,
    rows: jint,
) -> jint {
    let id = jstr(&mut env, &id);
    let shell = jstr(&mut env, &shell);
    let home = jstr(&mut env, &home);

    let options = PtyOptions {
        program: shell,
        args: Vec::new(),
        env: build_shell_env(&home),
        cwd: Some(home.clone()),
        cols: normalize_dim(cols, 80),
        rows: normalize_dim(rows, 24),
    };

    if spawn_tracked(id, options, |_| Some(LIMITED_SHELL_BANNER.to_string())) {
        1
    } else {
        0
    }
}

#[no_mangle]
pub extern "system" fn Java_com_xunkal1_xuncode_NativeTerminal_nativeWrite(
    mut env: JNIEnv,
    _this: JObject,
    id: JString,
    data: JString,
) -> jboolean {
    let id = jstr(&mut env, &id);
    let data = jstr(&mut env, &data);
    let map = match sessions().lock() {
        Ok(g) => g,
        Err(_) => return 0,
    };
    match map.get(&id) {
        Some(session) if session.write(data.as_bytes()) => 1,
        _ => 0,
    }
}

#[no_mangle]
pub extern "system" fn Java_com_xunkal1_xuncode_NativeTerminal_nativeResize(
    mut env: JNIEnv,
    _this: JObject,
    id: JString,
    cols: jint,
    rows: jint,
) -> jboolean {
    let id = jstr(&mut env, &id);
    let map = match sessions().lock() {
        Ok(g) => g,
        Err(_) => return 0,
    };
    match map.get(&id) {
        Some(session) if session.resize(normalize_dim(cols, 80), normalize_dim(rows, 24)) => 1,
        _ => 0,
    }
}

#[no_mangle]
pub extern "system" fn Java_com_xunkal1_xuncode_NativeTerminal_nativeKill(
    mut env: JNIEnv,
    _this: JObject,
    id: JString,
) -> jboolean {
    let id = jstr(&mut env, &id);
    let session = match sessions().lock() {
        Ok(mut g) => g.remove(&id),
        Err(_) => None,
    };
    match session {
        Some(s) => {
            s.kill();
            1
        }
        None => 0,
    }
}

#[no_mangle]
pub extern "system" fn Java_com_xunkal1_xuncode_NativeTerminal_nativeKillAll(
    _env: JNIEnv,
    _this: JObject,
) {
    let all: Vec<Arc<PtySession>> = match sessions().lock() {
        Ok(mut g) => g.drain().map(|(_, s)| s).collect(),
        Err(_) => Vec::new(),
    };
    for s in all {
        s.kill();
    }
}

#[no_mangle]
pub extern "system" fn Java_com_xunkal1_xuncode_NativeTerminal_nativeLastError(
    env: JNIEnv,
    _this: JObject,
) -> jni::sys::jstring {
    let msg = LAST_ERROR
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    env.new_string(msg)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

fn normalize_dim(v: jint, fallback: u16) -> u16 {
    if v <= 0 {
        fallback
    } else {
        v.min(u16::MAX as jint) as u16
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proot_args_keep_root_and_bind_flags() {
        let args = build_proot_args("/data/rootfs", "/storage/shared");
        assert_eq!(args[0], "-0");
        assert_eq!(args[1], "--link2symlink");
        let r = args.iter().position(|a| a == "-r").unwrap();
        assert_eq!(args[r + 1], "/data/rootfs");
        let w = args.iter().position(|a| a == "-w").unwrap();
        assert_eq!(args[w + 1], "/home/user");
        assert!(args
            .windows(2)
            .any(|w| w[0] == "-b" && w[1] == "/dev/urandom:/dev/random"));
        assert!(args
            .windows(2)
            .any(|w| w[0] == "-b" && w[1] == "/storage/shared:/sdcard/XunCode"));
        assert!(args
            .windows(2)
            .any(|w| w[0] == "-b" && w[1] == "/storage/shared:/home/user"));
        assert!(!args.iter().any(|a| a == "/sdcard"));
        let env_idx = args.iter().position(|a| a == "/usr/bin/env").unwrap();
        let tail: Vec<&str> = args[env_idx..].iter().map(|s| s.as_str()).collect();
        assert_eq!(
            tail,
            vec![
                "/usr/bin/env",
                "HOME=/home/user",
                "TMPDIR=/tmp",
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "/bin/sh",
                "-l",
            ]
        );
    }

    #[test]
    fn proot_env_sets_loaders_and_tmpdirs() {
        let env = build_proot_env(
            "/lib/libloader.so",
            Some("/lib/libloader32.so"),
            "/files/tmp",
            "/files/tmp/proot-tmp",
        );
        let get = |k: &str| {
            env.iter()
                .find(|(key, _)| key == k)
                .map(|(_, v)| v.as_str())
        };
        assert_eq!(get("HOME"), Some("/files/tmp"));
        assert_eq!(get("PROOT_NO_SECCOMP"), Some("1"));
        assert_eq!(get("PROOT_LOADER"), Some("/lib/libloader.so"));
        assert_eq!(get("PROOT_LOADER_32"), Some("/lib/libloader32.so"));
        assert_eq!(get("PROOT_TMP_DIR"), Some("/files/tmp/proot-tmp"));
        assert_eq!(get("TMPDIR"), Some("/files/tmp/proot-tmp"));
        assert_eq!(get("XUNCODE_HOME"), Some("/sdcard/XunCode"));

        let env_no32 = build_proot_env("/lib/libloader.so", None, "/tmp", "/tmp/p");
        assert!(env_no32.iter().all(|(k, _)| k != "PROOT_LOADER_32"));
    }

    #[test]
    fn shell_env_sets_home_and_ps1() {
        let env = build_shell_env("/storage/home");
        let get = |k: &str| env.iter().find(|(key, _)| key == k).map(|(_, v)| v.as_str());
        assert_eq!(get("HOME"), Some("/storage/home"));
        assert_eq!(get("PWD"), Some("/storage/home"));
        assert_eq!(get("PS1"), Some("$ "));
    }

    #[test]
    fn dims_are_clamped() {
        assert_eq!(normalize_dim(0, 80), 80);
        assert_eq!(normalize_dim(-5, 24), 24);
        assert_eq!(normalize_dim(120, 80), 120);
    }
}
