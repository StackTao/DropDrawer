//! RSA-SHA256 and AES-256-GCM for Alipay and WeChat Pay, on `ring`.
//!
//! Keys arrive the way the providers hand them out: PEM, or bare base64 of
//! the DER. Private keys must be PKCS#8; public keys may be X.509
//! SubjectPublicKeyInfo (what both providers publish) or PKCS#1.

use anyhow::{anyhow, bail, Context};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use ring::{
    aead,
    rand::SystemRandom,
    signature::{self, RsaKeyPair, UnparsedPublicKey},
};

/// DER bytes of a PEM block or bare base64 key.
pub fn key_der(text: &str) -> anyhow::Result<Vec<u8>> {
    let body: String = text
        .lines()
        .filter(|line| !line.trim_start().starts_with("-----"))
        .flat_map(|line| line.chars())
        .filter(|c| !c.is_whitespace())
        .collect();
    if body.is_empty() {
        bail!("empty key");
    }
    STANDARD.decode(body).context("key is not base64")
}

/// Base64 RSA-SHA256 (PKCS#1 v1.5) signature of `message`.
pub fn rsa_sign(private_key: &str, message: &[u8]) -> anyhow::Result<String> {
    let pair = RsaKeyPair::from_pkcs8(&key_der(private_key)?)
        .map_err(|e| anyhow!("private key must be RSA PKCS#8: {e}"))?;
    let mut sig = vec![0; pair.public().modulus_len()];
    pair.sign(&signature::RSA_PKCS1_SHA256, &SystemRandom::new(), message, &mut sig)
        .map_err(|_| anyhow!("signing failed"))?;
    Ok(STANDARD.encode(sig))
}

/// Whether `signature_b64` is a valid RSA-SHA256 signature of `message`.
pub fn rsa_verify(public_key: &str, message: &[u8], signature_b64: &str) -> bool {
    let (Ok(der), Ok(sig)) = (key_der(public_key), STANDARD.decode(signature_b64.trim())) else {
        return false;
    };
    let Some(pkcs1) = rsa_public_pkcs1(&der) else {
        return false;
    };
    UnparsedPublicKey::new(&signature::RSA_PKCS1_2048_8192_SHA256, pkcs1)
        .verify(message, &sig)
        .is_ok()
}

/// One DER element: (tag, contents, rest).
fn der_element(input: &[u8]) -> Option<(u8, &[u8], &[u8])> {
    let (&tag, rest) = input.split_first()?;
    let (&first, rest) = rest.split_first()?;
    let (len, rest) = if first < 0x80 {
        (first as usize, rest)
    } else {
        let n = (first & 0x7f) as usize;
        if n == 0 || n > 4 || rest.len() < n {
            return None;
        }
        let len = rest[..n].iter().fold(0usize, |acc, &b| (acc << 8) | b as usize);
        (len, &rest[n..])
    };
    (rest.len() >= len).then(|| (tag, &rest[..len], &rest[len..]))
}

/// The PKCS#1 `RSAPublicKey` inside an SPKI, or the input if it already is one.
fn rsa_public_pkcs1(der: &[u8]) -> Option<&[u8]> {
    let (tag, outer, _) = der_element(der)?;
    if tag != 0x30 {
        return None;
    }
    let (first_tag, _, after_first) = der_element(outer)?;
    match first_tag {
        // PKCS#1: SEQUENCE { INTEGER n, INTEGER e }.
        0x02 => Some(der),
        // SPKI: SEQUENCE { AlgorithmIdentifier, BIT STRING { 0x00, RSAPublicKey } }.
        0x30 => {
            let (bits_tag, bits, _) = der_element(after_first)?;
            match (bits_tag, bits.split_first()) {
                (0x03, Some((0, key))) => Some(key),
                _ => None,
            }
        }
        _ => None,
    }
}

/// AEAD_AES_256_GCM decryption of a base64 `ciphertext` (with its tag).
pub fn aes_gcm_open(key: &[u8], nonce: &[u8], aad: &[u8], ciphertext_b64: &str) -> anyhow::Result<Vec<u8>> {
    let key = aead::LessSafeKey::new(
        aead::UnboundKey::new(&aead::AES_256_GCM, key).map_err(|_| anyhow!("key must be 32 bytes"))?,
    );
    let nonce = aead::Nonce::try_assume_unique_for_key(nonce).map_err(|_| anyhow!("nonce must be 12 bytes"))?;
    let mut data = STANDARD.decode(ciphertext_b64.trim()).context("ciphertext is not base64")?;
    let plain = key
        .open_in_place(nonce, aead::Aad::from(aad), &mut data)
        .map_err(|_| anyhow!("decryption failed"))?;
    Ok(plain.to_vec())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A 2048-bit RSA key made for these tests only; it signs nothing real.
    pub(crate) const TEST_PRIVATE_KEY: &str = include_str!("testdata/test_rsa_pkcs8.pem");
    pub(crate) const TEST_PUBLIC_KEY: &str = include_str!("testdata/test_rsa_spki.pem");

    #[test]
    fn rsa_signatures_round_trip_with_spki_and_bare_base64_keys() {
        let sig = rsa_sign(TEST_PRIVATE_KEY, b"amount=12.00").unwrap();
        assert!(rsa_verify(TEST_PUBLIC_KEY, b"amount=12.00", &sig));
        assert!(!rsa_verify(TEST_PUBLIC_KEY, b"amount=0.01", &sig));
        let bare: String = TEST_PUBLIC_KEY.lines().filter(|l| !l.starts_with("-----")).collect();
        assert!(rsa_verify(&bare, b"amount=12.00", &sig));
        assert!(!rsa_verify("not a key", b"amount=12.00", &sig));
        assert!(!rsa_verify(TEST_PUBLIC_KEY, b"amount=12.00", "AAAA"));
    }

    #[test]
    fn aes_gcm_opens_what_it_sealed_and_rejects_tampering() {
        let key = [7u8; 32];
        let nonce = *b"0123456789ab";
        let sealing = aead::LessSafeKey::new(aead::UnboundKey::new(&aead::AES_256_GCM, &key).unwrap());
        let mut data = b"{\"trade_state\":\"SUCCESS\"}".to_vec();
        sealing
            .seal_in_place_append_tag(aead::Nonce::assume_unique_for_key(nonce), aead::Aad::from(b"transaction"), &mut data)
            .unwrap();
        let sealed = STANDARD.encode(&data);
        assert_eq!(aes_gcm_open(&key, &nonce, b"transaction", &sealed).unwrap(), b"{\"trade_state\":\"SUCCESS\"}");
        assert!(aes_gcm_open(&key, &nonce, b"other", &sealed).is_err());
    }
}
