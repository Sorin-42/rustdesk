//! Signed updates of the user app (macOS arm64 .dmg, Windows x64 portable .exe).
//!
//! Same trust as the host packages (desk-gateway `mac/sign-update.sh`): `manifest.json` signed
//! offline with minisign (K8); its public key is compiled in (`DESK_UPDATE_PUBKEY`), and every
//! build carries a build stamp (`DESK_APP_BUILD`) because they all report the same version. The
//! mediator only says where the feed is (`update_feed` in its K1-signed `/v1/config` answer, see
//! `operator::saved_server`); it can't forge the K8 signature. Without either value, or without a
//! feed, there is no updater.
//!
//! - A background thread (user app only; started by the home screen through `update_status`)
//!   checks 30 s after start, every 6 h and on `update_check`. A newer build is downloaded to
//!   `<config dir>/updates`, its size and sha256 checked, and kept as staged.
//! - Never installed while a remote session window is open. A staged build is installed at the
//!   next start (right away), or when the person presses "Restart to update".
//! - Loop guard: the build being installed is written down first; if the app comes back still
//!   below it, that build is marked failed and not tried again by itself (the button still works).
//! - macOS: the .app in the dmg must have our bundle id, `DeskBuild` == the manifest's build, pass
//!   `codesign --verify --deep --strict`, and carry the same Team ID / signing certificate as the
//!   running app (when it has one). It is copied next to the running app, and a detached shell
//!   swaps the two bundles once we have quit, then opens the app. A folder we can't write to: the
//!   dmg is opened in Finder instead ("drag to Applications").
//! - Windows: the staged file is the new portable exe. The portable launcher tells the app its own
//!   path (`DESK_LAUNCHER`, libs/portable); a hidden PowerShell script waits for us to quit, copies
//!   the new exe over the launcher (keeping `.old`) when it can, and starts it (else the staged exe).

use hbb_common::{config::Config, log};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::{Condvar, Mutex, Once};
use std::time::Duration;

/// K8 public key (the base64 line of `desk-update.pub`).
pub const PUBKEY: Option<&str> = option_env!("DESK_UPDATE_PUBKEY");
/// This build's stamp, `date -u +%Y%m%d%H%M` at build time.
pub const BUILD: Option<&str> = option_env!("DESK_APP_BUILD");

const FIRST_CHECK: Duration = Duration::from_secs(30);
const EVERY: Duration = Duration::from_secs(6 * 3600);
const MANIFEST_MAX: u64 = 4 << 20;

pub fn build() -> u64 {
    BUILD.and_then(|b| b.trim().parse().ok()).unwrap_or(0)
}

fn pubkey() -> &'static str {
    PUBKEY.map(str::trim).unwrap_or("")
}

/// Compiled in, the user app, and a platform with an installer.
pub fn enabled() -> bool {
    super::is_operator() && !pubkey().is_empty() && build() > 0 && desk_auth::update::platform().is_some() && cfg!(any(target_os = "macos", windows))
}

/// From the mediator's signed answer; empty = no feed.
fn feed_url() -> String {
    super::operator::saved_server()
        .and_then(|s| s["update_feed"].as_str().map(|u| u.trim().to_owned()))
        .unwrap_or_default()
}

fn dir() -> PathBuf {
    Config::path("updates")
}

// ------------------------------------------------------------------ state

/// A downloaded, checked package waiting to be installed.
#[derive(Default, Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
struct Staged {
    version: String,
    build: u64,
    file: String,
    sha256: String,
    size: u64,
}

/// `updates/state.json`
#[derive(Default, Clone, Debug, serde::Serialize, serde::Deserialize)]
struct Persist {
    #[serde(default)]
    staged: Option<Staged>,
    /// the build we restarted into; checked at the next start (loop guard)
    #[serde(default)]
    installing: u64,
    /// a build that didn't take: not installed again by itself
    #[serde(default)]
    failed: u64,
}

fn load() -> Persist {
    std::fs::read(dir().join("state.json")).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn save(p: &Persist) {
    let d = dir();
    let _ = std::fs::create_dir_all(&d);
    let tmp = d.join("state.json.tmp");
    if std::fs::write(&tmp, serde_json::to_vec_pretty(p).unwrap_or_default()).is_ok() {
        let _ = std::fs::rename(&tmp, d.join("state.json"));
    }
}

/// What the screens show (not kept across starts).
#[derive(Default)]
struct Rt {
    checking: bool,
    downloading: bool,
    available: Option<(String, u64)>,
    error: String,
    last_check: i64,
    installing: bool,
}

static RT: Mutex<Rt> = Mutex::new(Rt { checking: false, downloading: false, available: None, error: String::new(), last_check: 0, installing: false });
static WAKE: (Mutex<bool>, Condvar) = (Mutex::new(false), Condvar::new());
static START: Once = Once::new();
/// One check / install at a time.
static WORK: Mutex<()> = Mutex::new(());

fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// Is a remote session window open? (Then nothing is installed.)
fn sessions_open() -> bool {
    #[cfg(feature = "flutter")]
    {
        !crate::flutter::sessions::get_sessions().is_empty()
    }
    #[cfg(not(feature = "flutter"))]
    {
        false
    }
}

fn staged_path(s: &Staged) -> PathBuf {
    dir().join(&s.file)
}

/// Cheap: present with the right size (the hash is checked again before installing).
fn staged_present(s: &Staged) -> bool {
    std::fs::metadata(staged_path(s)).map(|m| m.len() == s.size).unwrap_or(false)
}

fn file_sha256(path: &Path) -> Result<String, String> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    let mut f = std::fs::File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = f.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(hex::encode(h.finalize()))
}

fn verify_staged(s: &Staged) -> Result<PathBuf, String> {
    let p = staged_path(s);
    let len = std::fs::metadata(&p).map_err(|_| "the downloaded update is gone".to_owned())?.len();
    if len != s.size {
        return Err("the downloaded update has the wrong size".into());
    }
    if file_sha256(&p)? != s.sha256 {
        return Err("the downloaded update doesn't match the signed manifest".into());
    }
    Ok(p)
}

/// Remove everything in updates/ but state.json and `keep`.
fn clean_dir(keep: Option<&str>) {
    if let Ok(rd) = std::fs::read_dir(dir()) {
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if name == "state.json" || Some(name.as_str()) == keep || name.ends_with(".ps1") {
                continue;
            }
            let _ = std::fs::remove_file(e.path());
        }
    }
}

// ------------------------------------------------------------------ thread

/// Start the background thread (once; user app with the updater compiled in).
pub fn start() {
    if !enabled() {
        return;
    }
    START.call_once(|| {
        let _ = std::thread::Builder::new().name("desk-update".into()).spawn(run);
    });
}

fn run() {
    after_restart();
    if load().staged.is_some() {
        match install(false) {
            Ok(v) if v["quitting"] == true => return,
            Ok(_) => {}
            Err(e) => log::info!("Desk update: staged build not installed at start: {e}"),
        }
    }
    let mut wait = FIRST_CHECK;
    loop {
        sleep_or_wake(wait);
        check_once();
        wait = EVERY;
    }
}

fn sleep_or_wake(d: Duration) {
    let (m, cv) = &WAKE;
    let mut woken = m.lock().unwrap();
    if !*woken {
        woken = cv.wait_timeout(woken, d).unwrap().0;
    }
    *woken = false;
}

/// Loop guard: did the build we restarted into take?
fn after_restart() {
    let mut p = load();
    let cur = build();
    if p.installing > 0 {
        if cur >= p.installing {
            log::info!("Desk update: now on build {cur}");
        } else {
            log::warn!("Desk update: build {} didn't take (still {cur}); not trying it again by itself", p.installing);
            p.failed = p.installing;
            RT.lock().unwrap().error = format!("The update to build {} didn't finish.", p.installing);
        }
        p.installing = 0;
    }
    if p.staged.as_ref().is_some_and(|s| s.build <= cur || !staged_present(s)) {
        p.staged = None;
        clean_dir(None);
    }
    save(&p);
}

fn http(timeout: Duration) -> Result<reqwest::blocking::Client, String> {
    reqwest::blocking::Client::builder().timeout(timeout).build().map_err(|e| e.to_string())
}

fn get_small(http: &reqwest::blocking::Client, url: &str) -> Result<Vec<u8>, String> {
    use std::io::Read;
    let r = http.get(url).send().map_err(|e| format!("{url}: {e}"))?;
    if !r.status().is_success() {
        return Err(format!("{url}: {}", r.status()));
    }
    let mut out = Vec::new();
    r.take(MANIFEST_MAX + 1).read_to_end(&mut out).map_err(|e| e.to_string())?;
    if out.len() as u64 > MANIFEST_MAX {
        return Err(format!("{url}: too large"));
    }
    Ok(out)
}

fn check_once() {
    let _work = WORK.lock().unwrap();
    RT.lock().unwrap().checking = true;
    let r = check_inner();
    let mut rt = RT.lock().unwrap();
    rt.checking = false;
    rt.downloading = false;
    rt.last_check = now();
    match r {
        Ok(()) => rt.error.clear(),
        Err(e) => {
            log::warn!("Desk update: {e}");
            rt.error = e;
        }
    }
}

fn check_inner() -> Result<(), String> {
    let feed = feed_url();
    if feed.is_empty() {
        RT.lock().unwrap().available = None;
        return Ok(());
    }
    let platform = desk_auth::update::platform().ok_or("no updates for this platform")?;
    let client = http(Duration::from_secs(60))?;
    let manifest = get_small(&client, &feed)?;
    let sig = String::from_utf8(get_small(&client, &format!("{feed}.minisig"))?).map_err(|_| "signature file isn't text")?;
    let found = desk_auth::update::check(&manifest, &sig, pubkey(), platform, build())?;
    let Some(rel) = found else {
        RT.lock().unwrap().available = None;
        let mut p = load();
        if p.staged.take().is_some() {
            clean_dir(None);
            save(&p);
        }
        return Ok(());
    };
    RT.lock().unwrap().available = Some((rel.version.clone(), rel.build));
    let p = load();
    if let Some(s) = &p.staged {
        if s.build == rel.build && s.sha256 == rel.artifact.sha256 && s.size == rel.artifact.size && staged_present(s) {
            return Ok(());
        }
    }
    download(&feed, &rel)
}

fn download(feed: &str, rel: &desk_auth::update::AppRelease) -> Result<(), String> {
    use sha2::{Digest, Sha256};
    use std::io::{Read, Write};
    let url = desk_auth::update::resolve_url(feed, &rel.artifact.url)?;
    let d = dir();
    std::fs::create_dir_all(&d).map_err(|e| format!("{}: {e}", d.display()))?;
    let ext = if cfg!(windows) { "exe" } else { "dmg" };
    let name = format!("{}-{}.{ext}", super::APP_NAME, rel.build);
    let part = d.join(format!("{name}.part"));
    RT.lock().unwrap().downloading = true;
    log::info!("Desk update: downloading build {} from {url}", rel.build);
    let mut r = http(Duration::from_secs(1800))?.get(&url).send().map_err(|e| format!("{url}: {e}"))?;
    if !r.status().is_success() {
        return Err(format!("{url}: {}", r.status()));
    }
    if r.content_length().is_some_and(|n| n != rel.artifact.size) {
        return Err("the package on the server isn't the size the manifest says".into());
    }
    let mut f = std::fs::File::create(&part).map_err(|e| e.to_string())?;
    let mut h = Sha256::new();
    let mut total = 0u64;
    let mut buf = vec![0u8; 1 << 16];
    let res = (|| -> Result<(), String> {
        loop {
            let n = r.read(&mut buf).map_err(|e| format!("download: {e}"))?;
            if n == 0 {
                break;
            }
            total += n as u64;
            if total > rel.artifact.size {
                return Err("the package is larger than the manifest says".into());
            }
            h.update(&buf[..n]);
            f.write_all(&buf[..n]).map_err(|e| e.to_string())?;
        }
        f.sync_all().map_err(|e| e.to_string())?;
        if total != rel.artifact.size {
            return Err("the download was cut short".into());
        }
        if hex::encode(h.finalize_reset()) != rel.artifact.sha256 {
            return Err("the package doesn't match the signed manifest (sha256)".into());
        }
        Ok(())
    })();
    drop(f);
    if let Err(e) = res {
        let _ = std::fs::remove_file(&part);
        return Err(e);
    }
    std::fs::rename(&part, d.join(&name)).map_err(|e| e.to_string())?;
    clean_dir(Some(&name));
    let mut p = load();
    p.staged = Some(Staged { version: rel.version.clone(), build: rel.build, file: name, sha256: rel.artifact.sha256.clone(), size: rel.artifact.size });
    save(&p);
    log::info!("Desk update: build {} is ready", rel.build);
    Ok(())
}

// ------------------------------------------------------------------ install

enum Outcome {
    /// the helper is waiting for us to quit
    Quit,
    /// can't replace the app in place (macOS: folder not writable)
    Manual(String),
}

/// Install the staged build. `manual`: the person pressed the button (also retries a build that
/// failed before, and opens the dmg in Finder when the app's folder isn't writable).
fn install(manual: bool) -> Result<Value, String> {
    if !enabled() {
        return Err("updates are off in this build".into());
    }
    let _work = WORK.try_lock().map_err(|_| "busy checking for updates; try again in a moment".to_owned())?;
    let mut p = load();
    let s = p.staged.clone().ok_or("no update downloaded yet")?;
    if s.build <= build() {
        return Err("already up to date".into());
    }
    if !manual && p.failed == s.build {
        return Ok(json!({"quitting": false, "skipped": "failed before"}));
    }
    if sessions_open() {
        return Err("Close your remote sessions first. / 请先关闭远程会话。".into());
    }
    let pkg = match verify_staged(&s) {
        Ok(p) => p,
        Err(e) => {
            // download it again at the next check
            p.staged = None;
            save(&p);
            clean_dir(None);
            return Err(e);
        }
    };
    p.installing = s.build;
    save(&p);
    RT.lock().unwrap().installing = true;
    let res = platform_install(&pkg, &s, manual);
    match res {
        Ok(Outcome::Quit) => {
            log::info!("Desk update: restarting into build {}", s.build);
            // let the FFI answer reach the screen first
            std::thread::spawn(|| {
                std::thread::sleep(Duration::from_millis(400));
                std::process::exit(0);
            });
            Ok(json!({"quitting": true}))
        }
        Ok(Outcome::Manual(msg)) => {
            p.installing = 0;
            save(&p);
            RT.lock().unwrap().installing = false;
            Ok(json!({"quitting": false, "manual": true, "message": msg}))
        }
        Err(e) => {
            p.installing = 0;
            save(&p);
            let mut rt = RT.lock().unwrap();
            rt.installing = false;
            rt.error = e.clone();
            Err(e)
        }
    }
}

#[cfg(target_os = "macos")]
fn platform_install(pkg: &Path, s: &Staged, manual: bool) -> Result<Outcome, String> {
    mac::install(pkg, s, manual)
}
#[cfg(windows)]
fn platform_install(pkg: &Path, _s: &Staged, _manual: bool) -> Result<Outcome, String> {
    win::install(pkg)
}
#[cfg(not(any(target_os = "macos", windows)))]
fn platform_install(_pkg: &Path, _s: &Staged, _manual: bool) -> Result<Outcome, String> {
    Err("no installer for this platform".into())
}

#[cfg(target_os = "macos")]
mod mac {
    use super::{Outcome, Staged};
    use std::path::{Path, PathBuf};
    use std::process::Command;

    fn out(cmd: &mut Command) -> Result<std::process::Output, String> {
        cmd.output().map_err(|e| format!("{cmd:?}: {e}"))
    }

    /// The running .app (…/EntroDesk.app/Contents/MacOS/EntroDesk → …/EntroDesk.app).
    fn running_bundle() -> Result<PathBuf, String> {
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        exe.ancestors().find(|p| p.extension().is_some_and(|e| e == "app")).map(Path::to_path_buf).ok_or_else(|| "not running from an .app".into())
    }

    fn plist(app: &Path, key: &str) -> Option<String> {
        let o = Command::new("/usr/libexec/PlistBuddy").args(["-c", &format!("Print :{key}")]).arg(app.join("Contents/Info.plist")).output().ok()?;
        o.status.success().then(|| String::from_utf8_lossy(&o.stdout).trim().to_owned()).filter(|s| !s.is_empty())
    }

    fn team_id(app: &Path) -> Option<String> {
        let o = Command::new("/usr/bin/codesign").args(["-dv", "--verbose=2"]).arg(app).output().ok()?;
        let text = String::from_utf8_lossy(&o.stderr).into_owned();
        text.lines().find_map(|l| l.strip_prefix("TeamIdentifier=")).map(str::trim).filter(|t| !t.is_empty() && *t != "not set").map(str::to_owned)
    }

    /// SHA-256 of the leaf signing certificate; None for ad-hoc signatures.
    fn leaf_cert(app: &Path, tmp: &Path) -> Option<String> {
        let prefix = tmp.join(format!("cert-{}-", std::process::id()));
        let _ = Command::new("/usr/bin/codesign").arg("-d").arg(format!("--extract-certificates={}", prefix.display())).arg(app).output();
        let p0 = PathBuf::from(format!("{}0", prefix.display()));
        let der = std::fs::read(&p0).ok();
        if let Ok(rd) = std::fs::read_dir(tmp) {
            for e in rd.flatten() {
                if e.file_name().to_string_lossy().starts_with(&format!("cert-{}-", std::process::id())) {
                    let _ = std::fs::remove_file(e.path());
                }
            }
        }
        der.map(|d| desk_auth::sha256hex(&d))
    }

    fn verify_codesign(app: &Path) -> Result<(), String> {
        let o = out(Command::new("/usr/bin/codesign").args(["--verify", "--deep", "--strict"]).arg(app))?;
        if o.status.success() {
            Ok(())
        } else {
            Err(format!("the new app's signature doesn't verify: {}", String::from_utf8_lossy(&o.stderr).trim()))
        }
    }

    /// Detaches the dmg when dropped.
    struct Mount(PathBuf);
    impl Drop for Mount {
        fn drop(&mut self) {
            let _ = Command::new("/usr/bin/hdiutil").args(["detach", "-quiet", "-force"]).arg(&self.0).output();
            let _ = std::fs::remove_dir(&self.0);
        }
    }

    fn writable(dir: &Path) -> bool {
        let probe = dir.join(format!(".desk-update-probe-{}", std::process::id()));
        let ok = std::fs::write(&probe, b"").is_ok();
        let _ = std::fs::remove_file(&probe);
        ok
    }

    pub(super) fn install(dmg: &Path, s: &Staged, manual: bool) -> Result<Outcome, String> {
        let app = running_bundle()?;
        let parent = app.parent().ok_or("app has no folder")?.to_path_buf();
        let name = app.file_name().ok_or("app has no name")?.to_string_lossy().into_owned();
        let my_id = plist(&app, "CFBundleIdentifier").ok_or("can't read this app's bundle id")?;

        let tmp = std::env::temp_dir();
        let mnt = tmp.join(format!("desk-update-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&mnt);
        let o = out(Command::new("/usr/bin/hdiutil").args(["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint"]).arg(&mnt).arg(dmg))?;
        if !o.status.success() {
            let _ = std::fs::remove_dir(&mnt);
            return Err(format!("can't open the update: {}", String::from_utf8_lossy(&o.stderr).trim()));
        }
        let mount = Mount(mnt.clone());
        let new_app = std::fs::read_dir(&mnt)
            .map_err(|e| e.to_string())?
            .flatten()
            .map(|e| e.path())
            .find(|p| p.extension().is_some_and(|e| e == "app") && !p.is_symlink())
            .ok_or("no app in the update")?;
        let id = plist(&new_app, "CFBundleIdentifier").unwrap_or_default();
        if id != my_id {
            return Err(format!("the update is a different app ({id}, not {my_id})"));
        }
        let b = plist(&new_app, "DeskBuild").unwrap_or_default();
        if b != s.build.to_string() {
            return Err(format!("the update's app is build {b:?}, the manifest says {}", s.build));
        }
        verify_codesign(&new_app)?;
        if let Some(team) = team_id(&app) {
            if team_id(&new_app).as_deref() != Some(team.as_str()) {
                return Err(format!("the update isn't signed by the same team ({team})"));
            }
        }
        if let Some(cert) = leaf_cert(&app, &tmp) {
            if leaf_cert(&new_app, &tmp).as_deref() != Some(cert.as_str()) {
                return Err("the update isn't signed with this app's certificate".into());
            }
        }
        if !writable(&parent) {
            drop(mount);
            if !manual {
                return Err(format!("{} isn't writable; press Restart to update", parent.display()));
            }
            let _ = Command::new("/usr/bin/open").arg(dmg).spawn();
            return Ok(Outcome::Manual(format!(
                "Drag {} to Applications in the window that opened (replace the old one), then open it again. / 请在打开的窗口中把 {} 拖到“应用程序”（替换旧版），然后重新打开。",
                name.trim_end_matches(".app"),
                name.trim_end_matches(".app")
            )));
        }
        let staging = parent.join(format!(".{name}.update"));
        let _ = std::fs::remove_dir_all(&staging);
        let o = out(Command::new("/usr/bin/ditto").arg(&new_app).arg(&staging))?;
        if !o.status.success() {
            let _ = std::fs::remove_dir_all(&staging);
            return Err(format!("can't copy the new app: {}", String::from_utf8_lossy(&o.stderr).trim()));
        }
        drop(mount);
        if let Err(e) = verify_codesign(&staging) {
            let _ = std::fs::remove_dir_all(&staging);
            return Err(e);
        }
        // Waits for us to quit (at most 2 minutes), swaps the bundles, opens the new app.
        // On any failure the old app stays (or is put back) and is opened again.
        const SCRIPT: &str = r#"pid="$1"; app="$2"; new="$3"
i=0
while kill -0 "$pid" 2>/dev/null; do
  i=$((i+1)); [ "$i" -gt 600 ] && { rm -rf "$new"; exit 1; }
  sleep 0.2
done
old="$app.old.$$"
if mv "$app" "$old"; then
  if mv "$new" "$app"; then rm -rf "$old"; else mv "$old" "$app"; rm -rf "$new"; fi
else
  rm -rf "$new"
fi
exec /usr/bin/open "$app"
"#;
        let mut cmd = Command::new("/bin/sh");
        cmd.arg("-c").arg(SCRIPT).arg("desk-update").arg(std::process::id().to_string()).arg(&app).arg(&staging);
        cmd.stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
        std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
        cmd.spawn().map_err(|e| {
            let _ = std::fs::remove_dir_all(&staging);
            format!("can't start the updater: {e}")
        })?;
        Ok(Outcome::Quit)
    }
}

#[cfg(windows)]
mod win {
    use super::Outcome;
    use std::os::windows::process::CommandExt;
    use std::path::Path;
    use std::process::Command;

    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    const CREATE_BREAKAWAY_FROM_JOB: u32 = 0x0100_0000;

    // Waits for the app to quit, replaces the portable launcher (keeping .old) if it can, starts it.
    const SCRIPT: &str = r#"param([int]$ProcId, [string]$AppExe, [string]$Staged, [string]$Launcher)
$ErrorActionPreference = 'SilentlyContinue'
Wait-Process -Id $ProcId -Timeout 120
for ($i = 0; $i -lt 60; $i++) {
  $left = @(Get-Process | Where-Object { $_.Path -eq $AppExe })
  if ($left.Count -eq 0) { break }
  if ($i -eq 40) { $left | Stop-Process -Force }
  Start-Sleep -Milliseconds 500
}
$target = $Staged
if ($Launcher -ne '-' -and (Test-Path -LiteralPath $Launcher)) {
  try {
    Copy-Item -LiteralPath $Launcher -Destination "$Launcher.old" -Force -ErrorAction Stop
    Copy-Item -LiteralPath $Staged -Destination $Launcher -Force -ErrorAction Stop
    $target = $Launcher
  } catch {
    if (Test-Path -LiteralPath "$Launcher.old") { Copy-Item -LiteralPath "$Launcher.old" -Destination $Launcher -Force }
    $target = $Staged
  }
}
Start-Process -FilePath $target
"#;

    pub(super) fn install(staged: &Path) -> Result<Outcome, String> {
        let app_exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let launcher = std::env::var("DESK_LAUNCHER").ok().filter(|l| !l.is_empty() && Path::new(l).is_file()).unwrap_or_else(|| "-".into());
        let script = super::dir().join("apply-update.ps1");
        std::fs::write(&script, SCRIPT).map_err(|e| format!("{}: {e}", script.display()))?;
        let spawn = |flags: u32| {
            Command::new("powershell.exe")
                .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File"])
                .arg(&script)
                .arg("-ProcId")
                .arg(std::process::id().to_string())
                .arg("-AppExe")
                .arg(&app_exe)
                .arg("-Staged")
                .arg(staged)
                .arg("-Launcher")
                .arg(&launcher)
                .creation_flags(flags)
                .spawn()
        };
        // Outside our job object if we may (so it outlives us); some launchers don't allow that.
        spawn(CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP | CREATE_BREAKAWAY_FROM_JOB)
            .or_else(|_| spawn(CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP))
            .map_err(|e| format!("can't start the updater: {e}"))?;
        Ok(Outcome::Quit)
    }
}

// ------------------------------------------------------------------ FFI

/// `update_status`: also starts the thread (the home screen calls this first).
pub fn status() -> Value {
    start();
    let on = enabled();
    let p = if on { load() } else { Persist::default() };
    let rt = RT.lock().unwrap();
    let staged = p.staged.as_ref().filter(|s| s.build > build() && staged_present(s));
    let min = super::operator::status()["min_version"].as_str().unwrap_or("").to_owned();
    json!({
        "enabled": on,
        "feed": on && !feed_url().is_empty(),
        "version": crate::VERSION,
        "build": build(),
        "platform": desk_auth::update::platform().unwrap_or(""),
        "available": rt.available.as_ref().map(|(v, b)| json!({"version": v, "build": b})),
        "ready": staged.is_some(),
        "ready_version": staged.map(|s| s.version.clone()),
        "ready_build": staged.map(|s| s.build),
        "failed": staged.is_some_and(|s| s.build == p.failed),
        "required": on && desk_auth::update::below_min(&min, crate::VERSION, build()),
        "checking": rt.checking,
        "downloading": rt.downloading,
        "installing": rt.installing,
        "error": rt.error,
        "last_check": rt.last_check,
    })
}

/// `update_check`: wake the thread now.
pub fn check_now() -> Value {
    if !enabled() {
        return json!({"enabled": false});
    }
    start();
    let (m, cv) = &WAKE;
    *m.lock().unwrap() = true;
    cv.notify_all();
    status()
}

/// `update_install`: the "Restart to update" button.
pub fn install_now() -> Result<Value, String> {
    install(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn persist_round_trip() {
        let p = Persist { staged: Some(Staged { version: "1.5.3".into(), build: 7, file: "a.dmg".into(), sha256: "ab".into(), size: 3 }), installing: 7, failed: 0 };
        let back: Persist = serde_json::from_slice(&serde_json::to_vec(&p).unwrap()).unwrap();
        assert_eq!(back.staged, p.staged);
        assert_eq!(back.installing, 7);
        let empty: Persist = serde_json::from_str("{}").unwrap();
        assert!(empty.staged.is_none() && empty.installing == 0);
    }

    #[test]
    fn sha_of_file() {
        let p = std::env::temp_dir().join(format!("desk-update-test-{}", std::process::id()));
        std::fs::write(&p, b"abc").unwrap();
        assert_eq!(file_sha256(&p).unwrap(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        let _ = std::fs::remove_file(&p);
    }
}
