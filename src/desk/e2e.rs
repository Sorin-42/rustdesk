//! The whole chain with the real binaries: this app's operator code ↔ desk-api ↔ desk-agent ↔
//! this app's host checks. Ignored by default; desk-gateway/client-fork/e2e.sh builds the
//! binaries, compiles this with matching DESK_* values and runs it.

use base::message_proto::LoginRequest;
use desk_auth::{Mode, Perm};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};

struct KillOnDrop(Child);
impl Drop for KillOnDrop {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn var(k: &str) -> PathBuf {
    PathBuf::from(std::env::var(k).unwrap_or_else(|_| panic!("{k} is not set: run desk-gateway/client-fork/e2e.sh")))
}

fn wait_for(what: &str, secs: u64, mut f: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while Instant::now() < end {
        if f() {
            return;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    panic!("timed out waiting for {what}");
}

fn app(method: &str, args: Value) -> Value {
    let v: Value = serde_json::from_str(&super::operator::call_json(method, &args.to_string())).unwrap();
    v
}

fn last_code(vm: &Path) -> String {
    let text = std::fs::read_to_string(vm.join("outbox.jsonl")).unwrap_or_default();
    text.lines()
        .rev()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .find(|v| v["kind"] == "code" || v["kind"] == "email")
        .and_then(|v| match v["data"]["code"].as_str() {
            Some(c) => Some(c.to_owned()),
            // emailed codes (the default): "EntroDesk code: 123456 (5 min) / 验证码"
            None => v["data"]["subject"].as_str()?.split(|c: char| !c.is_ascii_digit()).find(|w| w.len() == 6).map(str::to_owned),
        })
        .expect("a code in the outbox")
}

#[test]
#[ignore]
fn operator_mediator_agent_host() {
    let bin = var("DESK_E2E_BIN");
    let vm = var("DESK_E2E_VM");
    let state = super::host::state_dir();
    // Nothing about the server is built in: the app is told the address, like a person would.
    let api = std::env::var("DESK_E2E_API").expect("DESK_E2E_API");
    let port: u16 = api.rsplit(':').next().unwrap().trim_end_matches('/').parse().unwrap();
    let ctl = |args: &[&str]| -> Value {
        let out = Command::new(bin.join("deskctl")).arg("--data").arg(&vm).args(args).output().unwrap();
        assert!(out.status.success(), "deskctl {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        serde_json::from_slice(&out.stdout).unwrap_or_else(|_| Value::String(String::from_utf8_lossy(&out.stdout).into()))
    };

    // ---- the mediator (console notifier = the Telegram placeholder)
    let _api = KillOnDrop(
        Command::new(bin.join("desk-api"))
            .arg("--data")
            .arg(&vm)
            .env("DESK_LISTEN", format!("127.0.0.1:{port}"))
            .env("DESK_PUBLIC_URL", &api)
            .env("DESK_RENDEZVOUS_SERVER", "rd.e2e.example")
            .spawn()
            .unwrap(),
    );
    wait_for("desk-api", 15, || std::net::TcpStream::connect(("127.0.0.1", port)).is_ok());

    // ---- the server address, entered at run time; the answer must carry K1's signature
    hbb_common::config::LocalConfig::set_option("desk-api-url".into(), String::new());
    let bad = app("set_server", json!({"url": "http://127.0.0.1:9"}));
    assert_eq!(bad["ok"], false, "nothing listening there: {bad}");
    let r = app("set_server", json!({"url": format!("{api}/")}));
    assert_eq!(r["ok"], true, "{r}");
    assert_eq!(r["api_url"], api.as_str());
    assert_eq!(super::operator::api_url(), api);
    assert_eq!(hbb_common::config::Config::get_option("custom-rendezvous-server"), "rd.e2e.example", "hbbs from the signed answer");
    assert!(super::operator::saved_server().is_some(), "kept with its signature");

    // ---- operator: invite → enroll (UI-01) → owner approves → code (UI-03) → trusted
    app("reset_local", json!({}));
    assert_eq!(app("status", json!({}))["state"], "unenrolled");
    let invite = ctl(&["invite", "alice", "--email=alice@example.com"]);
    let r = app("enroll", json!({"invite": invite["code"], "name": "e2e laptop"}));
    assert_eq!(r["ok"], true, "{r}");
    assert_eq!(app("status", json!({}))["state"], "pending");
    assert_eq!(app("enroll", json!({"invite": "WRONGWRONG", "name": "x"}))["ok"], false);
    ctl(&["approve", r["enroll_id"].as_str().unwrap()]);
    assert_eq!(app("enroll_status", json!({}))["status"], "approved");
    let s = app("verify_start", json!({}));
    assert_eq!(s["ok"], true, "{s}");
    assert_eq!(app("status", json!({}))["state"], "untrusted", "a code was sent: the code step shows, not the wait");
    let bad = app("verify_finish", json!({"code": "000000"}));
    assert_eq!(bad["ok"], false, "a wrong code is refused");
    let code = last_code(&vm);
    let r = app("verify_finish", json!({"code": code}));
    assert_eq!(r["ok"], true, "{r}");
    let st = app("session", json!({}));
    assert_eq!(st["state"], "trusted", "{st}");
    assert_eq!(st["operator"]["name"], "alice");
    assert_eq!(app("hosts", json!({}))["hosts"], json!([]));

    // ---- a shared Mac: addhost → desk-agent enroll → agent running
    let mut rid = hbb_common::config::Config::get_id();
    if rid.len() < 6 {
        // a fresh config where the MAC address can't be read gives "0": use a real-looking ID
        rid = format!("{}", 100_000_000 + std::process::id() % 800_000_000);
        hbb_common::config::Config::set_id(&rid);
    }
    let add = ctl(&["addhost", "mac-01", "shared"]);
    let k1 = std::fs::read_to_string(vm.join("k1.pub")).unwrap();
    let out = Command::new(bin.join("desk-agent"))
        .env("DESK_STATE_DIR", &state)
        .args(["enroll", "--name", "mac-01", "--rustdesk-id", &rid, "--api", &api, "--k1", k1.trim(), "--code", add["code"].as_str().unwrap()])
        .output()
        .unwrap();
    assert!(out.status.success(), "desk-agent enroll ({rid:?}): {}", String::from_utf8_lossy(&out.stderr));
    // faster loops for the test
    let toml_path = state.join("agent.toml");
    let t = std::fs::read_to_string(&toml_path).unwrap();
    let t = t.replace("heartbeat_secs = 30", "heartbeat_secs = 1").replace("lease_secs = 60", "lease_secs = 1");
    std::fs::write(&toml_path, t).unwrap();
    let _agent = KillOnDrop(
        Command::new(bin.join("desk-agent")).env("DESK_STATE_DIR", &state).env("DESK_AGENT_TICK_MS", "200").env("DESK_OPS_HOME", state.join("ops-home")).arg("run").spawn().unwrap(),
    );
    wait_for("host_config.json", 15, || state.join("host_config.json").exists());
    wait_for("host ready in the app", 15, || app("hosts", json!({}))["hosts"][0]["status"] == "ready");

    // ---- ticket from the app, login proof, the Mac's checks (R-MW-1, R-MW-8)
    let ticket = super::operator::ticket_for(&rid, "control").expect("ticket");
    let challenge = "e2e-challenge-1";
    let lr = LoginRequest { desk_ticket: ticket.clone(), desk_sig: super::operator::sign_login(&ticket, challenge).into(), ..Default::default() };
    let t = super::host::verify_login(&lr, challenge).expect("the Mac accepts the ticket");
    assert_eq!((t.perm, t.mode), (Perm::Control, Mode::Shared));
    assert!(super::host::verify_login(&lr, challenge).is_err(), "single use");
    let other = LoginRequest { desk_ticket: ticket.clone(), desk_sig: super::operator::sign_login(&ticket, "other").into(), ..Default::default() };
    assert!(super::host::verify_login(&other, challenge).is_err(), "proof bound to the challenge");
    assert!(super::host::verify_login(&LoginRequest::default(), challenge).is_err(), "no ticket, no login");
    // files tickets: only for the holder (the app just took the Mac)
    let ft = super::operator::ticket_for(&rid, "files").expect("files ticket for the holder");
    let lrf = LoginRequest { desk_ticket: ft.clone(), desk_sig: super::operator::sign_login(&ft, challenge).into(), ..Default::default() };
    assert_eq!(super::host::verify_login(&lrf, challenge).unwrap().perm, Perm::Files);

    // ---- the session runs; the owner revokes alice → agent → terminate marker → session ends
    super::host::session_started(&t, "lan");
    wait_for("hosts shows the Mac busy", 15, || app("hosts", json!({}))["hosts"][0]["busy_is_me"] == true);
    assert!(super::host::should_end(&t, std::time::Instant::now()).is_none());
    ctl(&["revoke", "alice"]);
    wait_for("terminate marker", 15, || super::host::should_end(&t, std::time::Instant::now()).is_some());
    super::host::session_ended(&t.jti);
    // the app learns it was removed
    super::operator::forget_session();
    let st = app("session", json!({}));
    assert_eq!(st["ok"], false, "{st}");
    assert_eq!(app("status", json!({}))["state"], "revoked");
}
