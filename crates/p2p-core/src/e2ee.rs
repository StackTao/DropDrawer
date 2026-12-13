//! End-to-end encryption of cloud copies (docs/E2EE.md).
//!
//! `DDE1` is a chunked AES-256-GCM stream (the STREAM construction): each
//! chunk's nonce is the file's random 7-byte prefix, the big-endian chunk
//! index and a last-chunk flag, and every chunk authenticates the 17-byte
//! header. Truncating, reordering, dropping or appending chunks, or editing
//! the header, makes decryption fail. Only primitives WebCrypto offers are
//! used, so a share page can decrypt in the browser.

use std::io::{Read, Write};

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use hkdf::Hkdf;
use rand_core::{OsRng, RngCore};
use sha2::{Digest, Sha256};
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroizing;

pub const MAGIC: &[u8; 4] = b"DDE1";
pub const VERSION: u8 = 1;
pub const HEADER_LEN: usize = 17;
pub const TAG_LEN: usize = 16;
pub const DEFAULT_CHUNK: u32 = 1024 * 1024;
pub const MIN_CHUNK: u32 = 4 * 1024;
/// Upper bound a reader accepts, so a hostile header cannot demand a huge buffer.
pub const MAX_CHUNK: u32 = 16 * 1024 * 1024;
/// Nonce, wrapped 32-byte key and tag.
pub const WRAPPED_KEY_LEN: usize = 12 + 32 + TAG_LEN;
pub const RECOVERY_CODE_LEN: usize = 56;

pub type Key = [u8; 32];

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum E2eeError {
    #[error("not a DropDrawer encrypted file")]
    BadHeader,
    #[error("unsupported encryption version {0}")]
    UnsupportedVersion(u8),
    #[error("chunk size {0} is out of range")]
    BadChunkSize(u32),
    #[error("decryption failed: wrong key or damaged data")]
    Decrypt,
    #[error("the encrypted data ends early")]
    Truncated,
    #[error("data follows the last chunk")]
    TrailingData,
    #[error("invalid recovery code")]
    BadRecoveryCode,
    #[error("invalid key material")]
    BadKey,
    #[error("I/O: {0}")]
    Io(String),
}

impl From<std::io::Error> for E2eeError {
    fn from(err: std::io::Error) -> Self {
        Self::Io(err.to_string())
    }
}

pub type Result<T> = std::result::Result<T, E2eeError>;

/// A fresh random 32-byte key.
pub fn random_key() -> Zeroizing<Key> {
    let mut key = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(key.as_mut());
    key
}

/// The parsed `DDE1` header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Header {
    pub chunk_size: u32,
    pub nonce_prefix: [u8; 7],
}

impl Header {
    pub fn new(chunk_size: u32) -> Result<Self> {
        check_chunk(chunk_size)?;
        let mut nonce_prefix = [0u8; 7];
        OsRng.fill_bytes(&mut nonce_prefix);
        Ok(Self { chunk_size, nonce_prefix })
    }

    pub fn to_bytes(self) -> [u8; HEADER_LEN] {
        let mut out = [0u8; HEADER_LEN];
        out[..4].copy_from_slice(MAGIC);
        out[4] = VERSION;
        out[6..10].copy_from_slice(&self.chunk_size.to_be_bytes());
        out[10..].copy_from_slice(&self.nonce_prefix);
        out
    }

    pub fn parse(bytes: &[u8]) -> Result<Self> {
        if bytes.len() < HEADER_LEN || &bytes[..4] != MAGIC {
            return Err(E2eeError::BadHeader);
        }
        if bytes[4] != VERSION {
            return Err(E2eeError::UnsupportedVersion(bytes[4]));
        }
        if bytes[5] != 0 {
            return Err(E2eeError::BadHeader);
        }
        let chunk_size = u32::from_be_bytes(bytes[6..10].try_into().unwrap());
        check_chunk(chunk_size)?;
        Ok(Self { chunk_size, nonce_prefix: bytes[10..HEADER_LEN].try_into().unwrap() })
    }

    fn nonce(&self, index: u32, last: bool) -> [u8; 12] {
        let mut nonce = [0u8; 12];
        nonce[..7].copy_from_slice(&self.nonce_prefix);
        nonce[7..11].copy_from_slice(&index.to_be_bytes());
        nonce[11] = u8::from(last);
        nonce
    }

    /// Where chunk `index` starts in the encrypted stream.
    pub fn chunk_offset(&self, index: u64) -> u64 {
        HEADER_LEN as u64 + index * (u64::from(self.chunk_size) + TAG_LEN as u64)
    }
}

fn check_chunk(size: u32) -> Result<()> {
    if (MIN_CHUNK..=MAX_CHUNK).contains(&size) {
        Ok(())
    } else {
        Err(E2eeError::BadChunkSize(size))
    }
}

/// Chunks needed for `plain_len` bytes; an empty file still has one.
pub fn chunk_count(plain_len: u64, chunk_size: u32) -> u64 {
    plain_len.div_ceil(u64::from(chunk_size)).max(1)
}

/// Encrypted size of `plain_len` bytes: what the server stores and limits.
pub fn encrypted_len(plain_len: u64, chunk_size: u32) -> u64 {
    HEADER_LEN as u64 + plain_len + TAG_LEN as u64 * chunk_count(plain_len, chunk_size)
}

fn cipher(key: &Key) -> Aes256Gcm {
    Aes256Gcm::new(key.into())
}

/// Encrypts one chunk. Exposed for range work and tests; prefer [`encrypt`].
pub fn seal_chunk(key: &Key, header: &Header, index: u32, last: bool, plain: &[u8]) -> Result<Vec<u8>> {
    let aad = header.to_bytes();
    cipher(key)
        .encrypt(Nonce::from_slice(&header.nonce(index, last)), Payload { msg: plain, aad: &aad })
        .map_err(|_| E2eeError::Decrypt)
}

/// Decrypts chunk `index` of a stream with `header`. A reader serving a byte
/// range fetches the covering chunks (see [`Header::chunk_offset`]) and opens
/// each one; `last` must be true only for the stream's final chunk.
pub fn open_chunk(key: &Key, header: &Header, index: u32, last: bool, sealed: &[u8]) -> Result<Vec<u8>> {
    let aad = header.to_bytes();
    cipher(key)
        .decrypt(Nonce::from_slice(&header.nonce(index, last)), Payload { msg: sealed, aad: &aad })
        .map_err(|_| E2eeError::Decrypt)
}

/// Fills `buf` as far as the reader allows; returns the bytes read.
fn read_full(reader: &mut impl Read, buf: &mut [u8]) -> Result<usize> {
    let mut filled = 0;
    while filled < buf.len() {
        match reader.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e.into()),
        }
    }
    Ok(filled)
}

/// Encrypts all of `reader` into `writer` with a fresh nonce prefix.
/// Returns the number of plaintext bytes.
pub fn encrypt(key: &Key, chunk_size: u32, reader: impl Read, writer: impl Write) -> Result<u64> {
    encrypt_with_header(key, Header::new(chunk_size)?, reader, writer)
}

/// [`encrypt`] with a given header (fixed test vectors, clipboard texts).
pub fn encrypt_with_header(key: &Key, header: Header, mut reader: impl Read, mut writer: impl Write) -> Result<u64> {
    check_chunk(header.chunk_size)?;
    writer.write_all(&header.to_bytes())?;
    let size = header.chunk_size as usize;
    let mut current = Zeroizing::new(vec![0u8; size]);
    let mut next = Zeroizing::new(vec![0u8; size]);
    let mut current_len = read_full(&mut reader, &mut current)?;
    let mut index: u32 = 0;
    let mut total = 0u64;
    loop {
        // Read ahead one chunk to know whether this one is the last.
        let next_len = if current_len == size { read_full(&mut reader, &mut next)? } else { 0 };
        let last = next_len == 0;
        writer.write_all(&seal_chunk(key, &header, index, last, &current[..current_len])?)?;
        total += current_len as u64;
        if last {
            break;
        }
        index = index.checked_add(1).ok_or(E2eeError::BadChunkSize(header.chunk_size))?;
        std::mem::swap(&mut current, &mut next);
        current_len = next_len;
    }
    writer.flush()?;
    Ok(total)
}

/// Decrypts a whole `DDE1` stream. Nothing is trusted until each chunk
/// authenticates; the caller must discard `writer`'s output on error.
/// Returns the number of plaintext bytes.
pub fn decrypt(key: &Key, mut reader: impl Read, mut writer: impl Write) -> Result<u64> {
    let mut head = [0u8; HEADER_LEN];
    if read_full(&mut reader, &mut head)? < HEADER_LEN {
        return Err(E2eeError::BadHeader);
    }
    let header = Header::parse(&head)?;
    let sealed_size = header.chunk_size as usize + TAG_LEN;
    let mut current = vec![0u8; sealed_size];
    let mut next = vec![0u8; sealed_size];
    let mut current_len = read_full(&mut reader, &mut current)?;
    if current_len < TAG_LEN {
        return Err(E2eeError::Truncated);
    }
    let mut index: u32 = 0;
    let mut total = 0u64;
    loop {
        let next_len = if current_len == sealed_size { read_full(&mut reader, &mut next)? } else { 0 };
        let last = next_len == 0;
        let plain = Zeroizing::new(match open_chunk(key, &header, index, last, &current[..current_len]) {
            Ok(plain) => plain,
            // A full chunk that only opens as "not last" means the stream was cut after it.
            Err(_) if last && open_chunk(key, &header, index, false, &current[..current_len]).is_ok() => {
                return Err(E2eeError::Truncated);
            }
            Err(_) if !last && open_chunk(key, &header, index, true, &current[..current_len]).is_ok() => {
                return Err(E2eeError::TrailingData);
            }
            Err(err) => return Err(err),
        });
        writer.write_all(&plain)?;
        total += plain.len() as u64;
        if last {
            break;
        }
        if next_len < TAG_LEN {
            return Err(E2eeError::Truncated);
        }
        index = index.checked_add(1).ok_or(E2eeError::Truncated)?;
        std::mem::swap(&mut current, &mut next);
        current_len = next_len;
    }
    writer.flush()?;
    Ok(total)
}

/// Wraps a 32-byte key under `kek`: nonce ‖ ciphertext ‖ tag. `aad` binds it
/// to where it is stored (see [`content_key_aad`], [`share_key_aad`]).
pub fn wrap_key(kek: &Key, key: &Key, aad: &[u8]) -> Vec<u8> {
    let mut nonce = [0u8; 12];
    OsRng.fill_bytes(&mut nonce);
    let sealed = cipher(kek)
        .encrypt(Nonce::from_slice(&nonce), Payload { msg: key, aad })
        .expect("AES-GCM encryption of 32 bytes cannot fail");
    [nonce.as_slice(), &sealed].concat()
}

pub fn unwrap_key(kek: &Key, wrapped: &[u8], aad: &[u8]) -> Result<Zeroizing<Key>> {
    if wrapped.len() != WRAPPED_KEY_LEN {
        return Err(E2eeError::BadKey);
    }
    let plain = Zeroizing::new(
        cipher(kek)
            .decrypt(Nonce::from_slice(&wrapped[..12]), Payload { msg: &wrapped[12..], aad })
            .map_err(|_| E2eeError::Decrypt)?,
    );
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&plain);
    Ok(key)
}

/// Binds an item's content key to the item's key id: a random id the client
/// picks when it creates the item (the server assigns the item id later)
/// and stores beside the wrapped key.
pub fn content_key_aad(key_id: &str) -> Vec<u8> {
    [b"dd-ck-v1\0".as_slice(), key_id.as_bytes()].concat()
}

/// Binds the recovery copy of the account key to the account.
pub fn recovery_aad(user_id: &str) -> Vec<u8> {
    [b"dd-ak-recovery-v1\0".as_slice(), user_id.as_bytes()].concat()
}

/// A short code both devices show while pairing, so the user can check that
/// the account key goes to the device in their hand (not one the server
/// substituted): eight digits from SHA-256 of the public key.
pub fn key_fingerprint(public_key: &Key) -> String {
    let digest = Sha256::digest([b"dd-fingerprint-v1\0".as_slice(), public_key].concat());
    let n = u64::from_be_bytes(digest[..8].try_into().unwrap()) % 100_000_000;
    format!("{:04} {:04}", n / 10_000, n % 10_000)
}

/// Binds a content key wrapped for a share link to that share (its key id,
/// chosen by the client before the server assigns the share code) and item.
pub fn share_key_aad(share_key_id: &str, item_id: &str) -> Vec<u8> {
    [b"dd-share-v1\0".as_slice(), share_key_id.as_bytes(), b"\0", item_id.as_bytes()].concat()
}

/// A share link's key: derived from the account key, so every device of the
/// account can rebuild the link from the share's key id. It travels only in
/// the link's `#k=` fragment, never to the server.
pub fn share_key(account_key: &Key, share_key_id: &str) -> Zeroizing<Key> {
    let mut okm = Zeroizing::new([0u8; 32]);
    Hkdf::<Sha256>::new(Some(b"dd-share-key-v1"), account_key)
        .expand(share_key_id.as_bytes(), okm.as_mut())
        .expect("32 bytes is a valid HKDF-SHA256 length");
    okm
}

/// Proof that whoever rotated to `new_key` (epoch `epoch`) held the previous
/// account key. Devices that hold it check this before taking the new key,
/// so the server can't hand them a key of its own. It doesn't reveal the new
/// key, so a device left out of the rotation can't use it to get one.
pub fn rotation_proof(old_key: &Key, new_key: &Key, epoch: i64) -> Key {
    let mut okm = [0u8; 32];
    Hkdf::<Sha256>::new(Some(b"dd-rotate-v1"), old_key)
        .expand_multi_info(&[&epoch.to_be_bytes(), new_key], &mut okm)
        .expect("32 bytes is a valid HKDF-SHA256 length");
    okm
}

pub fn rotation_proof_matches(old_key: &Key, new_key: &Key, epoch: i64, proof: &[u8]) -> bool {
    // Compared without an early exit, so timing says nothing about the proof.
    let expected = rotation_proof(old_key, new_key, epoch);
    proof.len() == expected.len() && expected.iter().zip(proof).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
}

/// Random salt in front of every encrypted clipboard text.
pub const CLIP_SALT_LEN: usize = 16;
/// Clipboard texts are at most 64 KiB, so one chunk holds them.
const CLIP_CHUNK: u32 = 64 * 1024;

/// The key of one clipboard text: derived from the account key and the
/// text's own random salt, so no two texts share a key (and a nonce).
pub fn clipboard_key(account_key: &Key, salt: &[u8]) -> Zeroizing<Key> {
    let mut okm = Zeroizing::new([0u8; 32]);
    Hkdf::<Sha256>::new(Some(b"dd-clip-v1"), account_key)
        .expand(salt, okm.as_mut())
        .expect("32 bytes is a valid HKDF-SHA256 length");
    okm
}

/// Clipboard text for the other devices of the account: salt ‖ `DDE1`.
pub fn seal_clipboard(account_key: &Key, text: &[u8]) -> Result<Vec<u8>> {
    let mut salt = [0u8; CLIP_SALT_LEN];
    OsRng.fill_bytes(&mut salt);
    seal_clipboard_with(account_key, salt, Header::new(CLIP_CHUNK)?, text)
}

pub(crate) fn seal_clipboard_with(account_key: &Key, salt: [u8; CLIP_SALT_LEN], header: Header, text: &[u8]) -> Result<Vec<u8>> {
    let mut out = salt.to_vec();
    encrypt_with_header(&clipboard_key(account_key, &salt), header, text, &mut out)?;
    Ok(out)
}

pub fn open_clipboard(account_key: &Key, data: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    if data.len() < CLIP_SALT_LEN + HEADER_LEN + TAG_LEN {
        return Err(E2eeError::BadHeader);
    }
    let (salt, sealed) = data.split_at(CLIP_SALT_LEN);
    let mut out = Zeroizing::new(Vec::new());
    decrypt(&clipboard_key(account_key, salt), sealed, &mut *out)?;
    Ok(out)
}

/// An X25519 key pair for a device. The secret stays in the device's keychain.
pub fn device_keypair() -> (Zeroizing<Key>, Key) {
    let secret = StaticSecret::random_from_rng(OsRng);
    let public = PublicKey::from(&secret);
    (Zeroizing::new(secret.to_bytes()), public.to_bytes())
}

pub fn public_key(secret: &Key) -> Key {
    PublicKey::from(&StaticSecret::from(*secret)).to_bytes()
}

fn seal_key(shared: &[u8; 32], ephemeral: &Key, recipient: &Key) -> Zeroizing<Key> {
    let salt = [ephemeral.as_slice(), recipient.as_slice()].concat();
    let mut okm = Zeroizing::new([0u8; 32]);
    Hkdf::<Sha256>::new(Some(&salt), shared)
        .expand(b"dd-seal-v1", okm.as_mut())
        .expect("32 bytes is a valid HKDF-SHA256 length");
    okm
}

/// Encrypts `plain` (an account key) to a device's public key:
/// ephemeral public key ‖ AES-GCM ciphertext. Only that device can open it.
pub fn seal_to(recipient: &Key, plain: &[u8]) -> Result<Vec<u8>> {
    let ephemeral = StaticSecret::random_from_rng(OsRng);
    let ephemeral_public = PublicKey::from(&ephemeral).to_bytes();
    let shared = ephemeral.diffie_hellman(&PublicKey::from(*recipient));
    if !shared.was_contributory() {
        return Err(E2eeError::BadKey);
    }
    let key = seal_key(shared.as_bytes(), &ephemeral_public, recipient);
    // Each message has its own key, so a fixed nonce is never reused.
    let sealed = cipher(&key)
        .encrypt(Nonce::from_slice(&[0u8; 12]), Payload { msg: plain, aad: b"dd-seal-v1" })
        .map_err(|_| E2eeError::BadKey)?;
    Ok([ephemeral_public.as_slice(), &sealed].concat())
}

pub fn open_sealed(secret: &Key, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    if sealed.len() < 32 + TAG_LEN {
        return Err(E2eeError::BadKey);
    }
    let ephemeral: Key = sealed[..32].try_into().unwrap();
    let secret = StaticSecret::from(*secret);
    let recipient = PublicKey::from(&secret).to_bytes();
    let shared = secret.diffie_hellman(&PublicKey::from(ephemeral));
    if !shared.was_contributory() {
        return Err(E2eeError::BadKey);
    }
    let key = seal_key(shared.as_bytes(), &ephemeral, &recipient);
    cipher(&key)
        .decrypt(Nonce::from_slice(&[0u8; 12]), Payload { msg: &sealed[32..], aad: b"dd-seal-v1" })
        .map(Zeroizing::new)
        .map_err(|_| E2eeError::Decrypt)
}

const CROCKFORD: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/// A new recovery secret and the code shown to the user: 32 random bytes and a
/// 3-byte SHA-256 check, in Crockford Base32 as 8 groups of 7.
pub fn new_recovery_code() -> (Zeroizing<Key>, String) {
    let secret = random_key();
    let code = recovery_code(&secret);
    (secret, code)
}

pub fn recovery_code(secret: &Key) -> String {
    let check = Sha256::digest(secret);
    let mut bytes = Zeroizing::new(Vec::with_capacity(35));
    bytes.extend_from_slice(secret);
    bytes.extend_from_slice(&check[..3]);
    let mut out = String::with_capacity(RECOVERY_CODE_LEN + 7);
    let (mut acc, mut bits) = (0u32, 0u32);
    for &byte in bytes.iter() {
        acc = (acc << 8) | u32::from(byte);
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            out.push(CROCKFORD[((acc >> bits) & 31) as usize] as char);
        }
    }
    // 35 bytes are exactly 56 symbols, so nothing is left over.
    debug_assert_eq!(bits, 0);
    out.as_bytes()
        .chunks(7)
        .map(|group| std::str::from_utf8(group).unwrap())
        .collect::<Vec<_>>()
        .join("-")
}

/// Reads a recovery code, forgiving case, spaces, hyphens and the usual
/// look-alikes (I/L → 1, O → 0). Rejects typos through the check bytes.
pub fn parse_recovery_code(code: &str) -> Result<Zeroizing<Key>> {
    let mut bytes = Zeroizing::new(Vec::with_capacity(35));
    let (mut acc, mut bits, mut symbols) = (0u32, 0u32, 0usize);
    for ch in code.chars() {
        let ch = match ch.to_ascii_uppercase() {
            ' ' | '-' => continue,
            'I' | 'L' => '1',
            'O' => '0',
            other => other,
        };
        let value = CROCKFORD.iter().position(|&c| c as char == ch).ok_or(E2eeError::BadRecoveryCode)?;
        acc = (acc << 5) | value as u32;
        bits += 5;
        symbols += 1;
        if bits >= 8 {
            bits -= 8;
            bytes.push((acc >> bits) as u8);
        }
    }
    if symbols != RECOVERY_CODE_LEN || bytes.len() != 35 {
        return Err(E2eeError::BadRecoveryCode);
    }
    let check = Sha256::digest(&bytes[..32]);
    if check[..3] != bytes[32..] {
        return Err(E2eeError::BadRecoveryCode);
    }
    let mut secret = Zeroizing::new([0u8; 32]);
    secret.copy_from_slice(&bytes[..32]);
    Ok(secret)
}

/// The key that wraps the account key for recovery.
pub fn recovery_kek(secret: &Key) -> Zeroizing<Key> {
    let mut okm = Zeroizing::new([0u8; 32]);
    Hkdf::<Sha256>::new(Some(b"dd-recovery-v1"), secret)
        .expand(b"account-key-wrap", okm.as_mut())
        .expect("32 bytes is a valid HKDF-SHA256 length");
    okm
}

/// Keyed BLAKE3 of an encrypted item's plaintext: devices of one account can
/// match copies; the server cannot tell two items share content.
pub fn keyed_digest(account_key: &Key, plain: impl Read) -> Result<String> {
    let key = blake3::derive_key("DropDrawer e2ee item digest v1", account_key);
    let mut hasher = blake3::Hasher::new_keyed(&key);
    hasher.update_reader(plain)?;
    Ok(hasher.finalize().to_hex().to_string())
}

#[cfg(test)]
#[path = "e2ee_tests.rs"]
mod tests;
