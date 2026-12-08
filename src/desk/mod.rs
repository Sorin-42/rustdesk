//! Desk Gateway (fork patch; see desk-gateway/PROTOCOL.md and the design doc).
//!
//! Build-time switches (environment variables when running `cargo build` / build.py):
//!
//! | variable | meaning |
//! |----------|---------|
//! | `DESK_ROLE` | `operator` (the app people connect *from*) or `host` (the Mac worker). Unset → stock RustDesk. |
//! | `DESK_API_URL` | `https://api.example.com` (desk-api through Cloudflare Tunnel) |
//! | `DESK_K1_KEYS` | `kid:b64url,…` — the mediator's public keys (from `deskctl init`). Optional: without
//! |  | it, people enter the key in the app with the server address (host: agent.toml `k1`). |
//! | `DESK_STATE_DIR` | host only; default `/Library/Application Support/Desk` |
//! | `DESK_RENDEZVOUS_SERVER` | your hbbs, `host[:port]` (the VM's public name) |
//! | `DESK_RELAY_SERVER` | your hbbr, `host[:port]`; default: the rendezvous host |
//! | `DESK_RS_PUB_KEY` | hbbs/hbbr public key (`id_ed25519.pub` on the VM) |
//! | `DESK_SOURCE_URL` | where this build's source is published (your fork's branch); shown in the app |
//! | `DESK_UPDATE_PUBKEY` | user app: the K8 minisign public key line of the signed update feed (update.rs); unset → no updater |
//! | `DESK_APP_BUILD` | user app: build stamp the updater compares (`date -u +%Y%m%d%H%M`); unset → no updater |
//! | `DESK_APP_NAME` | the app's name (letters and digits, no spaces); default `EntroDesk`. It names the
//! |  | `.app`, its config folder and its launchd jobs, so it must match the Xcode `PRODUCT_NAME`
//! |  | that `desk/build-macos.sh` sets from the same variable. |

#[cfg(test)]
mod e2e;
pub mod host;
pub mod operator;
pub mod update;

use base::config::keys;
use hbb_common::{config, log};

pub const ROLE: Option<&str> = option_env!("DESK_ROLE");
pub const API_URL: Option<&str> = option_env!("DESK_API_URL");
pub const K1_KEYS: Option<&str> = option_env!("DESK_K1_KEYS");
pub const RENDEZVOUS: Option<&str> = option_env!("DESK_RENDEZVOUS_SERVER");
pub const RELAY: Option<&str> = option_env!("DESK_RELAY_SERVER");
pub const RS_PUB_KEY: Option<&str> = option_env!("DESK_RS_PUB_KEY");
/// Where people can get this app's exact source (AGPL-3.0 section 13); shown on the Desk screen.
pub const SOURCE_URL: &str = match option_env!("DESK_SOURCE_URL") {
    Some(u) => u,
    None => "https://github.com/rustdesk/rustdesk",
};
pub const APP_NAME: &str = match option_env!("DESK_APP_NAME") {
    Some(n) => n,
    None => "EntroDesk",
};

/// The fork's own name instead of "RustDesk" (config folder, launchd jobs, window titles).
/// Called first thing in `load_custom_client`, which every entry point runs before it reads the
/// config, so all processes of one install agree on the name. Stock builds are untouched.
pub fn set_app_name() {
    if enabled() && !APP_NAME.is_empty() {
        *config::APP_NAME.write().unwrap() = APP_NAME.to_owned();
    }
}

pub fn role() -> &'static str {
    match ROLE {
        Some("operator") => "operator",
        Some("host") => "host",
        _ => "off",
    }
}
pub fn is_operator() -> bool {
    role() == "operator"
}
pub fn is_host() -> bool {
    role() == "host"
}
pub fn enabled() -> bool {
    role() != "off"
}

/// The mediator's K1 public keys (the trust anchor): compiled in with DESK_K1_KEYS, or, in a build
/// without them, the key the person entered with the server address (operator app only; it is
/// saved only after the server proved it holds the matching private key, see operator::set_server).
pub fn k1() -> Option<desk_auth::KeySet> {
    k1_built_in().or_else(|| {
        if !is_operator() {
            return None;
        }
        let saved = config::LocalConfig::get_option(K1_OPTION);
        desk_auth::KeySet::parse(&saved).ok()
    })
}

/// Where the entered K1 key is kept (RustDesk's local config).
pub const K1_OPTION: &str = "desk-k1-keys";

pub fn k1_built_in() -> Option<desk_auth::KeySet> {
    K1_KEYS.filter(|s| !s.trim().is_empty()).and_then(|s| desk_auth::KeySet::parse(s).ok())
}

/// Lock the settings that are part of the trust chain or that the design turns off.
/// Called from core_main right after the custom-client settings are loaded.
/// hbbs/hbbr address and key from the mediator's signed answer (operator: `desk_server.json`;
/// host: `host_config.json`, written by desk-agent from a signed heartbeat). Locked like the
/// built-in values, so people can't point the app elsewhere.
pub fn apply_server(info: &serde_json::Value) {
    let s = |k: &str| info[k].as_str().unwrap_or("").trim().to_owned();
    let (rs, relay, key) = (s("rendezvous"), s("relay"), s("rs_pub_key"));
    let mut over = config::OVERWRITE_SETTINGS.write().unwrap();
    if !rs.is_empty() {
        let relay = if relay.is_empty() { rs.split(':').next().unwrap_or(&rs).to_owned() } else { relay };
        over.insert(keys::OPTION_CUSTOM_RENDEZVOUS_SERVER.into(), rs);
        over.insert(keys::OPTION_RELAY_SERVER.into(), relay);
    }
    if !key.is_empty() {
        over.insert(keys::OPTION_KEY.into(), key);
    }
}

pub fn init() {
    if !enabled() {
        return;
    }
    if k1().is_none() {
        if is_operator() {
            log::info!("Desk: no mediator key yet; the person enters it with the server address");
        } else {
            log::warn!("Desk: built without DESK_K1_KEYS; using the key in agent.toml");
        }
    }
    let mut hard = config::HARD_SETTINGS.write().unwrap();
    let mut builtin = config::BUILTIN_SETTINGS.write().unwrap();
    let mut over = config::OVERWRITE_SETTINGS.write().unwrap();
    // Server address and keys are read-only: they're part of the trust chain (S7, R-UI-5).
    // Normally they come from the mediator at run time (apply_server, below); the optional
    // built-in values only fill in until the first signed answer.
    builtin.insert(keys::OPTION_HIDE_SERVER_SETTINGS.into(), "Y".into());
    if let Some(rs) = RENDEZVOUS.filter(|s| !s.is_empty()) {
        over.insert(keys::OPTION_CUSTOM_RENDEZVOUS_SERVER.into(), rs.into());
        let relay = RELAY.filter(|s| !s.is_empty()).map(str::to_owned).unwrap_or_else(|| rs.split(':').next().unwrap_or(rs).to_owned());
        over.insert(keys::OPTION_RELAY_SERVER.into(), relay);
    }
    if let Some(k) = RS_PUB_KEY.filter(|s| !s.is_empty()) {
        over.insert(keys::OPTION_KEY.into(), k.into());
    }
    for k in [keys::OPTION_ENABLE_CHECK_UPDATE, keys::OPTION_ALLOW_AUTO_UPDATE] {
        over.insert(k.into(), "N".into()); // updates come from the Desk feed (X10), not upstream
    }
    if is_operator() {
        hard.insert("conn-type".into(), "outgoing".into());
    } else {
        hard.insert("conn-type".into(), "incoming".into());
        // Host build (R-MW-2): only what the design allows; clipboard and files are then
        // narrowed per session by the ticket's caps.
        for (k, v) in [
            (keys::OPTION_ENABLE_TUNNEL, "N"),
            (keys::OPTION_ENABLE_TERMINAL, "N"),
            (keys::OPTION_ENABLE_CAMERA, "N"),
            (keys::OPTION_ENABLE_REMOTE_PRINTER, "N"),
            (keys::OPTION_ENABLE_REMOTE_RESTART, "N"),
            (keys::OPTION_ALLOW_REMOTE_CONFIG_MODIFICATION, "N"),
            (keys::OPTION_ENABLE_LAN_DISCOVERY, "N"),
            (keys::OPTION_ENABLE_TRUSTED_DEVICES, "N"),
            (keys::OPTION_ALLOW_AUTO_RECORD_INCOMING, "Y"),
            (keys::OPTION_ALLOW_AUTO_DISCONNECT, "Y"),
            (keys::OPTION_AUTO_DISCONNECT_TIMEOUT, "15"),
            (keys::OPTION_APPROVE_MODE, "password"),
            (keys::OPTION_VERIFICATION_METHOD, "use-permanent-password"),
            ("direct-server", "N"),
            ("enable-file-transfer", "Y"),
            ("enable-clipboard", "Y"),
            ("enable-keyboard", "Y"),
        ] {
            over.insert(k.into(), v.into());
        }
    }
    drop((hard, builtin, over));
    // Where hbbs/hbbr are, from the last signed answer (see apply_server).
    let server = if is_operator() {
        operator::saved_server()
    } else {
        std::fs::read(host::state_dir().join("host_config.json"))
            .ok()
            .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
            .map(|v| v["server"].clone())
    };
    if let Some(info) = server.filter(|v| v.is_object()) {
        apply_server(&info);
    }
    log::info!("Desk: {} build ({})", role(), config::APP_NAME.read().unwrap());
}
