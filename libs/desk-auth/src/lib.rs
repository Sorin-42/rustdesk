//! Desk Gateway protocol v1 (see PROTOCOL.md at the repository root).
//!
//! Used by the forked hbbs/hbbr (ticket check before a punch-hole or relay) and by the
//! forked RustDesk app (operator side: sign requests, prove the login; Mac side: verify the
//! ticket and the login proof, enforce caps).

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use p256::ecdsa::signature::{Signer, Verifier};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fmt;
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub mod caps;
pub mod update;
pub use caps::{Caps, ClipDir, FileDir};

/// Every failure. `Display` is safe for logs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    Format(&'static str),
    UnknownKid,
    BadSignature,
    Expired,
    WrongHost,
    Claim(&'static str),
    Replayed,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Format(s) => write!(f, "format: {s}"),
            Error::UnknownKid => write!(f, "unknown kid"),
            Error::BadSignature => write!(f, "bad signature"),
            Error::Expired => write!(f, "expired"),
            Error::WrongHost => write!(f, "wrong host"),
            Error::Claim(s) => write!(f, "claim: {s}"),
            Error::Replayed => write!(f, "ticket already used"),
        }
    }
}
impl std::error::Error for Error {}
pub type Result<T> = std::result::Result<T, Error>;

// ------------------------------------------------------------------ encodings
pub fn b64u(data: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(data)
}
pub fn b64u_dec(s: &str) -> Result<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(s).map_err(|_| Error::Format("base64url"))
}
pub fn sha256hex(data: &[u8]) -> String {
    let d = Sha256::digest(data);
    let mut s = String::with_capacity(64);
    for b in d {
        s.push_str(&format!("{b:02x}"));
    }
    s
}
pub fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

// ------------------------------------------------------------------ K1 public keys
/// `kid -> Ed25519 public key`. Built from the `kid:b64url,kid2:b64url` spec.
#[derive(Clone, Default)]
pub struct KeySet(HashMap<String, ed25519_dalek::VerifyingKey>);

impl KeySet {
    pub fn parse(spec: &str) -> Result<Self> {
        let mut m = HashMap::new();
        for part in spec.split(',').map(str::trim).filter(|p| !p.is_empty()) {
            let (kid, pub_b64) = part.split_once(':').ok_or(Error::Format("key spec"))?;
            let raw: [u8; 32] = b64u_dec(pub_b64)?
                .try_into()
                .map_err(|_| Error::Format("key length"))?;
            let key = ed25519_dalek::VerifyingKey::from_bytes(&raw)
                .map_err(|_| Error::Format("ed25519 key"))?;
            if kid.is_empty() {
                return Err(Error::Format("empty kid"));
            }
            m.insert(kid.to_owned(), key);
        }
        if m.is_empty() {
            return Err(Error::Format("no keys"));
        }
        Ok(KeySet(m))
    }
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
    fn get(&self, kid: &str) -> Option<&ed25519_dalek::VerifyingKey> {
        self.0.get(kid)
    }
    /// Verify an Ed25519 signature by `kid` over `msg`.
    pub fn verify(&self, kid: &str, msg: &[u8], sig_b64: &str) -> Result<()> {
        let key = self.get(kid).ok_or(Error::UnknownKid)?;
        let raw: [u8; 64] = b64u_dec(sig_b64)?
            .try_into()
            .map_err(|_| Error::Format("signature length"))?;
        key.verify_strict(msg, &ed25519_dalek::Signature::from_bytes(&raw))
            .map_err(|_| Error::BadSignature)
    }
}

// ------------------------------------------------------------------ PASETO v4.public
fn le64(n: u64) -> [u8; 8] {
    (n & 0x7FFF_FFFF_FFFF_FFFF).to_le_bytes()
}

pub fn pae(pieces: &[&[u8]]) -> Vec<u8> {
    let mut out = le64(pieces.len() as u64).to_vec();
    for p in pieces {
        out.extend_from_slice(&le64(p.len() as u64));
        out.extend_from_slice(p);
    }
    out
}

const V4_HEADER: &str = "v4.public.";

/// Verify a `v4.public` token and return (payload bytes, kid).
pub fn paseto_verify(token: &str, keys: &KeySet) -> Result<(Vec<u8>, String)> {
    let rest = token.strip_prefix(V4_HEADER).ok_or(Error::Format("not v4.public"))?;
    let (body_b64, footer_b64) = rest.split_once('.').ok_or(Error::Format("missing footer"))?;
    if footer_b64.contains('.') || token.len() > 4096 {
        return Err(Error::Format("token shape"));
    }
    let body = b64u_dec(body_b64)?;
    let footer = b64u_dec(footer_b64)?;
    if body.len() < 64 {
        return Err(Error::Format("too short"));
    }
    let (m, sig) = body.split_at(body.len() - 64);
    #[derive(Deserialize)]
    struct Footer {
        kid: String,
    }
    let kid = serde_json::from_slice::<Footer>(&footer)
        .map_err(|_| Error::Format("footer"))?
        .kid;
    let key = keys.get(&kid).ok_or(Error::UnknownKid)?;
    let sig = ed25519_dalek::Signature::from_bytes(sig.try_into().expect("64 bytes"));
    key.verify_strict(&pae(&[V4_HEADER.as_bytes(), m, &footer, b""]), &sig)
        .map_err(|_| Error::BadSignature)?;
    Ok((m.to_vec(), kid))
}

// ------------------------------------------------------------------ ticket
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Cnf {
    pub kty: String,
    pub crv: String,
    pub x: String,
    pub y: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Perm {
    Control,
    View,
    Files,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    Shared,
    Dedicated,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Ticket {
    pub typ: String,
    pub jti: String,
    pub sub: String,
    pub dev: String,
    pub cnf: Cnf,
    pub host: String,
    #[serde(default)]
    pub hid: String,
    pub perm: Perm,
    pub mode: Mode,
    pub caps: Caps,
    pub iat: i64,
    pub exp: i64,
    #[serde(default = "default_max")]
    pub max: i64,
    #[serde(skip)]
    pub kid: String,
}

fn default_max() -> i64 {
    8 * 3600
}

impl Ticket {
    /// Signature, `typ` and time window. `host`, when given, must match.
    /// This is all hbbs/hbbr check; the Mac additionally calls [`verify_login`].
    pub fn verify(token: &str, keys: &KeySet, host: Option<&str>, now: i64) -> Result<Ticket> {
        let (m, kid) = paseto_verify(token, keys)?;
        let mut t: Ticket = serde_json::from_slice(&m).map_err(|_| Error::Format("claims"))?;
        t.kid = kid;
        if t.typ != "desk.ticket" {
            return Err(Error::Claim("typ"));
        }
        if now < t.iat - 60 || now > t.exp + 5 {
            return Err(Error::Expired);
        }
        if let Some(h) = host {
            if t.host != h {
                return Err(Error::WrongHost);
            }
        }
        if t.jti.is_empty() || t.sub.is_empty() {
            return Err(Error::Claim("jti/sub"));
        }
        // The Mac names files after `jti` (sessions/<jti>.json, terminate/<jti>): keep it a plain
        // name so even a buggy mediator can't point it at another file.
        if t.jti.len() > 128 || !t.jti.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-') {
            return Err(Error::Claim("jti"));
        }
        Ok(t)
    }

    pub fn device_key(&self) -> Result<p256::ecdsa::VerifyingKey> {
        if self.cnf.kty != "EC" || self.cnf.crv != "P-256" {
            return Err(Error::Claim("cnf"));
        }
        let x = b64u_dec(&self.cnf.x)?;
        let y = b64u_dec(&self.cnf.y)?;
        if x.len() != 32 || y.len() != 32 {
            return Err(Error::Claim("cnf"));
        }
        let mut sec1 = vec![4u8];
        sec1.extend_from_slice(&x);
        sec1.extend_from_slice(&y);
        p256::ecdsa::VerifyingKey::from_sec1_bytes(&sec1).map_err(|_| Error::Claim("cnf"))
    }
}

/// Read the claims without verifying (operator side: to learn `jti` for `desk_sig`).
pub fn ticket_claims_unverified(token: &str) -> Result<Ticket> {
    let rest = token.strip_prefix(V4_HEADER).ok_or(Error::Format("not v4.public"))?;
    let (body_b64, _) = rest.split_once('.').ok_or(Error::Format("missing footer"))?;
    let body = b64u_dec(body_b64)?;
    if body.len() < 64 {
        return Err(Error::Format("too short"));
    }
    serde_json::from_slice(&body[..body.len() - 64]).map_err(|_| Error::Format("claims"))
}

// ------------------------------------------------------------------ signed strings
pub fn request_string(method: &str, path: &str, ts: &str, nonce: &str, body: &[u8]) -> String {
    format!(
        "desk-req-v1\n{}\n{}\n{}\n{}\n{}",
        method.to_ascii_uppercase(),
        path,
        ts,
        nonce,
        sha256hex(body)
    )
}
pub fn response_string(status: u16, nonce: &str, body: &[u8]) -> String {
    format!("desk-resp-v1\n{status}\n{nonce}\n{}", sha256hex(body))
}
pub fn login_string(jti: &str, challenge: &str, host: &str) -> String {
    format!("desk-login-v1\n{jti}\n{challenge}\n{host}")
}

// ------------------------------------------------------------------ ECDSA P-256
pub fn p256_verify(key: &p256::ecdsa::VerifyingKey, msg: &[u8], sig_raw: &[u8]) -> Result<()> {
    let sig = p256::ecdsa::Signature::from_slice(sig_raw).map_err(|_| Error::Format("ecdsa sig"))?;
    key.verify(msg, &sig).map_err(|_| Error::BadSignature)
}

pub fn p256_public_from_b64(b64: &str) -> Result<p256::ecdsa::VerifyingKey> {
    p256::ecdsa::VerifyingKey::from_sec1_bytes(&b64u_dec(b64)?).map_err(|_| Error::Format("p256 key"))
}

/// A software P-256 key (operator app fallback, host agent). Hardware keys sign elsewhere
/// and only need [`der_to_raw`] before use.
pub struct SoftKey(p256::ecdsa::SigningKey);

impl SoftKey {
    pub fn generate() -> Self {
        SoftKey(p256::ecdsa::SigningKey::random(&mut rand_core::OsRng))
    }
    pub fn from_bytes(scalar: &[u8]) -> Result<Self> {
        p256::ecdsa::SigningKey::from_slice(scalar)
            .map(SoftKey)
            .map_err(|_| Error::Format("p256 scalar"))
    }
    pub fn to_bytes(&self) -> Vec<u8> {
        self.0.to_bytes().to_vec()
    }
    /// `b64url(04‖x‖y)`
    pub fn public_b64(&self) -> String {
        b64u(self.0.verifying_key().to_encoded_point(false).as_bytes())
    }
    /// Raw `r‖s`, 64 bytes.
    pub fn sign(&self, msg: &[u8]) -> Vec<u8> {
        let sig: p256::ecdsa::Signature = self.0.sign(msg);
        sig.to_bytes().to_vec()
    }
}

/// Convert a DER ECDSA signature (Secure Enclave, CNG) into raw `r‖s`.
pub fn der_to_raw(der: &[u8]) -> Result<Vec<u8>> {
    let sig = p256::ecdsa::Signature::from_der(der).map_err(|_| Error::Format("der"))?;
    Ok(sig.to_bytes().to_vec())
}

// ------------------------------------------------------------------ login proof (Mac side)
/// Everything the Mac checks for a ticket login, except single use (see [`ReplayCache`])
/// and its own mode / assignment (see [`HostConfig::admit`]).
pub fn verify_login(
    token: &str,
    desk_sig: &[u8],
    challenge: &str,
    own_rustdesk_id: &str,
    keys: &KeySet,
    now: i64,
) -> Result<Ticket> {
    let t = Ticket::verify(token, keys, Some(own_rustdesk_id), now)?;
    let key = t.device_key()?;
    p256_verify(&key, login_string(&t.jti, challenge, own_rustdesk_id).as_bytes(), desk_sig)?;
    Ok(t)
}

/// The Mac's view of itself, written by the host agent from the signed heartbeat response.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct HostConfig {
    #[serde(default)]
    pub host_id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub mode: Option<Mode>,
    #[serde(default)]
    pub assigned_op: Option<String>,
    #[serde(default)]
    pub owner_ops: Vec<String>,
    #[serde(default)]
    pub state: String,
}

impl HostConfig {
    /// Mode rules from the design (R-MW-8). The owner may override a dedicated Mac.
    pub fn admit(&self, t: &Ticket) -> Result<()> {
        let mode = self.mode.ok_or(Error::Claim("host has no mode yet"))?;
        if t.mode != mode {
            return Err(Error::Claim("mode mismatch"));
        }
        if !self.host_id.is_empty() && !t.hid.is_empty() && t.hid != self.host_id {
            return Err(Error::Claim("host id mismatch"));
        }
        if mode == Mode::Dedicated
            && self.assigned_op.as_deref() != Some(t.sub.as_str())
            && !self.owner_ops.iter().any(|o| o == &t.sub)
        {
            return Err(Error::Claim("not the assigned operator"));
        }
        if self.state == "resetting" || self.state == "needs_wipe" {
            return Err(Error::Claim("getting ready"));
        }
        Ok(())
    }
}

/// Single-use `jti` cache for the Mac. Entries expire after `ttl`.
pub struct ReplayCache {
    ttl: Duration,
    seen: Mutex<HashMap<String, Instant>>,
}

impl ReplayCache {
    pub fn new(ttl: Duration) -> Self {
        ReplayCache { ttl, seen: Mutex::new(HashMap::new()) }
    }
    /// Returns `Err(Replayed)` when `jti` was used before.
    pub fn use_once(&self, jti: &str) -> Result<()> {
        let mut seen = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        let ttl = self.ttl;
        seen.retain(|_, t| now.duration_since(*t) < ttl);
        if seen.contains_key(jti) {
            return Err(Error::Replayed);
        }
        seen.insert(jti.to_owned(), now);
        Ok(())
    }
}

// ------------------------------------------------------------------ operator side helpers
/// Build `desk_sig` with a software key (hardware keys: sign `login_string` and `der_to_raw`).
pub fn sign_login(key: &SoftKey, ticket_token: &str, challenge: &str) -> Result<Vec<u8>> {
    let t = ticket_claims_unverified(ticket_token)?;
    Ok(key.sign(login_string(&t.jti, challenge, &t.host).as_bytes()))
}

/// Request headers for the desk-api: (`Desk-TS`, `Desk-Nonce`, `Desk-Sig`).
pub fn sign_request(key: &SoftKey, method: &str, path: &str, body: &[u8], now: i64) -> (String, String, String) {
    let mut nonce = [0u8; 16];
    rand_core::RngCore::fill_bytes(&mut rand_core::OsRng, &mut nonce);
    let nonce = b64u(&nonce);
    let ts = now.to_string();
    let sig = key.sign(request_string(method, path, &ts, &nonce, body).as_bytes());
    (ts, nonce, b64u(&sig))
}

/// Check `Desk-Resp-Sig` on a desk-api response.
pub fn verify_response(keys: &KeySet, kid: &str, status: u16, nonce: &str, body: &[u8], sig_b64: &str) -> Result<()> {
    keys.verify(kid, response_string(status, nonce, body).as_bytes(), sig_b64)
}
