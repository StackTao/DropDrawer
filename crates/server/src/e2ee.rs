//! End-to-end encryption, server side (docs/E2EE.md). The server stores keys
//! that are wrapped or public and checks only their shape: it never sees a
//! key that opens anything. `DDE1` sizes follow `p2p-core/src/e2ee.rs`.

use base64::{engine::general_purpose::STANDARD, Engine};
use protocol::{ItemEncryption, ShareKeys};

pub const SCHEME: &str = "dde1";
pub const MAGIC: &[u8; 4] = b"DDE1";
const HEADER_LEN: u64 = 17;
const TAG_LEN: u64 = 16;
const MIN_CHUNK: u32 = 4 * 1024;
const MAX_CHUNK: u32 = 16 * 1024 * 1024;
/// X25519 public key.
pub const PUBLIC_KEY_LEN: usize = 32;
/// A 32-byte key wrapped with AES-GCM: nonce ‖ ciphertext ‖ tag.
pub const WRAPPED_KEY_LEN: usize = 12 + 32 + 16;
/// The account key sealed to a device: ephemeral public key ‖ ciphertext ‖ tag.
pub const SEALED_KEY_LEN: usize = 32 + 32 + 16;

/// Decoded length of standard base64, or None if it isn't base64.
pub fn decoded_len(value: &str) -> Option<usize> {
    STANDARD.decode(value).ok().map(|b| b.len())
}

pub fn is_key(value: &str, len: usize) -> bool {
    value.len() <= 128 && decoded_len(value) == Some(len)
}

/// Stored size of `plain` bytes in `DDE1` with `chunk`-byte chunks.
pub fn encrypted_len(plain: u64, chunk: u32) -> Option<u64> {
    let chunks = plain.div_ceil(u64::from(chunk)).max(1);
    HEADER_LEN.checked_add(plain)?.checked_add(TAG_LEN.checked_mul(chunks)?)
}

/// An encrypted file name: a sealed name of up to 1 KiB.
const MAX_SEALED_NAME: usize = 2048;
/// Random salt in front of an encrypted clipboard text (p2p-core `CLIP_SALT_LEN`).
const CLIP_SALT_LEN: usize = 16;

/// Whether a clipboard text of at most `max_plain` bytes is salt ‖ `DDE1`
/// in base64, as `seal_clipboard` writes it.
pub fn is_sealed_clip(value: &str, max_plain: usize) -> bool {
    let max_len = CLIP_SALT_LEN as u64 + encrypted_len(max_plain as u64, 64 * 1024).unwrap_or(0);
    value.len() as u64 <= max_len.div_ceil(3) * 4
        && STANDARD.decode(value).is_ok_and(|b| {
            b.len() as u64 >= CLIP_SALT_LEN as u64 + HEADER_LEN + TAG_LEN && b[CLIP_SALT_LEN..].starts_with(MAGIC)
        })
}

/// Whether an inline value (text or thumbnail) is base64 `DDE1` ciphertext.
pub fn is_sealed_inline(value: &str) -> bool {
    STANDARD
        .decode(value)
        .is_ok_and(|b| b.len() as u64 >= HEADER_LEN + TAG_LEN && b.starts_with(MAGIC))
}

#[derive(Debug, PartialEq, Eq)]
pub enum Invalid {
    /// The account hasn't turned encryption on.
    NotEnabled,
    /// Written with an account key that has since been replaced.
    StaleEpoch,
    Malformed,
}

/// Checks a new item's encryption record against the account's key epoch and
/// the item's stored `size`, text and thumbnail.
pub fn check_item(
    enc: &ItemEncryption,
    account_epoch: Option<i64>,
    size: u64,
    text: Option<&str>,
    thumbnail: Option<&str>,
) -> Result<(), Invalid> {
    let epoch = account_epoch.ok_or(Invalid::NotEnabled)?;
    if enc.key_epoch != epoch {
        return Err(Invalid::StaleEpoch);
    }
    let well_formed = enc.scheme == SCHEME
        && (MIN_CHUNK..=MAX_CHUNK).contains(&enc.chunk_size)
        && is_key(&enc.wrapped_key, WRAPPED_KEY_LEN)
        && is_key_id(&enc.key_id)
        && encrypted_len(enc.plain_size, enc.chunk_size) == Some(size)
        && text.is_none_or(is_sealed_inline)
        && thumbnail.is_none_or(is_sealed_inline)
        && enc.sealed_name.as_deref().is_none_or(|n| n.len() <= MAX_SEALED_NAME && is_sealed_inline(n));
    if well_formed { Ok(()) } else { Err(Invalid::Malformed) }
}

pub(crate) fn is_key_id(id: &str) -> bool {
    (1..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// Checks a new share link's wrapped keys: exactly one per encrypted item
/// (`encrypted`), none otherwise. A link without encrypted items has no keys.
pub fn check_share_keys(keys: Option<&ShareKeys>, encrypted: &[&str]) -> Result<(), Invalid> {
    let Some(keys) = keys else {
        return if encrypted.is_empty() { Ok(()) } else { Err(Invalid::Malformed) };
    };
    let well_formed = !encrypted.is_empty()
        && is_key_id(&keys.key_id)
        && keys.items.len() == encrypted.len()
        && encrypted.iter().all(|id| keys.items.get(*id).is_some_and(|w| is_key(w, WRAPPED_KEY_LEN)));
    if well_formed { Ok(()) } else { Err(Invalid::Malformed) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(plain_size: u64) -> ItemEncryption {
        ItemEncryption {
            scheme: SCHEME.into(),
            chunk_size: 1024 * 1024,
            key_epoch: 1,
            wrapped_key: STANDARD.encode([7u8; WRAPPED_KEY_LEN]),
            key_id: "4f1c".into(),
            plain_size,
            sealed_name: None,
        }
    }

    #[test]
    fn share_keys_cover_exactly_the_encrypted_items() {
        let wrapped = STANDARD.encode([7u8; WRAPPED_KEY_LEN]);
        let keys = |pairs: &[(&str, &str)]| ShareKeys {
            key_id: "s7Kq2".into(),
            items: pairs.iter().map(|(a, b)| (a.to_string(), b.to_string())).collect(),
        };
        assert_eq!(check_share_keys(None, &[]), Ok(()));
        assert_eq!(check_share_keys(None, &["a"]), Err(Invalid::Malformed));
        assert_eq!(check_share_keys(Some(&keys(&[("a", &wrapped)])), &["a"]), Ok(()));
        assert_eq!(check_share_keys(Some(&keys(&[("a", &wrapped)])), &[]), Err(Invalid::Malformed));
        assert_eq!(check_share_keys(Some(&keys(&[("a", &wrapped), ("b", &wrapped)])), &["a"]), Err(Invalid::Malformed));
        assert_eq!(check_share_keys(Some(&keys(&[("b", &wrapped)])), &["a"]), Err(Invalid::Malformed));
        assert_eq!(check_share_keys(Some(&keys(&[("a", "c2hvcnQ=")])), &["a"]), Err(Invalid::Malformed));
        let mut bad_id = keys(&[("a", &wrapped)]);
        bad_id.key_id = "a b".into();
        assert_eq!(check_share_keys(Some(&bad_id), &["a"]), Err(Invalid::Malformed));
    }

    #[test]
    fn clipboard_texts_must_be_sealed_and_small() {
        let clip = |body: usize| STANDARD.encode([[1u8; 16].as_slice(), MAGIC, &vec![0u8; body]].concat());
        assert!(is_sealed_clip(&clip(29), 64 * 1024));
        assert!(!is_sealed_clip(&STANDARD.encode(b"hello world, plain text here!!!!!!!!!!!!!!!!!!!"), 64 * 1024));
        assert!(!is_sealed_clip(&clip(10), 64 * 1024), "too short for a header and a tag");
        assert!(is_sealed_clip(&clip(13 + 64 * 1024 + 16), 64 * 1024));
        assert!(!is_sealed_clip(&clip(13 + 64 * 1024 + 16 + 3), 64 * 1024));
    }

    #[test]
    fn sizes_match_the_kernel() {
        // Same cases as p2p-core's `encrypted_len` tests.
        assert_eq!(encrypted_len(0, 4096), Some(17 + 16));
        assert_eq!(encrypted_len(4096, 4096), Some(17 + 4096 + 16));
        assert_eq!(encrypted_len(4097, 4096), Some(17 + 4097 + 32));
        assert_eq!(encrypted_len(u64::MAX, 4096), None);
    }

    #[test]
    fn item_records_are_checked() {
        let sealed = STANDARD.encode([MAGIC.as_slice(), &[0u8; 40]].concat());
        let size = encrypted_len(10, 1024 * 1024).unwrap();
        assert_eq!(check_item(&record(10), Some(1), size, Some(&sealed), None), Ok(()));
        assert_eq!(check_item(&record(10), None, size, None, None), Err(Invalid::NotEnabled));
        assert_eq!(check_item(&record(10), Some(2), size, None, None), Err(Invalid::StaleEpoch));
        assert_eq!(check_item(&record(10), Some(1), 10, None, None), Err(Invalid::Malformed));
        assert_eq!(check_item(&record(10), Some(1), size, Some("aGVsbG8="), None), Err(Invalid::Malformed));
        assert_eq!(check_item(&record(10), Some(1), size, None, Some("not base64!")), Err(Invalid::Malformed));
        let mut odd = record(10);
        odd.chunk_size = 100;
        assert_eq!(check_item(&odd, Some(1), size, None, None), Err(Invalid::Malformed));
        let mut bad_id = record(10);
        bad_id.key_id = "a/b".into();
        assert_eq!(check_item(&bad_id, Some(1), size, None, None), Err(Invalid::Malformed));
        let mut named = record(10);
        named.sealed_name = Some(sealed.clone());
        assert_eq!(check_item(&named, Some(1), size, None, None), Ok(()));
        named.sealed_name = Some("cmVwb3J0LnBkZg==".into());
        assert_eq!(check_item(&named, Some(1), size, None, None), Err(Invalid::Malformed));
        named.sealed_name = Some(STANDARD.encode([MAGIC.as_slice(), &[0u8; 2000]].concat()));
        assert_eq!(check_item(&named, Some(1), size, None, None), Err(Invalid::Malformed));
        let mut short = record(10);
        short.wrapped_key = STANDARD.encode([1u8; 32]);
        assert_eq!(check_item(&short, Some(1), size, None, None), Err(Invalid::Malformed));
    }
}
