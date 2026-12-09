//! Operator build: device key, enrollment, monthly code, access token, tickets (X1), login proof.
//!
//! Storage (RustDesk config dir, mode 0600): `desk_device.key` (P-256, software for now — the
//! mediator then grants `trust_days_soft`), `desk_state.json` (device id, device credential,
//! trust expiry). TODO(hardware key): move the key into the Secure Enclave / TPM.

use super::API_URL;
use hbb_common::config::Config;
use hbb_common::log;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Mutex;

#[derive(Default, Clone, serde::Serialize, serde::Deserialize)]
struct State {
    #[serde(default)]
    device_id: String,
    #[serde(default)]
    enroll_id: String,
    #[serde(default)]
    link: String,
    #[serde(default)]
    dc: String,
    #[serde(default)]
    trusted_until: i64,
    #[serde(default)]
    challenge_id: String,
    #[serde(default)]
    revoked: bool,
    /// Chosen at sign-up (or later, once); the address is username@<mail domain>.
    #[serde(default)]
    username: String,
    #[serde(default)]
    address: String,
}

struct Session {
    token: String,
    expires: i64,
    info: Value,
}

static SESSION: Mutex<Option<Session>> = Mutex::new(None);

/// Drop the cached access token (the next call renews it with the device credential).
pub fn forget_session() {
    *SESSION.lock().unwrap() = None;
}
static LOCK: Mutex<()> = Mutex::new(());

fn dir() -> PathBuf {
    Config::path("")
}
fn key_path() -> PathBuf {
    dir().join("desk_device.key")
}
fn state_path() -> PathBuf {
    dir().join("desk_state.json")
}
/// The mediator's last signed `GET /v1/config` answer, kept with its signature.
fn server_path() -> PathBuf {
    dir().join("desk_server.json")
}

fn write_private(path: &PathBuf, data: &[u8]) -> Result<(), String> {
    if let Some(d) = path.parent() {
        let _ = std::fs::create_dir_all(d); // a fresh install may not have its config folder yet
    }
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, data).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp, path).map_err(|e| e.to_string())
}

fn load_state() -> State {
    std::fs::read(state_path()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}
fn save_state(s: &State) -> Result<(), String> {
    write_private(&state_path(), &serde_json::to_vec(s).unwrap())
}

fn device_key() -> Result<desk_auth::SoftKey, String> {
    if let Ok(h) = std::fs::read_to_string(key_path()) {
        if let Ok(raw) = hex::decode(h.trim()) {
            return desk_auth::SoftKey::from_bytes(&raw).map_err(|e| e.to_string());
        }
    }
    let k = desk_auth::SoftKey::generate();
    write_private(&key_path(), hex::encode(k.to_bytes()).as_bytes())?;
    Ok(k)
}

/// Wipe the key and state (revoked, or "sign out of this computer").
fn wipe() {
    let _ = std::fs::remove_file(key_path());
    let _ = std::fs::remove_file(state_path());
    *SESSION.lock().unwrap() = None;
}

#[derive(Debug)]
pub struct ApiErr {
    pub status: u16,
    pub error: String,
    pub message: String,
    pub body: Value,
}

impl ApiErr {
    fn local(error: &str, message: &str) -> Self {
        ApiErr { status: 0, error: error.into(), message: message.into(), body: Value::Null }
    }
    pub fn to_json(&self) -> Value {
        let mut v = if self.body.is_object() { self.body.clone() } else { json!({}) };
        v["ok"] = false.into();
        v["status"] = self.status.into();
        v["error"] = self.error.clone().into();
        if v["message"].is_null() {
            v["message"] = self.message.clone().into();
        }
        v
    }
}

/// The mediator's address: what the person entered (or the mediator announced, signed), else the
/// optional address built in with DESK_API_URL. Nothing else about the server is built in.
pub(crate) fn api_url() -> String {
    let saved = hbb_common::config::LocalConfig::get_option("desk-api-url");
    if !saved.is_empty() {
        return saved;
    }
    API_URL.unwrap_or("").trim_end_matches('/').to_owned()
}

fn normalize_url(u: &str) -> String {
    let u = u.trim().trim_end_matches('/');
    if u.is_empty() || u.starts_with("https://") || u.starts_with("http://") {
        u.to_owned()
    } else {
        format!("https://{u}")
    }
}

/// Plain http is accepted only for a server on this computer or the local network (the dev
/// stack); everywhere else the address must be https. Answers are K1-signed either way, so this
/// is about privacy, not trust.
fn local_http(base: &str) -> bool {
    let rest = base.trim_start_matches("http://");
    let auth = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = if let Some(h) = auth.strip_prefix('[') {
        h.split(']').next().unwrap_or("")
    } else {
        auth.rsplit_once(':').map(|(h, _)| h).unwrap_or(auth)
    };
    if host.eq_ignore_ascii_case("localhost") || host.to_ascii_lowercase().ends_with(".local") {
        return true;
    }
    match host.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(ip)) => ip.is_loopback() || ip.is_private() || ip.is_link_local(),
        Ok(std::net::IpAddr::V6(ip)) => ip.is_loopback() || (ip.segments()[0] & 0xfe00) == 0xfc00,
        Err(_) => false,
    }
}

/// `GET {base}/v1/config`: where hbbs/hbbr are, their key, the update feed, and the mediator's
/// own canonical address. Accepted only with a valid K1 signature over our fresh nonce, so a
/// mistyped or hostile address can't hand the app a fake server.
fn fetch_server(base: &str, keys: &desk_auth::KeySet) -> Result<Value, ApiErr> {
    let nonce = desk_auth::b64u(&hbb_common::rand::random::<[u8; 18]>());
    let http = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(15))
        .build()
        .map_err(|e| ApiErr::local("network", &e.to_string()))?;
    let resp = http
        .get(format!("{base}/v1/config"))
        .header("desk-nonce", &nonce)
        .send()
        .map_err(|e| ApiErr::local("network", &e.to_string()))?;
    let status = resp.status().as_u16();
    let kid = resp.headers().get("desk-kid").and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
    let sig = resp.headers().get("desk-resp-sig").and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
    let bytes = resp.bytes().map_err(|e| ApiErr::local("network", &e.to_string()))?;
    if status != 200 || desk_auth::verify_response(keys, &kid, status, &nonce, &bytes, &sig).is_err() {
        return Err(ApiErr::local("not_desk", "that address doesn't answer as your server"));
    }
    let body: Value = serde_json::from_slice(&bytes).map_err(|_| ApiErr::local("not_desk", "unreadable answer"))?;
    let rec = json!({"base": base, "nonce": nonce, "kid": kid, "sig": sig, "body": String::from_utf8_lossy(&bytes)});
    let _ = write_private(&server_path(), rec.to_string().as_bytes());
    Ok(body)
}

/// The saved signed answer, checked again (so an edited file is ignored).
pub fn saved_server() -> Option<Value> {
    let keys = super::k1()?;
    let rec: Value = serde_json::from_slice(&std::fs::read(server_path()).ok()?).ok()?;
    let body = rec["body"].as_str()?;
    desk_auth::verify_response(&keys, rec["kid"].as_str()?, 200, rec["nonce"].as_str()?, body.as_bytes(), rec["sig"].as_str()?).ok()?;
    serde_json::from_str(body).ok()
}

/// The key as people paste it: `kid:b64url[,…]`, or the whole `k1.pub` file / `deskctl init`
/// output (any line that parses, `#` comments and blank lines skipped).
fn normalize_key(k: &str) -> String {
    k.lines()
        .map(|l| l.trim().trim_start_matches("DESK_K1_KEYS=").trim_matches('"').trim())
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        // a whole line `kid:b64,…`, else its last word (`K1 public key: kid:b64`)
        .filter_map(|l| [l, l.split_whitespace().last().unwrap_or("")].into_iter().find(|c| desk_auth::KeySet::parse(c).is_ok()))
        .collect::<Vec<_>>()
        .join(",")
}

/// Use the mediator at `url` from now on (typed by the person, or after a domain move).
/// `key`: the mediator's public key, for builds without one built in. Kept only if the server
/// answers with a signature that verifies under it (so a typo can't be saved).
pub fn set_server(url: &str, key: &str) -> Result<Value, ApiErr> {
    let base = normalize_url(url);
    if base.is_empty() {
        return Err(ApiErr::local("bad_url", "enter your server address"));
    }
    let entered = if super::k1_built_in().is_some() || key.trim().is_empty() { String::new() } else { normalize_key(key) };
    if super::k1_built_in().is_none() && !key.trim().is_empty() && entered.is_empty() {
        return Err(ApiErr::local("bad_key", "that isn't a server public key"));
    }
    if base.starts_with("http://") && !local_http(&base) {
        return Err(ApiErr::local("bad_url", "the server address must start with https://"));
    }
    // Once this computer is signed up, the server key it trusts is fixed: a new address must
    // answer with the same key (the build's own, or the one saved at sign-up).
    if !entered.is_empty() && !load_state().device_id.is_empty() {
        let saved = hbb_common::config::LocalConfig::get_option(super::K1_OPTION);
        if !saved.is_empty() && saved != entered {
            return Err(ApiErr::local("bad_key", "this computer is signed up with another server key; cancel the sign-up first"));
        }
    }
    let keys = if entered.is_empty() {
        super::k1().ok_or_else(|| ApiErr::local("no_key", "enter your server's public key"))?
    } else {
        desk_auth::KeySet::parse(&entered).map_err(|_| ApiErr::local("bad_key", "that isn't a server public key"))?
    };
    let info = fetch_server(&base, &keys)?;
    if !entered.is_empty() {
        hbb_common::config::LocalConfig::set_option(super::K1_OPTION.into(), entered);
    }
    // The mediator names its own canonical address; follow it if it differs (it's signed).
    let canonical = info["api_url"].as_str().map(normalize_url).filter(|u| !u.is_empty()).unwrap_or(base);
    hbb_common::config::LocalConfig::set_option("desk-api-url".into(), canonical.clone());
    super::apply_server(&info);
    forget_session();
    Ok(json!({"api_url": canonical, "server": info}))
}

/// After each new session: ask again, follow a move the mediator announces.
fn refresh_server() {
    let base = api_url();
    if base.is_empty() {
        return;
    }
    let Some(keys) = super::k1() else { return };
    match fetch_server(&base, &keys) {
        Ok(info) => {
            if let Some(u) = info["api_url"].as_str().map(normalize_url).filter(|u| !u.is_empty() && *u != base) {
                log::warn!("Desk: the mediator moved to {u}");
                hbb_common::config::LocalConfig::set_option("desk-api-url".into(), u);
            }
            super::apply_server(&info);
        }
        Err(e) => log::warn!("Desk: server info: {}", e.message),
    }
}

/// Signed request; every response must carry a valid K1 signature (R-UI-3).
fn call(method: &str, path: &str, body: Option<&Value>, who: &str, bearer: Option<&str>) -> Result<Value, ApiErr> {
    let keys = super::k1().ok_or_else(|| ApiErr::local("not_configured", "this build has no mediator keys"))?;
    let base = api_url();
    if base.is_empty() {
        return Err(ApiErr::local("no_server", "enter your server address"));
    }
    let key = device_key().map_err(|e| ApiErr::local("key", &e))?;
    let raw = body.map(|b| serde_json::to_vec(b).unwrap()).unwrap_or_default();
    let (ts, nonce, sig) = desk_auth::sign_request(&key, method, path, &raw, desk_auth::now());
    let http = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(20))
        .build()
        .map_err(|e| ApiErr::local("network", &e.to_string()))?;
    let mut req = if method == "GET" { http.get(format!("{base}{path}")) } else { http.post(format!("{base}{path}")).header("content-type", "application/json").body(raw) };
    req = req.header("desk-device", who).header("desk-ts", ts).header("desk-nonce", &nonce).header("desk-sig", sig);
    if let Some(b) = bearer {
        req = req.header("authorization", format!("Bearer {b}"));
    }
    let res = req.send().map_err(|e| ApiErr::local("network", &format!("{e}")))?;
    let status = res.status().as_u16();
    let kid = res.headers().get("desk-kid").and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
    let rsig = res.headers().get("desk-resp-sig").and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
    let bytes = res.bytes().map_err(|e| ApiErr::local("network", &e.to_string()))?;
    if desk_auth::verify_response(&keys, &kid, status, &nonce, &bytes, &rsig).is_err() {
        // Captive portal, TLS-intercepting proxy or a tampered response (UI-08): refuse.
        return Err(ApiErr::local("unsigned", "the server's answer wasn't signed by your server; check your network"));
    }
    let v: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    if (200..300).contains(&status) {
        Ok(v)
    } else {
        let error = v["error"].as_str().unwrap_or("error").to_owned();
        if error == "revoked" {
            wipe(); // UI-06: credential and key wiped
        }
        // This computer's device is gone on the server (its person or the device was deleted):
        // nothing to wait for or verify, so forget the sign-up and go back to the sign-up screen.
        if error == "unknown_device" && who.starts_with("dev_") {
            wipe();
        }
        if error == "clock_skew" {
            return Err(ApiErr { status, error, message: "Your computer's clock is off. Fix it and try again. / 请检查系统时间。".into(), body: v });
        }
        Err(ApiErr { status, message: v["message"].as_str().unwrap_or("").to_owned(), error, body: v })
    }
}

/// The key that was entered in the app (empty when it's built in), for showing it again.
fn key_text() -> String {
    if super::k1_built_in().is_some() {
        return String::new();
    }
    hbb_common::config::LocalConfig::get_option(super::K1_OPTION)
}

fn device_name() -> String {
    crate::common::hostname()
}

// ------------------------------------------------------------------ flows (S1–S6)
pub fn status() -> Value {
    let st = load_state();
    let now = desk_auth::now();
    let state = if st.revoked {
        "revoked"
    } else if st.device_id.is_empty() {
        "unenrolled"
    } else if st.dc.is_empty() {
        if st.trusted_until == 0 && !st.enroll_id.is_empty() && st.challenge_id.is_empty() { "pending" } else { "untrusted" }
    } else if st.trusted_until <= now {
        "untrusted"
    } else {
        "trusted"
    };
    let info = SESSION.lock().unwrap().as_ref().map(|s| s.info.clone()).unwrap_or(Value::Null);
    let username = info["operator"]["username"].as_str().map(str::to_owned).unwrap_or(st.username.clone());
    let address = info["operator"]["address"].as_str().map(str::to_owned).unwrap_or(st.address.clone());
    let mail_domain = saved_server().and_then(|s| s["mail_domain"].as_str().map(str::to_owned)).unwrap_or_default();
    json!({"ok": true, "state": state, "username": username, "address": address, "mail_domain": mail_domain, "device_name": device_name(), "device_id": st.device_id, "trusted_until": st.trusted_until,
           "days_left": ((st.trusted_until - now) / 86400).max(0), "link": st.link, "device_name": device_name(),
           "hw_backed": false, "role": super::role(), "api": api_url(), "api_built_in": API_URL.unwrap_or(""), "k1_built_in": super::k1_built_in().is_some(), "k1": key_text(), "source_url": super::SOURCE_URL, "operator": info["operator"].clone(), "caps": info["caps"].clone(),
           "min_version": info["min_version"].clone(), "version": crate::VERSION})
}

/// Join with an invite. `username` (sign-up): the server reserves it; depending on the owner's
/// setting the device is usable at once (`status: approved`) or waits for approval (`pending`).
pub fn enroll(invite: &str, name: &str, username: &str) -> Result<Value, ApiErr> {
    let _g = LOCK.lock().unwrap();
    let key = device_key().map_err(|e| ApiErr::local("key", &e))?;
    let name = if name.trim().is_empty() { device_name() } else { name.trim().to_owned() };
    let platform = hbb_common::whoami::platform().to_string().to_lowercase();
    let mut body = json!({"invite": invite, "device_pub": key.public_b64(), "platform": platform, "name": name, "hw_backed": false});
    if !username.trim().is_empty() {
        body["username"] = username.trim().to_lowercase().into();
    }
    let v = call("POST", "/v1/enroll", Some(&body), "new", None)?;
    let st = State {
        device_id: v["device_id"].as_str().unwrap_or("").into(),
        enroll_id: v["enroll_id"].as_str().unwrap_or("").into(),
        link: v["link"].as_str().unwrap_or("").into(),
        username: v["username"].as_str().unwrap_or("").into(),
        address: v["address"].as_str().unwrap_or("").into(),
        ..Default::default()
    };
    save_state(&st).map_err(|e| ApiErr::local("storage", &e))?;
    Ok(v)
}

/// Sign-up screen, as the person types: is this username free (needs the invite code)?
pub fn username_check(invite: &str, username: &str) -> Result<Value, ApiErr> {
    let key = device_key().map_err(|e| ApiErr::local("key", &e))?;
    let body = json!({"invite": invite, "username": username.trim(), "device_pub": key.public_b64()});
    call("POST", "/v1/username/check", Some(&body), "new", None)
}

/// People enrolled before usernames: choose one, once.
pub fn set_username(username: &str) -> Result<Value, ApiErr> {
    let mut st = load_state();
    let v = call("POST", "/v1/username", Some(&json!({"username": username.trim().to_lowercase()})), &st.device_id, None)?;
    st.username = v["username"].as_str().unwrap_or("").into();
    st.address = v["address"].as_str().unwrap_or("").into();
    save_state(&st).map_err(|e| ApiErr::local("storage", &e))?;
    forget_session();
    Ok(v)
}

pub fn enroll_status() -> Result<Value, ApiErr> {
    let st = load_state();
    let v = call("GET", &format!("/v1/enroll/{}", st.enroll_id), None, &st.device_id, None).map_err(|e| {
        if e.error == "unknown_enrollment" {
            wipe();
        }
        e
    })?;
    if v["status"] == "denied" {
        wipe();
    }
    Ok(v)
}

pub fn verify_start() -> Result<Value, ApiErr> {
    let mut st = load_state();
    let v = call("POST", "/v1/verify/start", Some(&json!({})), &st.device_id, None)?;
    if let Some(dc) = v["dc"].as_str() {
        // (servers before one-time codes for everyone could answer with the credential directly)
        st.dc = dc.into();
        st.trusted_until = v["trusted_until"].as_i64().unwrap_or(0);
        st.challenge_id.clear();
        save_state(&st).map_err(|e| ApiErr::local("storage", &e))?;
        *SESSION.lock().unwrap() = None;
        return Ok(json!({"ok": true, "verified": true, "trusted_until": st.trusted_until}));
    }
    st.challenge_id = v["challenge_id"].as_str().unwrap_or("").into();
    save_state(&st).map_err(|e| ApiErr::local("storage", &e))?;
    Ok(v)
}

pub fn verify_finish(code: &str) -> Result<Value, ApiErr> {
    let mut st = load_state();
    let v = call("POST", "/v1/verify/finish", Some(&json!({"challenge_id": st.challenge_id, "code": code})), &st.device_id, None)?;
    st.dc = v["dc"].as_str().unwrap_or("").into();
    st.trusted_until = v["trusted_until"].as_i64().unwrap_or(0);
    st.challenge_id.clear();
    save_state(&st).map_err(|e| ApiErr::local("storage", &e))?;
    *SESSION.lock().unwrap() = None;
    Ok(json!({"ok": true, "trusted_until": st.trusted_until}))
}

/// Access token (15 min), silently renewed with the device credential (R-UI-1).
pub fn ensure_session() -> Result<String, ApiErr> {
    let now = desk_auth::now();
    if let Some(s) = SESSION.lock().unwrap().as_ref() {
        if s.expires > now + 30 {
            return Ok(s.token.clone());
        }
    }
    let _g = LOCK.lock().unwrap();
    let mut st = load_state();
    if st.dc.is_empty() {
        return Err(ApiErr::local("untrusted", "verify this computer with a code first"));
    }
    match call("POST", "/v1/session", Some(&json!({"dc": st.dc})), &st.device_id, None) {
        Ok(v) => {
            let token = v["access_token"].as_str().unwrap_or("").to_owned();
            if let Some(until) = v["trusted_until"].as_i64() {
                st.trusted_until = until; // renewed silently for people who verify without a code
            }
            st.username = v["operator"]["username"].as_str().unwrap_or("").into();
            st.address = v["operator"]["address"].as_str().unwrap_or("").into();
            let _ = save_state(&st);
            *SESSION.lock().unwrap() = Some(Session { token: token.clone(), expires: now + v["expires_in"].as_i64().unwrap_or(900), info: v });
            refresh_server();
            Ok(token)
        }
        Err(e) => {
            if e.error == "expired" || e.error == "unknown" {
                st.dc.clear(); // day 30: back to the code screen (UI-05)
                let _ = save_state(&st);
            }
            if e.error == "revoked" || e.error == "lockdown" {
                st.revoked = true;
                let _ = save_state(&st);
            }
            Err(e)
        }
    }
}

fn authed(method: &str, path: &str, body: Option<&Value>) -> Result<Value, ApiErr> {
    let token = ensure_session()?;
    let st = load_state();
    match call(method, path, body, &st.device_id, Some(&token)) {
        Err(e) if e.error == "token_expired" => {
            *SESSION.lock().unwrap() = None;
            let token = ensure_session()?;
            call(method, path, body, &st.device_id, Some(&token))
        }
        r => r,
    }
}

pub fn hosts() -> Result<Value, ApiErr> {
    authed("GET", "/v1/hosts", None)
}

pub fn notify(host_id: &str) -> Result<Value, ApiErr> {
    authed("POST", &format!("/v1/hosts/{host_id}/notify"), Some(&json!({})))
}

pub fn signout() -> Result<Value, ApiErr> {
    let st = load_state();
    let r = call("POST", "/v1/signout", Some(&json!({})), &st.device_id, None);
    wipe();
    r.or(Ok(json!({"ok": true})))
}

/// A fresh 60-second ticket for `rustdesk_id` (control | view | files). Called by the session
/// io_loop right before every connection attempt (tickets are single-use on the Mac).
pub fn ticket_for(rustdesk_id: &str, perm: &str) -> Result<String, String> {
    let v = authed("POST", "/v1/tickets", Some(&json!({"rustdesk_id": rustdesk_id, "perm": perm}))).map_err(|e| user_message(&e))?;
    v["ticket"].as_str().map(str::to_owned).ok_or_else(|| "Desk: no ticket in the answer".into())
}

/// `desk_sig` for the host's challenge (PROTOCOL.md).
pub fn sign_login(ticket: &str, challenge: &str) -> Vec<u8> {
    match device_key() {
        Ok(k) => desk_auth::sign_login(&k, ticket, challenge).unwrap_or_default(),
        Err(_) => Vec::new(),
    }
}

pub fn user_message(e: &ApiErr) -> String {
    let app = super::APP_NAME;
    match e.error.as_str() {
        "busy" => format!("In use by {}. / {} 正在使用。", e.body["busy_by"].as_str().unwrap_or("someone"), e.body["busy_by"].as_str().unwrap_or("")),
        "offline" => "This Mac is offline. / 此 Mac 离线。".into(),
        "getting_ready" => "This Mac is getting ready for the next person; try again in a few seconds. / 正在准备中，请稍后重试。".into(),
        "needs_wipe" => "This Mac is being reassigned. / 此 Mac 正在重新分配。".into(),
        "not_holding" => "Open a screen session first; the Shelf works during your session. / 请先连接屏幕，Shelf 仅在会话中可用。".into(),
        "no_server" | "bad_url" => format!("Enter your {app} server address. / 请输入 {app} 服务器地址。"),
        "no_key" => format!("Enter your {app} server's public key. / 请输入 {app} 服务器公钥。"),
        "bad_key" => "That isn't a server public key. It looks like med-2026-12:AbC… / 公钥格式不对，应类似 med-2026-12:AbC…".into(),
        "not_configured" => format!("Enter your {app} server address and public key. / 请输入 {app} 服务器地址和公钥。"),
        "not_desk" => format!("That address doesn't answer as your {app} server, or the public key doesn't match. Check both and try again. / 该地址不是你的 {app} 服务器，或公钥不匹配，请检查后重试。"),
        "not_allowed" => "This Mac isn't available to you. / 你无权使用此 Mac。".into(),
        "bad_username" => "Usernames are 3-32 letters, digits, dots, dashes or underscores. / 用户名为 3-32 位字母、数字、点、短横线或下划线。".into(),
        "username_taken" => "That username is taken; choose another. / 该用户名已被占用，请换一个。".into(),
        "username_set" => format!("You already have the username {}. / 你已有用户名 {}。", e.body["current"].as_str().unwrap_or(""), e.body["current"].as_str().unwrap_or("")),
        "bad_invite" => "That invite code is expired, used or mistyped. / 邀请码已过期、已使用或输入有误。".into(),
        "expired" | "untrusted" | "unknown" => format!("Verify this computer with a new code ({app} home screen). / 请在 {app} 首页重新验证。"),
        "unknown_device" | "unknown_enrollment" | "denied" => "This sign-up no longer exists on the server. Sign up again with a new invite. / 此注册在服务器上已不存在，请用新的邀请重新注册。".into(),
        "not_approved" => "This server still needs an admin to approve sign-ups. You can send the code once it's approved. / 此服务器仍需管理员批准注册，批准后即可发送验证码。".into(),
        "rate_limited" => {
            let min = (e.body["retry_after"].as_i64().unwrap_or(3600).max(60) + 59) / 60;
            format!("Too many codes for now. Try again in {min} min. / 发送次数过多，请 {min} 分钟后再试。")
        }
        "revoked" | "lockdown" => format!("This computer was removed from {app}. / 此电脑已被移出 {app}。"),
        _ => format!("{app}: {} {}", e.error, e.message).trim().to_owned(),
    }
}

/// One FFI entry point for the Flutter screens: `desk_call("hosts", "{}")` → JSON string.
pub fn call_json(method: &str, args: &str) -> String {
    let a: Value = serde_json::from_str(args).unwrap_or(Value::Null);
    let s = |k: &str| a[k].as_str().unwrap_or("").to_owned();
    let r: Result<Value, ApiErr> = match method {
        "role" => Ok(json!({"ok": true, "role": super::role()})),
        "status" => Ok(status()),
        "enroll" => enroll(&s("invite"), &s("name"), &s("username")),
        "username_check" => username_check(&s("invite"), &s("username")),
        "set_username" => set_username(&s("username")),
        "server" => Ok(json!({"api_url": api_url(), "api_built_in": API_URL.unwrap_or(""), "k1_built_in": super::k1_built_in().is_some(), "k1": key_text(), "server": saved_server()})),
        "set_server" => set_server(&s("url"), &s("key")),
        "enroll_status" => enroll_status(),
        "verify_start" => verify_start(),
        "verify_finish" => verify_finish(&s("code")),
        "session" => ensure_session().map(|_| status()),
        "hosts" => hosts(),
        "notify" => notify(&s("host_id")),
        "signout" => signout(),
        "update_status" => Ok(super::update::status()),
        "update_check" => Ok(super::update::check_now()),
        "update_install" => super::update::install_now().map_err(|e| ApiErr::local("update", &e)),
        "route" => Ok(route(&s("peer"))),
        "reset_local" => {
            wipe();
            Ok(json!({"ok": true}))
        }
        other => Err(ApiErr::local("unknown_method", other)),
    };
    match r {
        Ok(mut v) => {
            if v.is_object() && v.get("ok").is_none() {
                v["ok"] = true.into();
            }
            v.to_string()
        }
        Err(e) => {
            let mut v = e.to_json();
            v["user_message"] = user_message(&e).into();
            v.to_string()
        }
    }
}

/// Process kinds the user app refuses on macOS: they serve this computer to others.
pub fn not_for_user_app(arg: &str) -> bool {
    matches!(arg, "--server" | "--tray" | "--service" | "--install-service")
}

#[cfg(test)]
mod url_tests {
    #[test]
    fn plain_http_only_on_the_local_network() {
        for u in ["http://localhost:8080", "http://127.0.0.1", "http://10.139.138.177:8443/x", "http://192.168.1.5", "http://[::1]:80", "http://mac.local"] {
            assert!(super::local_http(u), "{u}");
        }
        for u in ["http://example.com", "http://34.177.96.22", "http://evil.com:80/@10.0.0.1", "http://10.0.0.1.evil.com"] {
            assert!(!super::local_http(u), "{u}");
        }
    }
}

#[cfg(test)]
mod user_app_tests {
    #[test]
    fn the_user_app_runs_no_server() {
        for a in ["--server", "--tray", "--service", "--install-service"] {
            assert!(super::not_for_user_app(a), "{a}");
        }
        for a in ["", "--connect", "--cm", "--version"] {
            assert!(!super::not_for_user_app(a), "{a}");
        }
    }
}

static ROUTES: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<String, Value>>> =
    std::sync::LazyLock::new(Default::default);

/// How the last connection to `peer` was made, for the session window (never an address).
pub fn set_route(peer: &str, v: Value) {
    ROUTES.lock().unwrap().insert(peer.to_owned(), v);
}

fn route(peer: &str) -> Value {
    ROUTES.lock().unwrap().get(peer).cloned().unwrap_or_else(|| json!({"route": ""}))
}

/// route: "relay" | "lan" | "p2p"; for a relay, why there is no direct path.
pub fn route_summary(relay: bool, local: bool, forced: bool, tried_direct: bool, strict_nat: bool) -> Value {
    if !relay {
        return json!({"route": if local { "lan" } else { "p2p" }});
    }
    let why = if forced {
        "forced"
    } else if !tried_direct {
        "not_tried"
    } else if strict_nat {
        "strict_nat"
    } else {
        "no_answer"
    };
    json!({"route": "relay", "p2p_tried": tried_direct && !forced, "why": why})
}

#[cfg(test)]
mod route_tests {
    use super::*;
    #[test]
    fn routes_are_named_without_addresses() {
        assert_eq!(route_summary(false, true, false, true, false)["route"], "lan");
        assert_eq!(route_summary(false, false, false, true, false)["route"], "p2p");
        let r = route_summary(true, false, false, true, true);
        assert_eq!((r["route"].as_str(), r["why"].as_str(), r["p2p_tried"].as_bool()), (Some("relay"), Some("strict_nat"), Some(true)));
        assert_eq!(route_summary(true, false, true, true, false)["why"], "forced");
        assert_eq!(route_summary(true, false, false, true, false)["why"], "no_answer");
        set_route("123", route_summary(true, false, false, false, false));
        assert_eq!(route("123")["why"], "not_tried");
        assert_eq!(route("nope")["route"], "");
    }
}
