//! Host build (Mac worker): ticket login, mode admission, caps, session files for the agent.

use base::message_proto::{file_action, FileAction, LoginRequest};
use desk_auth::{HostConfig, Perm, ReplayCache, Ticket};
use hbb_common::config::Config;
use hbb_common::log;
use hbb_common::rendezvous_proto::{control_permissions::Permission, ControlPermissions};
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

static REPLAY: LazyLock<ReplayCache> = LazyLock::new(|| ReplayCache::new(std::time::Duration::from_secs(600)));

pub fn state_dir() -> PathBuf {
    if let Some(d) = option_env!("DESK_STATE_DIR") {
        return PathBuf::from(d);
    }
    if cfg!(target_os = "macos") {
        PathBuf::from("/Library/Application Support/Desk")
    } else if cfg!(windows) {
        PathBuf::from(r"C:\ProgramData\Desk")
    } else {
        PathBuf::from("/var/lib/desk")
    }
}

fn host_config() -> Result<(HostConfig, Option<desk_auth::KeySet>), String> {
    let raw = std::fs::read(state_dir().join("host_config.json")).map_err(|_| "Desk: this Mac isn't enrolled yet (no host_config.json)".to_string())?;
    let v: serde_json::Value = serde_json::from_slice(&raw).map_err(|e| e.to_string())?;
    let cfg: HostConfig = serde_json::from_value(v.clone()).map_err(|e| e.to_string())?;
    let keys = v["k1"].as_str().and_then(|s| desk_auth::KeySet::parse(s).ok());
    Ok((cfg, keys))
}

/// Everything the Mac checks before a ticket login (R-MW-1, R-MW-8).
pub fn verify_login(lr: &LoginRequest, challenge: &str) -> Result<Ticket, String> {
    if lr.desk_ticket.is_empty() {
        return Err(format!("This Mac only accepts sessions started from the {0} app. / 此 Mac 只接受从 {0} 应用发起的会话。", super::APP_NAME));
    }
    let (cfg, cfg_keys) = host_config()?;
    // Compiled-in keys are the trust anchor; the agent's copy is only a fallback for dev builds.
    let keys = super::k1().or(cfg_keys).ok_or("Desk: no mediator keys")?;
    let t = desk_auth::verify_login(&lr.desk_ticket, &lr.desk_sig, challenge, &Config::get_id(), &keys, desk_auth::now()).map_err(|e| format!("Desk: ticket refused ({e})"))?;
    cfg.admit(&t).map_err(|e| format!("Desk: {e}"))?;
    REPLAY.use_once(&t.jti).map_err(|e| format!("Desk: {e}"))?;
    Ok(t)
}

/// The permission bitmask RustDesk already understands (2 bits each: 1 = off, 2 = on).
pub fn control_permissions(t: &Ticket) -> ControlPermissions {
    let control = t.perm == Perm::Control;
    let files = t.perm == Perm::Files;
    let set = |bits: &mut u64, p: Permission, on: bool| {
        use hbb_common::protobuf::Enum;
        *bits |= (if on { 2u64 } else { 1u64 }) << (p.value() * 2);
    };
    let mut bits = 0u64;
    set(&mut bits, Permission::keyboard, control);
    set(&mut bits, Permission::clipboard, control && t.caps.any_clip());
    set(&mut bits, Permission::file, (control || files) && t.caps.any_files());
    set(&mut bits, Permission::audio, false);
    set(&mut bits, Permission::camera, false);
    set(&mut bits, Permission::terminal, false);
    set(&mut bits, Permission::tunnel, false);
    set(&mut bits, Permission::restart, false);
    set(&mut bits, Permission::recording, false);
    set(&mut bits, Permission::block_input, false);
    set(&mut bits, Permission::remote_modify, false);
    set(&mut bits, Permission::privacy_mode, false);
    set(&mut bits, Permission::remote_printer, false);
    ControlPermissions { permissions: bits, ..Default::default() }
}

/// Which kind of connection a ticket allows: desktop (control/view) or file transfer (files).
pub fn kind_allowed(t: &Ticket, file_transfer: bool, other: bool) -> Result<(), String> {
    match (t.perm, file_transfer, other) {
        (_, _, true) => Err("Desk: only screen sessions and the Shelf are allowed".into()),
        (Perm::Files, true, false) | (Perm::Control | Perm::View, false, false) => Ok(()),
        _ => Err("Desk: this ticket is for a different kind of connection".into()),
    }
}

pub fn session_started(t: &Ticket, route: &str) {
    write_session(t, route, None);
}

fn write_session(t: &Ticket, route: &str, delay_ms: Option<u32>) {
    let dir = state_dir().join("sessions");
    let mut body = serde_json::json!({"jti": t.jti, "sub": t.sub, "perm": t.perm, "mode": t.mode, "caps": t.caps,
                                      "started": desk_auth::now(), "max": t.max, "pid": std::process::id(), "route": route});
    if let Some(d) = delay_ms {
        body["delay_ms"] = d.into();
    }
    if let Ok(old) = std::fs::read(dir.join(format!("{}.json", t.jti))) {
        if let Ok(old) = serde_json::from_slice::<serde_json::Value>(&old) {
            body["started"] = old["started"].clone(); // keep the first start time on updates
        }
    }
    if let Err(e) = std::fs::write(dir.join(format!("{}.json", t.jti)), body.to_string()) {
        log::error!("Desk: cannot record session {} in {}: {e}", t.jti, dir.display());
    }
}

/// The latest measured round trip (the in-session TestDelay exchange), for the Host app's panel.
/// Written at most every 2 s; nothing is shown before the first measurement.
pub fn session_delay(t: &Ticket, route: &str, delay_ms: u32, last: &mut Option<std::time::Instant>) {
    if last.is_some_and(|l| l.elapsed() < std::time::Duration::from_secs(2)) {
        return;
    }
    *last = Some(std::time::Instant::now());
    write_session(t, route, Some(delay_ms));
}

static RELAYED: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<std::net::SocketAddr, std::time::Instant>>> =
    std::sync::LazyLock::new(Default::default);

/// A connection that arrives through the relay server (create_relay_connection).
pub fn relayed(peer: std::net::SocketAddr) {
    let mut m = RELAYED.lock().unwrap();
    m.retain(|_, t| t.elapsed() < std::time::Duration::from_secs(120));
    m.insert(hbb_common::try_into_v4(peer), std::time::Instant::now());
}

/// "relay", "lan" (a private address answered directly) or "p2p" (a direct path across the internet).
pub fn route_of(peer: std::net::SocketAddr) -> &'static str {
    let peer = hbb_common::try_into_v4(peer);
    if RELAYED.lock().unwrap().remove(&peer).is_some() {
        return "relay";
    }
    route_by_address(peer.ip())
}

pub fn route_by_address(ip: std::net::IpAddr) -> &'static str {
    let lan = match ip {
        std::net::IpAddr::V4(v) => v.is_private() || v.is_link_local() || v.is_loopback(),
        std::net::IpAddr::V6(v) => v.is_loopback() || (v.segments()[0] & 0xfe00) == 0xfc00 || (v.segments()[0] & 0xffc0) == 0xfe80,
    };
    if lan { "lan" } else { "p2p" }
}

pub fn session_ended(jti: &str) {
    let _ = std::fs::remove_file(state_dir().join("sessions").join(format!("{jti}.json")));
}

/// Stop other `--server` / `--tray` processes of this app run by the same user, so the menu bar has
/// one icon and one server answers connections. Returns how many were stopped.
#[cfg(target_os = "macos")]
pub fn end_other_servers() -> usize {
    use hbb_common::sysinfo::System;
    let mut sys = System::new();
    sys.refresh_processes();
    let me = std::process::id().to_string();
    let exe = std::env::current_exe().ok().and_then(|p| p.canonicalize().ok());
    let my_uid = sys.process((std::process::id() as usize).into()).and_then(|p| p.user_id().cloned());
    let mut n = 0;
    for (_, p) in sys.processes() {
        if p.pid().to_string() == me || p.user_id().cloned() != my_uid {
            continue;
        }
        if exe.is_none() || p.exe().canonicalize().ok() != exe {
            continue;
        }
        let arg = p.cmd().get(1).map(|a| a.as_str()).unwrap_or("");
        if other_server_arg(arg) && p.kill() {
            log::warn!("Desk: stopped an older {arg} (pid {})", p.pid());
            n += 1;
        }
    }
    n
}

/// The process kinds that draw the menu-bar icon / run the server.
pub fn other_server_arg(arg: &str) -> bool {
    arg == "--server" || arg == "--tray"
}

/// Called every second by the connection: the agent's terminate marker, or the ticket's cap.
pub fn should_end(t: &Ticket, started: std::time::Instant) -> Option<String> {
    let marker = state_dir().join("terminate").join(&t.jti);
    if let Ok(reason) = std::fs::read_to_string(&marker) {
        return Some(format!("Desk: session ended ({})", reason.trim()));
    }
    if t.max > 0 && started.elapsed().as_secs() as i64 > t.max {
        return Some("Desk: session limit reached".into());
    }
    None
}

// ------------------------------------------------------------------ the Shelf (files)
fn ops_home() -> Option<PathBuf> {
    std::env::var_os("HOME").map(PathBuf::from).or_else(|| Some(PathBuf::from("/Users").join(hbb_common::whoami::username())))
}

/// Folders a Desk session may touch: the Shelf staging folder (and Downloads for "watch Downloads").
pub fn allowed_roots() -> Vec<PathBuf> {
    let Some(home) = ops_home() else { return Vec::new() };
    let shelf = home.join("Desk Shelf");
    let _ = std::fs::create_dir_all(&shelf);
    vec![shelf, home.join("Downloads")]
}

fn inside_roots(path: &str) -> bool {
    let p = Path::new(path);
    // Existing paths are canonicalised (symlinks); new files are judged by their parent.
    let canon = p.canonicalize().or_else(|_| p.parent().map(|d| d.canonicalize().map(|c| c.join(p.file_name().unwrap_or_default()))).unwrap_or(Err(std::io::ErrorKind::NotFound.into())));
    let Ok(canon) = canon else { return false };
    allowed_roots().iter().filter_map(|r| r.canonicalize().ok()).any(|r| canon.starts_with(&r))
}

fn size_of(path: &Path, budget: &mut usize) -> u64 {
    if *budget == 0 {
        return u64::MAX;
    }
    *budget -= 1;
    match std::fs::symlink_metadata(path) {
        Ok(m) if m.is_dir() => std::fs::read_dir(path).into_iter().flatten().flatten().map(|e| size_of(&e.path(), budget)).fold(0u64, |a, b| a.saturating_add(b)),
        Ok(m) if m.is_file() => m.len(),
        _ => 0,
    }
}

fn sha256_small(path: &Path, max: u64) -> String {
    use hbb_common::sha2::{Digest, Sha256};
    match std::fs::metadata(path) {
        Ok(m) if m.is_file() && m.len() <= max => std::fs::read(path).map(|d| hex::encode(Sha256::digest(&d))).unwrap_or_default(),
        _ => String::new(),
    }
}

fn log_transfer(jti: &str, direction: &str, name: &str, size: u64, sha256: &str) {
    use std::io::Write;
    let line = serde_json::json!({"jti": jti, "direction": direction, "name": name, "size": size, "sha256": sha256});
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(state_dir().join("sessions").join("transfers.jsonl")) {
        let _ = writeln!(f, "{line}");
    }
}

/// Gate one file action by the ticket's caps (R-SH-1, R-MW-2). `Err` = refuse with this text.
pub fn check_file_action(t: &Ticket, fa: &FileAction) -> Result<(), String> {
    let caps = t.caps;
    let deny = |m: &str| Err(format!("Desk: {m}"));
    if !caps.any_files() {
        return deny("file transfer is off for you");
    }
    match fa.union.as_ref() {
        Some(file_action::Union::ReadDir(rd)) if !inside_roots(&rd.path) => deny("only the Shelf folder is available"),
        Some(file_action::Union::AllFiles(f)) if !inside_roots(&f.path) => deny("only the Shelf folder is available"),
        Some(file_action::Union::ReadEmptyDirs(rd)) if !inside_roots(&rd.path) => deny("only the Shelf folder is available"),
        Some(file_action::Union::Send(s)) => {
            // Mac → operator ("down")
            if !caps.files_down() {
                return deny("taking files off this Mac is off for you");
            }
            if base::fs::JobType::from_proto(s.file_type) != base::fs::JobType::Generic {
                return deny("printing is off");
            }
            if !inside_roots(&s.path) {
                return deny("only files on the Shelf can be sent");
            }
            let mut budget = 10_000;
            let size = size_of(Path::new(&s.path), &mut budget);
            if !caps.size_ok(size) {
                return deny(&format!("larger than {} MB", caps.max_mb));
            }
            log_transfer(&t.jti, "down", &s.path, size, &sha256_small(Path::new(&s.path), caps.max_mb * 1024 * 1024));
            Ok(())
        }
        Some(file_action::Union::Receive(r)) => {
            // operator → Mac ("up")
            if !caps.files_up() {
                return deny("sending files to this Mac is off for you");
            }
            if !inside_roots(&r.path) {
                return deny("files can only go to the Shelf");
            }
            // Saturating: crafted sizes must not wrap to something small. This is only the
            // declared size; connection.rs also counts the bytes that actually arrive.
            let total: u64 = r.files.iter().fold(0u64, |a, f| a.saturating_add(f.size)).max(r.total_size);
            if !caps.size_ok(total) {
                return deny(&format!("larger than {} MB", caps.max_mb));
            }
            if r.files.iter().any(|f| base::fs::validate_file_name_no_traversal(&f.name).is_err()) {
                return deny("bad file name");
            }
            for f in r.files.iter() {
                log_transfer(&t.jti, "up", &format!("{}/{}", r.path, f.name), f.size, "");
            }
            Ok(())
        }
        Some(file_action::Union::RemoveFile(f)) if !inside_roots(&f.path) => deny("only the Shelf folder is available"),
        Some(file_action::Union::RemoveDir(d)) if !inside_roots(&d.path) => deny("only the Shelf folder is available"),
        Some(file_action::Union::Create(c)) if !inside_roots(&c.path) => deny("only the Shelf folder is available"),
        Some(file_action::Union::Rename(r)) if !inside_roots(&r.path) || !inside_roots(&Path::new(&r.path).with_file_name(&r.new_name).to_string_lossy()) => {
            deny("only the Shelf folder is available")
        }
        _ => Ok(()),
    }
}

/// The job id and file number to answer a refused file action with.
pub fn file_action_ids(fa: &FileAction) -> (i32, i32) {
    match fa.union.as_ref() {
        Some(file_action::Union::Send(s)) => (s.id, s.file_num),
        Some(file_action::Union::Receive(r)) => (r.id, r.file_num),
        Some(file_action::Union::AllFiles(f)) => (f.id, -1),
        Some(file_action::Union::RemoveFile(f)) => (f.id, f.file_num),
        Some(file_action::Union::RemoveDir(d)) => (d.id, -1),
        Some(file_action::Union::Create(c)) => (c.id, -1),
        Some(file_action::Union::Rename(r)) => (r.id, -1),
        _ => (0, -1),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base::message_proto::{FileEntry, FileRename, FileTransferReceiveRequest, FileTransferSendRequest, ReadDir};
    use hbb_common::protobuf::Enum;

    fn ticket(perm: &str, files: &str, clip: &str, max_mb: u64) -> Ticket {
        serde_json::from_value(serde_json::json!({
            "typ": "desk.ticket", "jti": "tk_test", "sub": "op_a", "dev": "dev_a",
            "cnf": {"kty": "EC", "crv": "P-256", "x": "", "y": ""}, "host": "1", "hid": "host_a",
            "perm": perm, "mode": "shared", "caps": {"clip": clip, "files": files, "max_mb": max_mb},
            "iat": 0, "exp": 60
        }))
        .unwrap()
    }

    fn on(cp: &ControlPermissions, p: Permission) -> bool {
        (cp.permissions >> (p.value() * 2)) & 3 == 2
    }

    fn fa(u: file_action::Union) -> FileAction {
        FileAction { union: Some(u), ..Default::default() }
    }

    #[test]
    fn permissions_follow_the_ticket() {
        let c = control_permissions(&ticket("control", "both", "both", 10));
        assert!(on(&c, Permission::keyboard) && on(&c, Permission::clipboard) && on(&c, Permission::file));
        for p in [Permission::audio, Permission::terminal, Permission::tunnel, Permission::camera, Permission::restart, Permission::remote_printer] {
            assert!(!on(&c, p), "{p:?} must be off");
        }
        let v = control_permissions(&ticket("view", "off", "off", 0));
        assert!(!on(&v, Permission::keyboard) && !on(&v, Permission::clipboard) && !on(&v, Permission::file));
        let f = control_permissions(&ticket("files", "down", "off", 10));
        assert!(!on(&f, Permission::keyboard) && on(&f, Permission::file));
        let nf = control_permissions(&ticket("control", "off", "off", 0));
        assert!(on(&nf, Permission::keyboard) && !on(&nf, Permission::file) && !on(&nf, Permission::clipboard));
    }

    #[test]
    fn connection_kinds() {
        assert!(kind_allowed(&ticket("files", "both", "off", 1), true, false).is_ok());
        assert!(kind_allowed(&ticket("control", "both", "off", 1), false, false).is_ok());
        assert!(kind_allowed(&ticket("view", "off", "off", 0), false, false).is_ok());
        assert!(kind_allowed(&ticket("control", "both", "off", 1), true, false).is_err());
        assert!(kind_allowed(&ticket("files", "both", "off", 1), false, false).is_err());
        assert!(kind_allowed(&ticket("control", "both", "off", 1), false, true).is_err());
    }

    #[test]
    fn the_shelf_is_the_only_door() {
        let home = std::env::temp_dir().join(format!("desk-host-test-{}", std::process::id()));
        std::fs::create_dir_all(home.join("Downloads")).unwrap();
        std::fs::create_dir_all(home.join("Documents")).unwrap();
        std::env::set_var("HOME", &home);
        let shelf = home.join("Desk Shelf");
        let s = |p: &Path| p.to_string_lossy().to_string();
        let both = ticket("control", "both", "off", 1);
        let up_only = ticket("control", "up", "off", 1);
        let none = ticket("control", "off", "off", 1);
        let read = |p: String| fa(file_action::Union::ReadDir(ReadDir { path: p, ..Default::default() }));

        // listing
        assert!(check_file_action(&both, &read(s(&shelf))).is_ok(), "Shelf is created and listable");
        assert!(check_file_action(&both, &read(s(&home.join("Downloads")))).is_ok());
        assert!(check_file_action(&both, &read(s(&home.join("Documents")))).is_err());
        assert!(check_file_action(&both, &read("/etc".into())).is_err());
        assert!(check_file_action(&both, &read(s(&shelf.join("..")))).is_err(), "no ../ escape");
        assert!(check_file_action(&none, &read(s(&shelf))).is_err(), "files off");

        // Mac → operator
        std::fs::write(shelf.join("small.pdf"), vec![0u8; 1000]).unwrap();
        std::fs::write(shelf.join("big.bin"), vec![0u8; 2 * 1024 * 1024]).unwrap();
        std::fs::write(home.join("Documents/secret.txt"), b"x").unwrap();
        let send = |p: String| fa(file_action::Union::Send(FileTransferSendRequest { path: p, ..Default::default() }));
        assert!(check_file_action(&both, &send(s(&shelf.join("small.pdf")))).is_ok());
        assert!(check_file_action(&both, &send(s(&shelf.join("big.bin")))).is_err(), "over max_mb");
        assert!(check_file_action(&both, &send(s(&home.join("Documents/secret.txt")))).is_err());
        assert!(check_file_action(&up_only, &send(s(&shelf.join("small.pdf")))).is_err(), "down is off");
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(home.join("Documents"), shelf.join("link")).unwrap();
            assert!(check_file_action(&both, &send(s(&shelf.join("link/secret.txt")))).is_err(), "symlink out of the Shelf");
        }

        // operator → Mac
        let recv = |p: String, size: u64| {
            fa(file_action::Union::Receive(FileTransferReceiveRequest {
                path: p,
                files: vec![FileEntry { name: "a.step".into(), size, ..Default::default() }],
                ..Default::default()
            }))
        };
        assert!(check_file_action(&up_only, &recv(s(&shelf), 1000)).is_ok());
        assert!(check_file_action(&up_only, &recv(s(&shelf), 5 * 1024 * 1024)).is_err(), "over max_mb");
        assert!(check_file_action(&up_only, &recv(s(&home.join("Documents")), 10)).is_err());
        // sizes that would wrap to something small when added
        let wrap = fa(file_action::Union::Receive(FileTransferReceiveRequest {
            path: s(&shelf),
            files: vec![
                FileEntry { name: "a".into(), size: u64::MAX, ..Default::default() },
                FileEntry { name: "b".into(), size: 2, ..Default::default() },
            ],
            ..Default::default()
        }));
        assert!(check_file_action(&up_only, &wrap).is_err(), "wrapped total");
        let bad = fa(file_action::Union::Receive(FileTransferReceiveRequest {
            path: s(&shelf),
            files: vec![FileEntry { name: "../../x".into(), size: 1, ..Default::default() }],
            ..Default::default()
        }));
        assert!(check_file_action(&up_only, &bad).is_err(), "../ in a file name");

        // rename can't move things out
        let ren = |name: &str| fa(file_action::Union::Rename(FileRename { path: s(&shelf.join("small.pdf")), new_name: name.into(), ..Default::default() }));
        assert!(check_file_action(&both, &ren("renamed.pdf")).is_ok());
        assert!(check_file_action(&both, &ren("../Documents/x.pdf")).is_err());

        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn only_server_and_tray_are_stopped() {
        assert!(other_server_arg("--server") && other_server_arg("--tray"));
        assert!(!other_server_arg("") && !other_server_arg("--cm") && !other_server_arg("--service"));
    }

    #[test]
    fn route_by_address_tells_lan_from_internet() {
        let r = |a: &str| route_by_address(a.parse().unwrap());
        assert_eq!((r("192.168.1.20"), r("10.0.0.5"), r("172.16.3.1"), r("fe80::1")), ("lan", "lan", "lan", "lan"));
        assert_eq!((r("8.8.8.8"), r("2001:db8::1")), ("p2p", "p2p"));
        let peer: std::net::SocketAddr = "203.0.113.7:5000".parse().unwrap();
        relayed(peer);
        assert_eq!(route_of(peer), "relay");
        assert_eq!(route_of(peer), "p2p", "a relay mark is used once");
    }
}
