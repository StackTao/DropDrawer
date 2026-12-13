//! C ABI for end-to-end encryption (docs/E2EE.md §5): one entry point that
//! takes `{"op": …}` and answers like every other export. Keys and inline
//! data travel as standard base64. Files are read and written by path so
//! large content never passes through Dart or Swift memory; the caller
//! picks a temporary output path on the same volume and renames it.

use std::ffi::c_char;
use std::fs::{File, OpenOptions};
use std::io::{BufReader, BufWriter, Write};
use std::path::Path;

use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::{ffi_call, parse_c_str};
use crate::e2ee::{self, E2eeError, Key};

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Request {
    /// A new account key, recovery code and the recovery copy of the key.
    NewAccount { user_id: String },
    /// A new device key pair.
    DeviceKeypair,
    /// The account key sealed to a device's public key.
    Seal { public_key: String, account_key: String },
    /// Opens a sealed account key with this device's secret key.
    Open { secret_key: String, sealed: String },
    /// The account key from the recovery code and its recovery copy.
    Recover { user_id: String, recovery_code: String, recovery_wrapped_key: String },
    /// A new content key for an item and its copy wrapped by the account key.
    NewContentKey { account_key: String },
    UnwrapContentKey { account_key: String, key_id: String, wrapped_key: String },
    EncryptFile { content_key: String, input: String, output: String, #[serde(default)] chunk_size: Option<u32> },
    DecryptFile { content_key: String, input: String, output: String },
    EncryptBytes { content_key: String, data: String },
    DecryptBytes { content_key: String, data: String },
    /// The stored size of `plain_size` bytes.
    EncryptedLen { plain_size: u64, #[serde(default)] chunk_size: Option<u32> },
    Fingerprint { public_key: String },
    /// A new share key id and the share key derived from it.
    NewShareKey { account_key: String },
    /// The share key for an existing share's key id.
    ShareKey { account_key: String, share_key_id: String },
    /// A content key wrapped by a share key for one item of that share.
    WrapForShare { share_key: String, share_key_id: String, item_id: String, content_key: String },
    /// A content key wrapped by a new account key, when rotating keys.
    RewrapContentKey { account_key: String, new_account_key: String, key_id: String, wrapped_key: String },
    /// Proof, made with the old account key, that a rotation is genuine.
    RotationProof { account_key: String, new_account_key: String, key_epoch: i64 },
    /// Whether a rotation's proof matches the old key this device holds.
    VerifyRotation { account_key: String, new_account_key: String, key_epoch: i64, proof: String },
    /// UTF-8 clipboard text encrypted for the account's other devices.
    ClipboardSeal { account_key: String, text: String },
    ClipboardOpen { account_key: String, data: String },
}

fn b64(bytes: &[u8]) -> String {
    STANDARD.encode(bytes)
}

fn key(value: &str) -> Result<Zeroizing<Key>, String> {
    let bytes = Zeroizing::new(STANDARD.decode(value).map_err(|_| "invalid key encoding".to_string())?);
    let key: Key = bytes.as_slice().try_into().map_err(|_| "a key must be 32 bytes".to_string())?;
    Ok(Zeroizing::new(key))
}

fn data(value: &str) -> Result<Vec<u8>, String> {
    STANDARD.decode(value).map_err(|_| "invalid base64".to_string())
}

fn err(e: E2eeError) -> String {
    e.to_string()
}

fn new_key_id() -> String {
    uuid::Uuid::new_v4().simple().to_string()
}

/// Writes `output` with `write`, never over an existing file, and removes
/// what was written if it fails.
fn to_new_file(output: &str, write: impl FnOnce(&mut BufWriter<File>) -> Result<u64, E2eeError>) -> Result<u64, String> {
    let file = OpenOptions::new().write(true).create_new(true).open(output).map_err(|e| e.to_string())?;
    let mut writer = BufWriter::new(file);
    let result = write(&mut writer).and_then(|n| {
        writer.flush()?;
        writer.get_ref().sync_all()?;
        Ok(n)
    });
    if result.is_err() {
        drop(writer);
        let _ = std::fs::remove_file(output);
    }
    result.map_err(err)
}

fn handle(req: Request) -> Result<Value, String> {
    Ok(match req {
        Request::NewAccount { user_id } => {
            let account_key = e2ee::random_key();
            let (secret, code) = e2ee::new_recovery_code();
            let wrapped = e2ee::wrap_key(&e2ee::recovery_kek(&secret), &account_key, &e2ee::recovery_aad(&user_id));
            json!({ "account_key": b64(account_key.as_ref()), "recovery_code": code, "recovery_wrapped_key": b64(&wrapped) })
        }
        Request::DeviceKeypair => {
            let (secret, public) = e2ee::device_keypair();
            json!({ "secret_key": b64(secret.as_ref()), "public_key": b64(&public) })
        }
        Request::Seal { public_key, account_key } => {
            let sealed = e2ee::seal_to(&*key(&public_key)?, &*key(&account_key)?).map_err(err)?;
            json!({ "sealed": b64(&sealed) })
        }
        Request::Open { secret_key, sealed } => {
            let plain = e2ee::open_sealed(&*key(&secret_key)?, &data(&sealed)?).map_err(err)?;
            if plain.len() != 32 {
                return Err(err(E2eeError::BadKey));
            }
            json!({ "account_key": b64(&plain) })
        }
        Request::Recover { user_id, recovery_code, recovery_wrapped_key } => {
            let secret = e2ee::parse_recovery_code(&recovery_code).map_err(err)?;
            let kek = e2ee::recovery_kek(&secret);
            let account_key = e2ee::unwrap_key(&kek, &data(&recovery_wrapped_key)?, &e2ee::recovery_aad(&user_id)).map_err(err)?;
            json!({ "account_key": b64(account_key.as_ref()) })
        }
        Request::NewContentKey { account_key } => {
            let content_key = e2ee::random_key();
            let key_id = new_key_id();
            let wrapped = e2ee::wrap_key(&*key(&account_key)?, &content_key, &e2ee::content_key_aad(&key_id));
            json!({ "content_key": b64(content_key.as_ref()), "key_id": key_id, "wrapped_key": b64(&wrapped) })
        }
        Request::UnwrapContentKey { account_key, key_id, wrapped_key } => {
            let content_key = e2ee::unwrap_key(&*key(&account_key)?, &data(&wrapped_key)?, &e2ee::content_key_aad(&key_id)).map_err(err)?;
            json!({ "content_key": b64(content_key.as_ref()) })
        }
        Request::EncryptFile { content_key, input, output, chunk_size } => {
            let content_key = key(&content_key)?;
            let chunk = chunk_size.unwrap_or(e2ee::DEFAULT_CHUNK);
            let reader = BufReader::new(File::open(Path::new(&input)).map_err(|e| e.to_string())?);
            let plain = to_new_file(&output, |w| e2ee::encrypt(&content_key, chunk, reader, w))?;
            json!({ "plain_size": plain, "stored_size": e2ee::encrypted_len(plain, chunk) })
        }
        Request::DecryptFile { content_key, input, output } => {
            let content_key = key(&content_key)?;
            let reader = BufReader::new(File::open(Path::new(&input)).map_err(|e| e.to_string())?);
            let plain = to_new_file(&output, |w| e2ee::decrypt(&content_key, reader, w))?;
            json!({ "plain_size": plain })
        }
        Request::EncryptBytes { content_key, data: plain } => {
            let plain = Zeroizing::new(data(&plain)?);
            let mut out = Vec::new();
            e2ee::encrypt(&*key(&content_key)?, e2ee::DEFAULT_CHUNK, plain.as_slice(), &mut out).map_err(err)?;
            json!({ "data": b64(&out) })
        }
        Request::DecryptBytes { content_key, data: sealed } => {
            let mut out = Zeroizing::new(Vec::new());
            e2ee::decrypt(&*key(&content_key)?, data(&sealed)?.as_slice(), &mut *out).map_err(err)?;
            json!({ "data": b64(&out) })
        }
        Request::EncryptedLen { plain_size, chunk_size } => {
            json!({ "stored_size": e2ee::encrypted_len(plain_size, chunk_size.unwrap_or(e2ee::DEFAULT_CHUNK)) })
        }
        Request::Fingerprint { public_key } => json!({ "fingerprint": e2ee::key_fingerprint(&*key(&public_key)?) }),
        Request::NewShareKey { account_key } => {
            let share_key_id = new_key_id();
            let share_key = e2ee::share_key(&*key(&account_key)?, &share_key_id);
            json!({ "share_key_id": share_key_id, "share_key": b64(share_key.as_ref()) })
        }
        Request::ShareKey { account_key, share_key_id } => {
            if share_key_id.is_empty() {
                return Err("missing share key id".into());
            }
            let share_key = e2ee::share_key(&*key(&account_key)?, &share_key_id);
            json!({ "share_key": b64(share_key.as_ref()) })
        }
        Request::RewrapContentKey { account_key, new_account_key, key_id, wrapped_key } => {
            let aad = e2ee::content_key_aad(&key_id);
            let content_key = e2ee::unwrap_key(&*key(&account_key)?, &data(&wrapped_key)?, &aad).map_err(err)?;
            json!({ "wrapped_key": b64(&e2ee::wrap_key(&*key(&new_account_key)?, &content_key, &aad)) })
        }
        Request::RotationProof { account_key, new_account_key, key_epoch } => {
            json!({ "proof": b64(&e2ee::rotation_proof(&*key(&account_key)?, &*key(&new_account_key)?, key_epoch)) })
        }
        Request::VerifyRotation { account_key, new_account_key, key_epoch, proof } => {
            let valid = e2ee::rotation_proof_matches(&*key(&account_key)?, &*key(&new_account_key)?, key_epoch, &data(&proof)?);
            json!({ "valid": valid })
        }
        Request::ClipboardSeal { account_key, text } => {
            json!({ "data": b64(&e2ee::seal_clipboard(&*key(&account_key)?, text.as_bytes()).map_err(err)?) })
        }
        Request::ClipboardOpen { account_key, data: sealed } => {
            let plain = e2ee::open_clipboard(&*key(&account_key)?, &data(&sealed)?).map_err(err)?;
            json!({ "text": String::from_utf8(plain.to_vec()).map_err(|_| "not UTF-8 text".to_string())? })
        }
        Request::WrapForShare { share_key, share_key_id, item_id, content_key } => {
            let aad = e2ee::share_key_aad(&share_key_id, &item_id);
            let wrapped = e2ee::wrap_key(&*key(&share_key)?, &*key(&content_key)?, &aad);
            json!({ "wrapped_key": b64(&wrapped) })
        }
    })
}

/// Runs one request; the JSON entry point calls this.
pub fn call(req_json: &str) -> Result<Value, String> {
    let req: Request = serde_json::from_str(req_json).map_err(|e| format!("invalid request: {e}"))?;
    handle(req)
}

/// # Safety
/// A non-null `req_json` must point to a readable NUL-terminated string
/// for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dropdrawer_p2p_e2ee(req_json: *const c_char) -> *mut c_char {
    ffi_call(|| {
        let req = unsafe { parse_c_str(req_json) }?;
        call(&req)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(req: Value) -> Value {
        call(&req.to_string()).unwrap()
    }

    fn s(v: &Value, k: &str) -> String {
        v[k].as_str().unwrap().to_owned()
    }

    #[test]
    fn a_new_device_gets_the_account_key_by_pairing_or_recovery() {
        let account = ok(json!({"op": "new_account", "user_id": "u1"}));
        let ak = s(&account, "account_key");
        let device = ok(json!({"op": "device_keypair"}));
        let sealed = ok(json!({"op": "seal", "public_key": s(&device, "public_key"), "account_key": ak}));
        let opened = ok(json!({"op": "open", "secret_key": s(&device, "secret_key"), "sealed": s(&sealed, "sealed")}));
        assert_eq!(s(&opened, "account_key"), ak);

        let recover = json!({"op": "recover", "user_id": "u1", "recovery_code": s(&account, "recovery_code").to_lowercase(),
            "recovery_wrapped_key": s(&account, "recovery_wrapped_key")});
        assert_eq!(s(&ok(recover.clone()), "account_key"), ak);
        // The recovery copy belongs to its account.
        let mut other = recover;
        other["user_id"] = json!("u2");
        assert!(call(&other.to_string()).is_err());

        let fp = ok(json!({"op": "fingerprint", "public_key": s(&device, "public_key")}));
        assert_eq!(s(&fp, "fingerprint").len(), 9);
    }

    #[test]
    fn rotation_rewraps_content_keys_and_clipboard_texts_open_on_other_devices() {
        let ak = s(&ok(json!({"op": "new_account", "user_id": "u1"})), "account_key");
        let next = s(&ok(json!({"op": "new_account", "user_id": "u1"})), "account_key");
        let ck = ok(json!({"op": "new_content_key", "account_key": ak}));
        let rewrapped = ok(json!({"op": "rewrap_content_key", "account_key": ak, "new_account_key": next,
            "key_id": s(&ck, "key_id"), "wrapped_key": s(&ck, "wrapped_key")}));
        let opened = ok(json!({"op": "unwrap_content_key", "account_key": next, "key_id": s(&ck, "key_id"),
            "wrapped_key": s(&rewrapped, "wrapped_key")}));
        assert_eq!(s(&opened, "content_key"), s(&ck, "content_key"));
        // The old account key no longer opens the new copy.
        let stale = json!({"op": "unwrap_content_key", "account_key": ak, "key_id": s(&ck, "key_id"),
            "wrapped_key": s(&rewrapped, "wrapped_key")});
        assert!(call(&stale.to_string()).is_err());

        let proof = ok(json!({"op": "rotation_proof", "account_key": ak, "new_account_key": next, "key_epoch": 2}));
        let verify = |key: &str, epoch: i64| {
            ok(json!({"op": "verify_rotation", "account_key": ak, "new_account_key": key, "key_epoch": epoch,
                "proof": s(&proof, "proof")}))["valid"].as_bool().unwrap()
        };
        assert!(verify(&next, 2));
        assert!(!verify(&next, 3));
        assert!(!verify(&ak, 2));

        let sealed = ok(json!({"op": "clipboard_seal", "account_key": ak, "text": "剪贴板"}));
        let text = ok(json!({"op": "clipboard_open", "account_key": ak, "data": s(&sealed, "data")}));
        assert_eq!(s(&text, "text"), "剪贴板");
        assert!(call(&json!({"op": "clipboard_open", "account_key": next, "data": s(&sealed, "data")}).to_string()).is_err());
    }

    #[test]
    fn share_links_carry_a_key_every_device_can_rebuild() {
        let account = ok(json!({"op": "new_account", "user_id": "u1"}));
        let ak = s(&account, "account_key");
        let share = ok(json!({"op": "new_share_key", "account_key": ak}));
        let id = s(&share, "share_key_id");
        let again = ok(json!({"op": "share_key", "account_key": ak, "share_key_id": id}));
        assert_eq!(s(&again, "share_key"), s(&share, "share_key"));
        let ck = ok(json!({"op": "new_content_key", "account_key": ak}));
        let wrapped = ok(json!({
            "op": "wrap_for_share", "share_key": s(&share, "share_key"), "share_key_id": id,
            "item_id": "item-1", "content_key": s(&ck, "content_key"),
        }));
        let sk = key(&s(&share, "share_key")).unwrap();
        let opened = e2ee::unwrap_key(&sk, &data(&s(&wrapped, "wrapped_key")).unwrap(), &e2ee::share_key_aad(&id, "item-1")).unwrap();
        assert_eq!(b64(opened.as_ref()), s(&ck, "content_key"));
        assert!(call(&json!({"op": "share_key", "account_key": ak, "share_key_id": ""}).to_string()).is_err());
    }

    #[test]
    fn content_keys_open_files_and_bytes() {
        let ak = s(&ok(json!({"op": "new_account", "user_id": "u1"})), "account_key");
        let ck = ok(json!({"op": "new_content_key", "account_key": ak}));
        let unwrap = json!({"op": "unwrap_content_key", "account_key": ak, "key_id": s(&ck, "key_id"), "wrapped_key": s(&ck, "wrapped_key")});
        let content_key = s(&ok(unwrap.clone()), "content_key");
        assert_eq!(content_key, s(&ck, "content_key"));
        let mut moved = unwrap;
        moved["key_id"] = json!("another");
        assert!(call(&moved.to_string()).is_err());

        let sealed = ok(json!({"op": "encrypt_bytes", "content_key": content_key, "data": b64(b"secret note")}));
        assert!(data(&s(&sealed, "data")).unwrap().starts_with(b"DDE1"));
        let opened = ok(json!({"op": "decrypt_bytes", "content_key": content_key, "data": s(&sealed, "data")}));
        assert_eq!(data(&s(&opened, "data")).unwrap(), b"secret note");

        let dir = tempfile::tempdir().unwrap();
        let (plain, enc, out) = (dir.path().join("a"), dir.path().join("a.dde1"), dir.path().join("b"));
        let bytes: Vec<u8> = (0..20_000u32).map(|i| (i % 251) as u8).collect();
        std::fs::write(&plain, &bytes).unwrap();
        let path = |p: &std::path::Path| p.to_str().unwrap().to_owned();
        let encrypted = ok(json!({"op": "encrypt_file", "content_key": content_key, "input": path(&plain), "output": path(&enc), "chunk_size": 4096}));
        assert_eq!(encrypted["plain_size"], 20_000);
        assert_eq!(encrypted["stored_size"], std::fs::metadata(&enc).unwrap().len());
        let len = ok(json!({"op": "encrypted_len", "plain_size": 20_000, "chunk_size": 4096}));
        assert_eq!(len["stored_size"], encrypted["stored_size"]);
        // Never over an existing file.
        assert!(call(&json!({"op": "encrypt_file", "content_key": content_key, "input": path(&plain), "output": path(&enc)}).to_string()).is_err());
        ok(json!({"op": "decrypt_file", "content_key": content_key, "input": path(&enc), "output": path(&out)}));
        assert_eq!(std::fs::read(&out).unwrap(), bytes);

        // A tampered file fails and leaves no output behind.
        let mut tampered = std::fs::read(&enc).unwrap();
        tampered[100] ^= 1;
        std::fs::write(&enc, tampered).unwrap();
        let bad = dir.path().join("c");
        assert!(call(&json!({"op": "decrypt_file", "content_key": content_key, "input": path(&enc), "output": path(&bad)}).to_string()).is_err());
        assert!(!bad.exists());
    }

    #[test]
    fn bad_requests_are_errors() {
        assert!(call("{\"op\": \"nope\"}").is_err());
        assert!(call(&json!({"op": "seal", "public_key": "AAAA", "account_key": "AAAA"}).to_string()).is_err());
    }
}
