//! Signed updates of the user app (pure logic; the app does the downloading and installing).
//!
//! The feed is the same `manifest.json` the host agent reads (see `mac/sign-update.sh`), signed
//! offline with minisign (K8). The user app reads its own `app` section:
//!
//! ```json
//! {"version": "<host pkg version>", "released": "…", "host": {"macos": {…}},
//!  "app": {"version": "1.5.3", "build": 202612080130, "released": "2026-12-08T01:30:00Z",
//!          "macos-arm64": {"url": "https://…/EntroDesk-1.5.3-macos-arm64.dmg", "sha256": "…", "size": 123, "build": 202612090900},
//!          "windows-x64": {"url": "…", "sha256": "…", "size": 123, "build": 202612080130}}}
//! ```
//!
//! Each platform ships on its own: a platform entry's `build` is that package's stamp. The shared
//! `app.build` (all that apps up to 202612082031 read) is the lowest platform build, so an older
//! app never sees a build it can't get for its own platform.
//!
//! Every build of the app reports the same upstream version, so updates compare the build stamp
//! (`DESK_APP_BUILD`, compiled in; `date -u +%Y%m%d%H%M`). The server only tells the app where the
//! feed is (`update_feed` in its K1-signed `/v1/config` answer); it can't forge the K8 signature.

use serde_json::Value;

/// One downloadable package of a release.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Artifact {
    pub url: String,
    pub sha256: String,
    pub size: u64,
}

/// The `app` section of a verified manifest, for one platform.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppRelease {
    pub version: String,
    pub build: u64,
    pub released: String,
    pub artifact: Artifact,
}

/// Largest package the app accepts (the dmg / exe is ~100 MB today).
pub const MAX_SIZE: u64 = 1 << 30;

/// The public key as configured: the bare base64 key line, or the whole `minisign.pub` file
/// (its `untrusted comment:` line is skipped).
pub fn pubkey_line(pubkey: &str) -> &str {
    pubkey
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with("untrusted comment:"))
        .last()
        .unwrap_or("")
}

/// Verify `manifest` against its minisign signature (`manifest.json.minisig`) with K8.
/// Returns the parsed manifest only when the signature (including its trusted comment) is good.
pub fn verify_manifest(manifest: &[u8], minisig: &str, pubkey: &str) -> Result<Value, String> {
    let pk = minisign_verify::PublicKey::from_base64(pubkey_line(pubkey)).map_err(|e| format!("update public key: {e}"))?;
    let sig = minisign_verify::Signature::decode(minisig).map_err(|e| format!("signature file: {e}"))?;
    pk.verify(manifest, &sig, false).map_err(|e| format!("manifest signature: {e}"))?;
    serde_json::from_slice(manifest).map_err(|e| format!("manifest: {e}"))
}

/// This build's platform key in the manifest, or None where the app has no updater.
pub fn platform() -> Option<&'static str> {
    if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        Some("macos-arm64")
    } else if cfg!(all(target_os = "macos", target_arch = "x86_64")) {
        Some("macos-x64")
    } else if cfg!(all(target_os = "windows", target_arch = "x86_64")) {
        Some("windows-x64")
    } else {
        None
    }
}

fn is_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Read the `app` section of a (verified) manifest for `platform`.
pub fn app_release(manifest: &Value, platform: &str) -> Result<AppRelease, String> {
    let app = manifest.get("app").filter(|v| v.is_object()).ok_or("manifest has no app section")?;
    // the build may be written as a number or as a string of digits
    let num = |v: &Value| match v {
        Value::Number(n) => n.as_u64(),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
    .filter(|b| *b > 0);
    let entry = app.get(platform).filter(|v| v.is_object()).ok_or_else(|| format!("no app package for {platform}"))?;
    // this platform's own build; manifests from before per-platform releases have only app.build
    let build = num(&entry["build"]).or_else(|| num(&app["build"])).ok_or("manifest: app.build")?;
    let url = entry["url"].as_str().map(str::trim).filter(|u| !u.is_empty()).ok_or("manifest: url")?;
    let sha256 = entry["sha256"].as_str().map(|s| s.trim().to_ascii_lowercase()).filter(|s| is_hex64(s)).ok_or("manifest: sha256")?;
    let size = entry["size"].as_u64().filter(|s| *s > 0 && *s <= MAX_SIZE).ok_or("manifest: size")?;
    Ok(AppRelease {
        version: app["version"].as_str().unwrap_or("").to_owned(),
        build,
        released: app["released"].as_str().unwrap_or("").to_owned(),
        artifact: Artifact { url: url.to_owned(), sha256, size },
    })
}

/// Whether `candidate` should replace the running build.
pub fn is_newer(candidate: u64, current: u64) -> bool {
    candidate > current
}

/// Verify and read the feed in one go: `Ok(Some(release))` when there's a newer build for this
/// platform, `Ok(None)` when the app is up to date.
pub fn check(manifest: &[u8], minisig: &str, pubkey: &str, platform: &str, current_build: u64) -> Result<Option<AppRelease>, String> {
    let m = verify_manifest(manifest, minisig, pubkey)?;
    let r = app_release(&m, platform)?;
    Ok(is_newer(r.build, current_build).then_some(r))
}

/// A package URL may be relative to the feed (`EntroDesk-1.5.3.dmg` next to `manifest.json`).
/// Only http(s) is accepted; the package's integrity comes from the signed sha256, not the URL.
pub fn resolve_url(feed: &str, url: &str) -> Result<String, String> {
    let url = url.trim();
    let scheme_ok = |u: &str| u.starts_with("https://") || u.starts_with("http://");
    if url.contains("://") {
        return if scheme_ok(url) { Ok(url.to_owned()) } else { Err(format!("unsupported package URL {url}")) };
    }
    if !scheme_ok(feed) {
        return Err("feed URL must be http(s)".into());
    }
    let base_end = feed.split(['?', '#']).next().unwrap_or(feed);
    if let Some(rest) = url.strip_prefix('/') {
        // absolute path on the feed's host
        let after = &base_end[base_end.find("://").unwrap() + 3..];
        let host_len = after.find('/').unwrap_or(after.len());
        let origin = &base_end[..base_end.len() - after.len() + host_len];
        return Ok(format!("{origin}/{rest}"));
    }
    let dir = match base_end.rfind('/') {
        Some(i) if i > base_end.find("://").unwrap() + 2 => &base_end[..=i],
        _ => return Ok(format!("{base_end}/{url}")),
    };
    Ok(format!("{dir}{url}"))
}

/// `1.5.3-desk.2` → [1, 5, 3, 2]
pub fn version_key(v: &str) -> Vec<u64> {
    v.split(|c: char| !c.is_ascii_digit()).filter(|s| !s.is_empty()).filter_map(|s| s.parse().ok()).collect()
}

/// The server's `min_version` (session answer) against this app. It may name a build stamp
/// (all digits, 10 or more: `202612080130`) or a version (`1.5.4`). Empty = no minimum.
pub fn below_min(min_version: &str, version: &str, build: u64) -> bool {
    let m = min_version.trim();
    if m.is_empty() {
        return false;
    }
    if m.len() >= 10 && m.bytes().all(|b| b.is_ascii_digit()) {
        return m.parse::<u64>().map(|b| build < b).unwrap_or(false);
    }
    version_key(version) < version_key(m)
}

/// Hex SHA-256 of a downloaded package.
pub fn sha256_hex(data: &[u8]) -> String {
    crate::sha256hex(data)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Fixtures made once with a throwaway minisign key (its secret key was not kept), so the tests
    // need no signing crate: `minisign -S -m manifest.json -t "app 1.5.3"`.
    const SHA: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const PK: &str = "RWSyc/HVl8SSAYT5eH3/WuoxwXPkHATbEku07qCU6d8/td2d8bHK8lLv";
    const OTHER_PK: &str = "RWTlBwodiJYeSfiA37KcfnZwV482dBnvnFDSSW6lGjvJFfwrWnSbQuG3";
    const MANIFEST: &str = r#"{"version":"0.1.1","released":"2026-12-08T00:00:00Z","host":{"macos":{"url":"https://x/h.pkg","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},"app":{"version":"1.5.3","build":202612080130,"released":"2026-12-08T01:30:00Z","macos-arm64":{"url":"EntroDesk.dmg","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":1234},"windows-x64":{"url":"https://dl.example.com/EntroDesk.exe","sha256":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","size":99}}}"#;
    const MANIFEST_SIG: &str = "untrusted comment: signature from rsign secret key\nRUSyc/HVl8SSAYZcndn/uX0HjGWUk1qSig0qEe+ThiNA87IX1aYwDNXrqb5lT05FVDLkjE5nHyVQyioYYeQcV2QhtLs34uwmQgU=\ntrusted comment: app 1.5.3\nGmIxtahAhB+8+bhBj7oFe2LvyCBbiDc9ej+VFwIHEvC5QOnI3pfcIGFB0qyQrXRnf3D4fVz/A6BxD+936wGZBQ==\n";
    const HOST_ONLY: &str = r#"{"version":"0.1.1","host":{"macos":{"url":"https://x/h.pkg","sha256":"ab"}}}"#;
    const HOST_ONLY_SIG: &str = "untrusted comment: signature from rsign secret key\nRUSyc/HVl8SSAb3J6PDBheqBn1IpXA6oEkJd5zSJAZ+xuzss8iQw3/MNWWFahTDND/Y/SvVFUF17LklhUegIG+f6sdnnh8SV9wg=\ntrusted comment: host only\n485ww3ZShYuXYgpsp74NtsxxHALGNO/+l5vpb7K5JNnLq0zZrmHqoH5aXaSlgOIWIwrfYkCF2nF/kByjpkCPAw==\n";
    const BUILD: u64 = 202612080130;

    #[test]
    fn good_signature_newer_build() {
        let m = MANIFEST.as_bytes();
        let r = check(m, MANIFEST_SIG, PK, "macos-arm64", 202612010000).unwrap().unwrap();
        assert_eq!(r.build, BUILD);
        assert_eq!(r.version, "1.5.3");
        assert_eq!(r.artifact, Artifact { url: "EntroDesk.dmg".into(), sha256: SHA.into(), size: 1234 });
        let w = check(m, MANIFEST_SIG, PK, "windows-x64", 1).unwrap().unwrap();
        assert_eq!(w.artifact.sha256, SHA, "hash is lower-cased");
        // the whole minisign.pub file works as well as the bare key line
        let file = format!("untrusted comment: minisign public key\n{PK}\n");
        assert!(check(m, MANIFEST_SIG, &file, "macos-arm64", 1).unwrap().is_some());
    }

    #[test]
    fn older_or_equal_build_is_up_to_date() {
        let m = MANIFEST.as_bytes();
        assert_eq!(check(m, MANIFEST_SIG, PK, "macos-arm64", BUILD).unwrap(), None);
        assert_eq!(check(m, MANIFEST_SIG, PK, "macos-arm64", BUILD + 1).unwrap(), None);
    }

    #[test]
    fn tampered_manifest_is_refused() {
        let bad = MANIFEST.replace("EntroDesk.dmg", "Evil.dmg");
        assert!(check(bad.as_bytes(), MANIFEST_SIG, PK, "macos-arm64", 1).is_err());
        let bad = MANIFEST.replace("202612080130", "202612080131");
        assert!(check(bad.as_bytes(), MANIFEST_SIG, PK, "macos-arm64", 1).is_err());
        // a mangled signature file, or the trusted comment changed
        assert!(check(MANIFEST.as_bytes(), "not a signature", PK, "macos-arm64", 1).is_err());
        let sig = MANIFEST_SIG.replace("trusted comment: app 1.5.3", "trusted comment: app 9.9.9");
        assert!(check(MANIFEST.as_bytes(), &sig, PK, "macos-arm64", 1).is_err());
    }

    #[test]
    fn other_key_is_refused() {
        assert!(check(MANIFEST.as_bytes(), MANIFEST_SIG, OTHER_PK, "macos-arm64", 1).is_err());
        assert!(check(MANIFEST.as_bytes(), MANIFEST_SIG, "", "macos-arm64", 1).is_err());
        // minisign 2.x post-quantum (SLH-DSA) public keys are not supported
        let sl = "U0z+bP3An/MI3BYDY/ZOQAJCy6qXRUUTZ4dhUK1b5ahX9AiJikybznZZ";
        assert!(check(MANIFEST.as_bytes(), MANIFEST_SIG, sl, "macos-arm64", 1).is_err());
    }

    #[test]
    fn missing_platform_or_section() {
        let e = check(MANIFEST.as_bytes(), MANIFEST_SIG, PK, "macos-x64", 1).unwrap_err();
        assert!(e.contains("macos-x64"), "{e}");
        assert!(check(HOST_ONLY.as_bytes(), HOST_ONLY_SIG, PK, "macos-arm64", 1).unwrap_err().contains("no app section"));
    }

    #[test]
    fn bad_fields() {
        let v: Value = serde_json::from_str(MANIFEST).unwrap();
        let mut b = v.clone();
        b["app"]["macos-arm64"]["sha256"] = "abc".into();
        assert!(app_release(&b, "macos-arm64").is_err());
        let mut b = v.clone();
        b["app"]["macos-arm64"]["size"] = 0.into();
        assert!(app_release(&b, "macos-arm64").is_err());
        let mut b = v.clone();
        b["app"]["macos-arm64"]["size"] = (MAX_SIZE + 1).into();
        assert!(app_release(&b, "macos-arm64").is_err());
        let mut b = v.clone();
        b["app"]["build"] = "202612080130".into();
        assert_eq!(app_release(&b, "macos-arm64").unwrap().build, BUILD);
        let mut b = v;
        b["app"]["build"] = Value::Null;
        assert!(app_release(&b, "macos-arm64").is_err());
    }

    #[test]
    fn urls() {
        let feed = "https://updates.example.com/desk/manifest.json";
        assert_eq!(resolve_url(feed, "EntroDesk.dmg").unwrap(), "https://updates.example.com/desk/EntroDesk.dmg");
        assert_eq!(resolve_url(feed, "/x/EntroDesk.dmg").unwrap(), "https://updates.example.com/x/EntroDesk.dmg");
        assert_eq!(resolve_url(feed, "https://cdn.example.com/a.exe").unwrap(), "https://cdn.example.com/a.exe");
        assert_eq!(resolve_url("http://127.0.0.1:8000/manifest.json?x=1", "a.dmg").unwrap(), "http://127.0.0.1:8000/a.dmg");
        assert_eq!(resolve_url("http://127.0.0.1:8000", "a.dmg").unwrap(), "http://127.0.0.1:8000/a.dmg");
        assert!(resolve_url(feed, "file:///etc/passwd").is_err());
        assert!(resolve_url("file:///tmp/manifest.json", "a.dmg").is_err());
    }

    #[test]
    fn minimum_version() {
        assert!(!below_min("", "1.5.3", 202612080130));
        assert!(below_min("1.5.4", "1.5.3", 202612080130));
        assert!(!below_min("1.5.3", "1.5.3", 1));
        assert!(below_min("202612090000", "1.5.3", 202612080130));
        assert!(!below_min("202612080130", "1.5.3", 202612080130));
    }

    #[test]
    fn pubkey_forms() {
        assert_eq!(pubkey_line("RWQabc"), "RWQabc");
        assert_eq!(pubkey_line("untrusted comment: minisign public key 1234\nRWQabc\n"), "RWQabc");
    }

    #[test]
    fn each_platform_has_its_own_build() {
        let mut m: Value = serde_json::from_str(MANIFEST).unwrap();
        m["app"]["macos-arm64"]["build"] = 202612090900u64.into();
        // the Mac reads its own entry's build; Windows (no build in its entry) the shared one
        assert_eq!(app_release(&m, "macos-arm64").unwrap().build, 202612090900);
        assert_eq!(app_release(&m, "windows-x64").unwrap().build, 202612080130);
        m["app"]["windows-x64"]["build"] = "202612081200".into();
        assert_eq!(app_release(&m, "windows-x64").unwrap().build, 202612081200);
        // no build anywhere: refused
        m["app"]["build"] = Value::Null;
        m["app"]["windows-x64"]["build"] = Value::Null;
        assert!(app_release(&m, "windows-x64").is_err());
    }
}
