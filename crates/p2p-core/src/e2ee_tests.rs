use super::*;

const CHUNK: u32 = MIN_CHUNK;

fn pattern(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i * 31 % 251) as u8).collect()
}

fn seal(key: &Key, plain: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    assert_eq!(encrypt(key, CHUNK, plain, &mut out).unwrap(), plain.len() as u64);
    out
}

fn open(key: &Key, sealed: &[u8]) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    decrypt(key, sealed, &mut out).map(|n| {
        assert_eq!(n, out.len() as u64);
        out
    })
}

#[test]
fn round_trips_every_chunk_boundary() {
    let key = random_key();
    let c = CHUNK as usize;
    for len in [0, 1, c - 1, c, c + 1, 2 * c, 3 * c + 17] {
        let plain = pattern(len);
        let sealed = seal(&key, &plain);
        assert_eq!(sealed.len() as u64, encrypted_len(len as u64, CHUNK), "len {len}");
        assert_eq!(&sealed[..4], MAGIC);
        assert_eq!(open(&key, &sealed).unwrap(), plain, "len {len}");
    }
}

#[test]
fn the_same_plaintext_never_encrypts_the_same_way() {
    let key = random_key();
    let plain = pattern(1000);
    assert_ne!(seal(&key, &plain), seal(&key, &plain));
}

#[test]
fn any_flipped_byte_is_rejected() {
    let key = random_key();
    let sealed = seal(&key, &pattern(2 * CHUNK as usize + 10));
    for at in [0, 4, 5, 7, 12, HEADER_LEN, HEADER_LEN + 100, sealed.len() / 2, sealed.len() - 1] {
        let mut bad = sealed.clone();
        bad[at] ^= 0x01;
        assert!(open(&key, &bad).is_err(), "flip at {at}");
    }
}

#[test]
fn truncation_reordering_and_trailing_data_are_rejected() {
    let key = random_key();
    let c = CHUNK as usize;
    let sealed = seal(&key, &pattern(3 * c));
    let chunk = c + TAG_LEN;
    // Cut exactly after a chunk: every remaining chunk is intact, but none is marked last.
    assert_eq!(open(&key, &sealed[..HEADER_LEN + 2 * chunk]), Err(E2eeError::Truncated));
    assert_eq!(open(&key, &sealed[..HEADER_LEN]), Err(E2eeError::Truncated));
    assert!(open(&key, &sealed[..sealed.len() - 1]).is_err());
    // Swap the first two chunks.
    let mut swapped = sealed[..HEADER_LEN].to_vec();
    swapped.extend_from_slice(&sealed[HEADER_LEN + chunk..HEADER_LEN + 2 * chunk]);
    swapped.extend_from_slice(&sealed[HEADER_LEN..HEADER_LEN + chunk]);
    swapped.extend_from_slice(&sealed[HEADER_LEN + 2 * chunk..]);
    assert_eq!(open(&key, &swapped), Err(E2eeError::Decrypt));
    // Anything after a full last chunk is reported as such.
    let full = seal(&key, &pattern(c));
    let mut extended = full.clone();
    extended.extend_from_slice(b"more");
    assert_eq!(open(&key, &extended), Err(E2eeError::TrailingData));
    // After a short last chunk the extra bytes join it, and it no longer authenticates.
    let short = seal(&key, b"hi");
    let mut extended = short.clone();
    extended.extend_from_slice(&short[HEADER_LEN..]);
    assert_eq!(open(&key, &extended), Err(E2eeError::Decrypt));
}

#[test]
fn the_wrong_key_and_bad_headers_are_rejected() {
    let key = random_key();
    let sealed = seal(&key, b"secret");
    assert_eq!(open(&random_key(), &sealed), Err(E2eeError::Decrypt));
    assert_eq!(open(&key, b"DDE"), Err(E2eeError::BadHeader));
    let mut other_version = sealed.clone();
    other_version[4] = 2;
    assert_eq!(open(&key, &other_version), Err(E2eeError::UnsupportedVersion(2)));
    let mut huge = sealed.clone();
    huge[6..10].copy_from_slice(&(MAX_CHUNK + 1).to_be_bytes());
    assert_eq!(open(&key, &huge), Err(E2eeError::BadChunkSize(MAX_CHUNK + 1)));
    assert!(Header::new(MIN_CHUNK - 1).is_err());
}

#[test]
fn single_chunks_open_for_ranged_reads() {
    let key = random_key();
    let c = CHUNK as usize;
    let plain = pattern(2 * c + 100);
    let sealed = seal(&key, &plain);
    let header = Header::parse(&sealed).unwrap();
    let chunk = |i: u64| {
        let start = header.chunk_offset(i) as usize;
        &sealed[start..(start + c + TAG_LEN).min(sealed.len())]
    };
    assert_eq!(open_chunk(&key, &header, 1, false, chunk(1)).unwrap(), &plain[c..2 * c]);
    assert_eq!(open_chunk(&key, &header, 2, true, chunk(2)).unwrap(), &plain[2 * c..]);
    // Chunk 1 claimed as chunk 0, or as last, does not open.
    assert!(open_chunk(&key, &header, 0, false, chunk(1)).is_err());
    assert!(open_chunk(&key, &header, 1, true, chunk(1)).is_err());
}

#[test]
fn wrapped_keys_open_only_with_the_same_kek_and_binding() {
    let kek = random_key();
    let content = random_key();
    let aad = content_key_aad("item-1");
    let wrapped = wrap_key(&kek, &content, &aad);
    assert_eq!(wrapped.len(), WRAPPED_KEY_LEN);
    assert_eq!(*unwrap_key(&kek, &wrapped, &aad).unwrap(), *content);
    assert_eq!(unwrap_key(&kek, &wrapped, &content_key_aad("item-2")), Err(E2eeError::Decrypt));
    assert_eq!(unwrap_key(&random_key(), &wrapped, &aad), Err(E2eeError::Decrypt));
    assert_eq!(unwrap_key(&kek, &wrapped[1..], &aad), Err(E2eeError::BadKey));
    // Share bindings cannot be confused by moving the separator.
    assert_ne!(share_key_aad("ab", "c"), share_key_aad("a", "bc"));
    assert_ne!(share_key_aad("s", "i"), content_key_aad("i"));
}

#[test]
fn sealed_account_keys_open_only_on_the_recipient_device() {
    let (secret, public) = device_keypair();
    assert_eq!(public_key(&secret), public);
    let account = random_key();
    let sealed = seal_to(&public, account.as_slice()).unwrap();
    assert_eq!(open_sealed(&secret, &sealed).unwrap().as_slice(), account.as_slice());
    let (other, _) = device_keypair();
    assert_eq!(open_sealed(&other, &sealed), Err(E2eeError::Decrypt));
    let mut tampered = sealed.clone();
    tampered[40] ^= 1;
    assert_eq!(open_sealed(&secret, &tampered), Err(E2eeError::Decrypt));
    // A low-order public key would make the shared secret predictable.
    assert_eq!(seal_to(&[0u8; 32], b"k"), Err(E2eeError::BadKey));
}

#[test]
fn recovery_codes_round_trip_and_catch_typos() {
    let (secret, code) = new_recovery_code();
    assert_eq!(code.len(), RECOVERY_CODE_LEN + 7);
    assert_eq!(code.split('-').count(), 8);
    assert!(code.split('-').all(|group| group.len() == 7));
    assert_eq!(*parse_recovery_code(&code).unwrap(), *secret);
    // Lowercase, spaces and look-alike letters are forgiven.
    let relaxed = code.to_lowercase().replace('-', " ").replace('1', "l").replace('0', "o");
    assert_eq!(*parse_recovery_code(&relaxed).unwrap(), *secret);
    // One wrong symbol fails the check.
    let mut typo: Vec<char> = code.chars().collect();
    typo[3] = if typo[3] == 'A' { 'B' } else { 'A' };
    let typo: String = typo.into_iter().collect();
    assert_eq!(parse_recovery_code(&typo), Err(E2eeError::BadRecoveryCode));
    assert_eq!(parse_recovery_code(&code[..code.len() - 1]), Err(E2eeError::BadRecoveryCode));
    assert_eq!(parse_recovery_code("U"), Err(E2eeError::BadRecoveryCode));
    // The recovery key differs from the secret and is stable.
    assert_ne!(*recovery_kek(&secret), *secret);
    assert_eq!(*recovery_kek(&secret), *recovery_kek(&secret));
}

#[test]
fn keyed_digests_depend_on_the_account() {
    let a = random_key();
    let b = random_key();
    let data = pattern(5000);
    let digest = keyed_digest(&a, data.as_slice()).unwrap();
    assert_eq!(digest, keyed_digest(&a, data.as_slice()).unwrap());
    assert_ne!(digest, keyed_digest(&b, data.as_slice()).unwrap());
    assert_ne!(digest, blake3::hash(&data).to_hex().to_string());
}

/// Fixed vectors other implementations (the share page's WebCrypto code)
/// check themselves against: `tests/e2ee_vectors.json`.
#[test]
fn matches_the_published_test_vectors() {
    let raw = include_str!("../tests/e2ee_vectors.json");
    let vectors: serde_json::Value = serde_json::from_str(raw).unwrap();
    for v in vectors["stream"].as_array().unwrap() {
        let key: Key = hex(&v["key"]).try_into().unwrap();
        let header = Header {
            chunk_size: v["chunk_size"].as_u64().unwrap() as u32,
            nonce_prefix: hex(&v["nonce_prefix"]).try_into().unwrap(),
        };
        let plain = hex(&v["plaintext"]);
        let mut sealed = Vec::new();
        encrypt_with_header(&key, header, plain.as_slice(), &mut sealed).unwrap();
        assert_eq!(sealed, hex(&v["ciphertext"]), "{}", v["name"]);
        assert_eq!(open(&key, &sealed).unwrap(), plain);
    }
}

/// Share links: the share key comes from the account key and the share's
/// key id, and wraps each item's content key for that share and item.
#[test]
fn matches_the_published_share_vectors() {
    let raw = include_str!("../tests/e2ee_vectors.json");
    let vectors: serde_json::Value = serde_json::from_str(raw).unwrap();
    for v in vectors["share"].as_array().unwrap() {
        let account: Key = hex(&v["account_key"]).try_into().unwrap();
        let id = v["share_key_id"].as_str().unwrap();
        let share = share_key(&account, id);
        assert_eq!(share.to_vec(), hex(&v["share_key"]));
        let aad = share_key_aad(id, v["item_id"].as_str().unwrap());
        let content = unwrap_key(&share, &hex(&v["wrapped_key"]), &aad).unwrap();
        assert_eq!(content.to_vec(), hex(&v["content_key"]));
        assert_eq!(unwrap_key(&share, &hex(&v["wrapped_key"]), &share_key_aad(id, "other")), Err(E2eeError::Decrypt));
        assert_ne!(*share_key(&account, "other"), *share);
    }
}

#[test]
fn matches_the_published_clipboard_vectors() {
    let raw = include_str!("../tests/e2ee_vectors.json");
    let vectors: serde_json::Value = serde_json::from_str(raw).unwrap();
    for v in vectors["clipboard"].as_array().unwrap() {
        let account: Key = hex(&v["account_key"]).try_into().unwrap();
        let salt: [u8; CLIP_SALT_LEN] = hex(&v["salt"]).try_into().unwrap();
        assert_eq!(clipboard_key(&account, &salt).to_vec(), hex(&v["clipboard_key"]));
        let header = Header {
            chunk_size: v["chunk_size"].as_u64().unwrap() as u32,
            nonce_prefix: hex(&v["nonce_prefix"]).try_into().unwrap(),
        };
        let text = hex(&v["text"]);
        assert_eq!(seal_clipboard_with(&account, salt, header, &text).unwrap(), hex(&v["data"]));
        assert_eq!(*open_clipboard(&account, &hex(&v["data"])).unwrap(), text);
        // Another account's key, or a changed salt, doesn't open it.
        assert!(open_clipboard(&[9u8; 32], &hex(&v["data"])).is_err());
        let mut moved = hex(&v["data"]);
        moved[0] ^= 1;
        assert!(open_clipboard(&account, &moved).is_err());
    }
}

#[test]
fn matches_the_published_rotation_vectors() {
    let raw = include_str!("../tests/e2ee_vectors.json");
    let vectors: serde_json::Value = serde_json::from_str(raw).unwrap();
    for v in vectors["rotation"].as_array().unwrap() {
        let old: Key = hex(&v["account_key"]).try_into().unwrap();
        let new: Key = hex(&v["new_account_key"]).try_into().unwrap();
        let epoch = v["key_epoch"].as_i64().unwrap();
        let proof = hex(&v["proof"]);
        assert_eq!(rotation_proof(&old, &new, epoch).to_vec(), proof);
        assert!(rotation_proof_matches(&old, &new, epoch, &proof));
        assert!(!rotation_proof_matches(&old, &new, epoch + 1, &proof));
        assert!(!rotation_proof_matches(&old, &[1u8; 32], epoch, &proof), "a key the server picked");
        assert!(!rotation_proof_matches(&[1u8; 32], &new, epoch, &proof));
        assert!(!rotation_proof_matches(&old, &new, epoch, &proof[..31]));
    }
}

#[test]
fn clipboard_texts_never_share_a_key() {
    let account = [5u8; 32];
    let a = seal_clipboard(&account, b"same").unwrap();
    let b = seal_clipboard(&account, b"same").unwrap();
    assert_ne!(a[..CLIP_SALT_LEN], b[..CLIP_SALT_LEN]);
    assert_eq!(*open_clipboard(&account, &b).unwrap(), b"same");
    assert!(open_clipboard(&account, &a[..20]).is_err());
}

fn hex(value: &serde_json::Value) -> Vec<u8> {
    let s = value.as_str().unwrap();
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}
