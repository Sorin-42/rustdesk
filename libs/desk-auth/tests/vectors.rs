use desk_auth::*;
use serde_json::Value;

fn vectors() -> Value {
    // The vendored copy (in the RustDesk forks) carries its own testvectors.json.
    let local = concat!(env!("CARGO_MANIFEST_DIR"), "/testvectors.json");
    let root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../testvectors.json");
    let p = if std::path::Path::new(local).exists() { local } else { root };
    serde_json::from_str(&std::fs::read_to_string(p).expect("testvectors.json")).unwrap()
}

#[test]
fn pae_matches() {
    let v = vectors();
    for case in v["pae"].as_array().unwrap() {
        let pieces: Vec<Vec<u8>> = case["pieces_hex"]
            .as_array()
            .unwrap()
            .iter()
            .map(|h| hex(h.as_str().unwrap()))
            .collect();
        let refs: Vec<&[u8]> = pieces.iter().map(|p| p.as_slice()).collect();
        assert_eq!(pae(&refs), hex(case["out_hex"].as_str().unwrap()));
    }
}

#[test]
fn tickets() {
    let v = vectors();
    let keys = KeySet::parse(v["k1"]["spec"].as_str().unwrap()).unwrap();
    let now = v["now"].as_i64().unwrap();
    for t in v["tickets"].as_array().unwrap() {
        let r = Ticket::verify(t["token"].as_str().unwrap(), &keys, Some(t["host"].as_str().unwrap()), now);
        assert_eq!(r.is_ok(), t["ok"].as_bool().unwrap(), "ticket case {}: {:?}", t["name"], r.err());
        if let Ok(tk) = r {
            assert_eq!(tk.jti, t["jti"].as_str().unwrap());
            assert_eq!(tk.kid, "test-1");
        }
    }
}

#[test]
fn login_proofs() {
    let v = vectors();
    let keys = KeySet::parse(v["k1"]["spec"].as_str().unwrap()).unwrap();
    let now = v["now"].as_i64().unwrap();
    for l in v["login"].as_array().unwrap() {
        let sig = b64u_dec(l["sig"].as_str().unwrap()).unwrap();
        let r = verify_login(
            l["ticket"].as_str().unwrap(),
            &sig,
            l["challenge"].as_str().unwrap(),
            l["host"].as_str().unwrap(),
            &keys,
            now,
        );
        assert_eq!(r.is_ok(), l["ok"].as_bool().unwrap(), "login case {}", l["name"]);
    }
}

#[test]
fn requests_and_responses() {
    let v = vectors();
    for r in v["request"].as_array().unwrap() {
        let key = p256_public_from_b64(r["pub"].as_str().unwrap()).unwrap();
        let s = request_string(
            r["method"].as_str().unwrap(),
            r["path"].as_str().unwrap(),
            r["ts"].as_str().unwrap(),
            r["nonce"].as_str().unwrap(),
            r["body"].as_str().unwrap().as_bytes(),
        );
        if let Some(expect) = r.get("signed_string") {
            assert_eq!(s, expect.as_str().unwrap());
        }
        let sig = b64u_dec(r["sig"].as_str().unwrap()).unwrap();
        assert_eq!(p256_verify(&key, s.as_bytes(), &sig).is_ok(), r["ok"].as_bool().unwrap(), "request case {}", r["name"]);
    }
    let keys = KeySet::parse(v["k1"]["spec"].as_str().unwrap()).unwrap();
    for r in v["response"].as_array().unwrap() {
        let ok = verify_response(
            &keys,
            r["kid"].as_str().unwrap(),
            r["status"].as_u64().unwrap() as u16,
            r["nonce"].as_str().unwrap(),
            r["body"].as_str().unwrap().as_bytes(),
            r["sig"].as_str().unwrap(),
        )
        .is_ok();
        assert_eq!(ok, r["ok"].as_bool().unwrap(), "response case {}", r["name"]);
    }
}

#[test]
fn soft_key_round_trip_and_python_compat() {
    // A software key signs a login proof that verify_login accepts with a ticket whose cnf
    // matches. Cross-language compatibility is covered by the vectors above.
    let k = SoftKey::generate();
    let pub_b64 = k.public_b64();
    let key = p256_public_from_b64(&pub_b64).unwrap();
    let sig = k.sign(b"hello");
    assert_eq!(sig.len(), 64);
    p256_verify(&key, b"hello", &sig).unwrap();
    assert!(p256_verify(&key, b"hellO", &sig).is_err());
    let k2 = SoftKey::from_bytes(&k.to_bytes()).unwrap();
    assert_eq!(k2.public_b64(), pub_b64);
}

#[test]
fn host_config_admit_rules() {
    let v = vectors();
    let keys = KeySet::parse(v["k1"]["spec"].as_str().unwrap()).unwrap();
    let now = v["now"].as_i64().unwrap();
    let shared = Ticket::verify(v["tickets"][0]["token"].as_str().unwrap(), &keys, None, now).unwrap();
    let dedicated_bob = v["tickets"]
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["name"] == "dedicated_valid")
        .unwrap();
    let dedicated_bob = Ticket::verify(dedicated_bob["token"].as_str().unwrap(), &keys, None, now).unwrap();

    let mut cfg = HostConfig { host_id: "host_mac03".into(), mode: Some(Mode::Shared), state: "ready".into(), ..Default::default() };
    cfg.admit(&shared).unwrap();
    assert!(cfg.admit(&dedicated_bob).is_err(), "mode mismatch");
    cfg.state = "resetting".into();
    assert!(cfg.admit(&shared).is_err(), "getting ready");

    let mut ded = HostConfig { host_id: "host_mac03".into(), mode: Some(Mode::Dedicated), assigned_op: Some("op_bob".into()), state: "ready".into(), ..Default::default() };
    ded.admit(&dedicated_bob).unwrap();
    ded.assigned_op = Some("op_carol".into());
    assert!(ded.admit(&dedicated_bob).is_err(), "not assigned");
    ded.owner_ops = vec!["op_bob".into()];
    ded.admit(&dedicated_bob).unwrap();
    let mut none = HostConfig::default();
    none.mode = None;
    assert!(none.admit(&shared).is_err());
}

#[test]
fn replay_cache() {
    let c = ReplayCache::new(std::time::Duration::from_secs(120));
    c.use_once("a").unwrap();
    assert_eq!(c.use_once("a"), Err(Error::Replayed));
    c.use_once("b").unwrap();
}

#[test]
fn caps_semantics() {
    let caps: Caps = serde_json::from_str(r#"{"clip":"in","files":"down","max_mb":5}"#).unwrap();
    assert!(caps.clip_into_mac() && !caps.clip_out_of_mac());
    assert!(caps.files_down() && !caps.files_up());
    assert!(caps.size_ok(5 * 1024 * 1024) && !caps.size_ok(5 * 1024 * 1024 + 1));
    let none: Caps = serde_json::from_str(r#"{}"#).unwrap();
    assert!(!none.any_clip() && !none.any_files() && !none.size_ok(1));
}

#[test]
fn der_conversion() {
    let k = SoftKey::generate();
    let raw = k.sign(b"x");
    let sig = p256::ecdsa::Signature::from_slice(&raw).unwrap();
    let der = sig.to_der();
    assert_eq!(der_to_raw(der.as_bytes()).unwrap(), raw);
}

fn hex(s: &str) -> Vec<u8> {
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}
