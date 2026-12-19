use std::fs;
use std::path::Path;

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use hkdf::Hkdf;
use rand::rngs::OsRng;
use rand::RngCore;
use sha2::{Digest, Sha256};

use crate::protocol::{QktpHeader, FLAG_ENCRYPTED, QKTP_HEADER_LEN};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CryptoError {
    InvalidPacket,
    ReplayRejected,
    DecryptFailed,
    InvalidSignature,
    InvalidKey,
    IoError(String),
}

pub fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    bytes_to_hex(&digest)
}

pub fn bytes_to_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(HEX[(b >> 4) as usize] as char);
        s.push(HEX[(b & 0x0F) as usize] as char);
    }
    s
}

/// Persistent Ed25519 identity keypair.
#[derive(Clone)]
pub struct IdentityKeypair {
    signing: SigningKey,
    pub fingerprint_hex: String,
}

impl IdentityKeypair {
    pub fn load_or_create(identity_dir: Option<&Path>) -> Result<Self, CryptoError> {
        if let Some(dir) = identity_dir {
            fs::create_dir_all(dir).map_err(|e| CryptoError::IoError(e.to_string()))?;
            let key_path = dir.join("identity_ed25519.key");
            if key_path.exists() {
                let raw = fs::read(&key_path).map_err(|e| CryptoError::IoError(e.to_string()))?;
                if raw.len() == 32 {
                    let mut seed = [0u8; 32];
                    seed.copy_from_slice(&raw);
                    let signing = SigningKey::from_bytes(&seed);
                    let fp = sha256_hex(signing.verifying_key().as_bytes());
                    return Ok(Self {
                        signing,
                        fingerprint_hex: fp,
                    });
                }
            }
            let mut seed = [0u8; 32];
            OsRng.fill_bytes(&mut seed);
            let signing = SigningKey::from_bytes(&seed);
            let tmp_path = dir.join("identity_ed25519.key.tmp");
            fs::write(&tmp_path, &seed).map_err(|e| CryptoError::IoError(e.to_string()))?;
            fs::rename(&tmp_path, &key_path).map_err(|e| CryptoError::IoError(e.to_string()))?;
            let fp = sha256_hex(signing.verifying_key().as_bytes());
            Ok(Self {
                signing,
                fingerprint_hex: fp,
            })
        } else {
            let mut seed = [0u8; 32];
            OsRng.fill_bytes(&mut seed);
            let signing = SigningKey::from_bytes(&seed);
            let fp = sha256_hex(signing.verifying_key().as_bytes());
            Ok(Self {
                signing,
                fingerprint_hex: fp,
            })
        }
    }

    pub fn public_bytes(&self) -> [u8; 32] {
        self.signing.verifying_key().to_bytes()
    }

    pub fn sign(&self, msg: &[u8]) -> [u8; 64] {
        self.signing.sign(msg).to_bytes()
    }

    pub fn verify_pk(pk_bytes: &[u8; 32], msg: &[u8], sig_bytes: &[u8; 64]) -> Result<(), CryptoError> {
        let vk = VerifyingKey::from_bytes(pk_bytes).map_err(|_| CryptoError::InvalidKey)?;
        let sig = Signature::from_bytes(sig_bytes);
        vk.verify(msg, &sig).map_err(|_| CryptoError::InvalidSignature)
    }
}

/// 2048-bit sliding anti-replay window.
#[derive(Debug, Clone)]
pub struct ReplayWindow {
    initialized: bool,
    max_seq: u64,
    bitmap: [u64; 32], // 32 * 64 = 2048 bits; bit 0 of word 0 represents `max_seq`
}

impl ReplayWindow {
    pub const WINDOW_BITS: u64 = 2048;

    pub fn new() -> Self {
        Self {
            initialized: false,
            max_seq: 0,
            bitmap: [0u64; 32],
        }
    }

    /// Check whether `seq` is acceptable WITHOUT mutating the window (must be called before AEAD).
    pub fn check(&self, seq: u64) -> bool {
        if seq == 0 {
            return false;
        }
        if !self.initialized {
            return true;
        }
        if seq > self.max_seq {
            return true;
        }
        let diff = self.max_seq - seq;
        if diff >= Self::WINDOW_BITS {
            return false;
        }
        let word = (diff / 64) as usize;
        let bit = (diff % 64) as u32;
        (self.bitmap[word] & (1u64 << bit)) == 0
    }

    /// Commit `seq` into the window AFTER AEAD authentication succeeds.
    pub fn accept(&mut self, seq: u64) -> bool {
        if !self.check(seq) {
            return false;
        }
        if !self.initialized {
            self.initialized = true;
            self.max_seq = seq;
            self.bitmap = [0u64; 32];
            self.bitmap[0] = 1;
            return true;
        }
        if seq > self.max_seq {
            let shift = seq - self.max_seq;
            self.shift_left(shift);
            self.max_seq = seq;
            self.bitmap[0] |= 1;
        } else {
            let diff = self.max_seq - seq;
            let word = (diff / 64) as usize;
            let bit = (diff % 64) as u32;
            self.bitmap[word] |= 1u64 << bit;
        }
        true
    }

    fn shift_left(&mut self, shift: u64) {
        if shift >= Self::WINDOW_BITS {
            self.bitmap = [0u64; 32];
            return;
        }
        let word_shift = (shift / 64) as usize;
        let bit_shift = (shift % 64) as u32;
        let mut next = [0u64; 32];
        for i in word_shift..32 {
            let src = self.bitmap[i - word_shift];
            next[i] |= src << bit_shift;
            if bit_shift > 0 && i + 1 < 32 {
                next[i + 1] |= src >> (64 - bit_shift);
            }
        }
        self.bitmap = next;
    }
}

/// Bidirectional ChaCha20-Poly1305 session cipher with directional 96-bit nonces and replay protection.
pub struct SessionCrypto {
    tx_cipher: ChaCha20Poly1305,
    rx_cipher: ChaCha20Poly1305,
    tx_dir_byte: u8,
    rx_dir_byte: u8,
    next_tx_seq: u64,
    rx_window: ReplayWindow,
}

impl SessionCrypto {
    pub fn derive(
        shared_secret: &[u8; 32],
        transcript: &[u8],
        is_host: bool,
    ) -> Result<Self, CryptoError> {
        let salt = Sha256::digest(transcript);
        let hk = Hkdf::<Sha256>::new(Some(&salt), shared_secret);
        let mut okm = [0u8; 64];
        hk.expand(b"qingkong-qktp-v1-aead-keys", &mut okm)
            .map_err(|_| CryptoError::InvalidKey)?;
        let c2s_key = &okm[0..32];
        let s2c_key = &okm[32..64];

        let (tx_key, rx_key, tx_dir, rx_dir) = if is_host {
            (s2c_key, c2s_key, 0x02u8, 0x01u8)
        } else {
            (c2s_key, s2c_key, 0x01u8, 0x02u8)
        };

        Ok(Self {
            tx_cipher: ChaCha20Poly1305::new(Key::from_slice(tx_key)),
            rx_cipher: ChaCha20Poly1305::new(Key::from_slice(rx_key)),
            tx_dir_byte: tx_dir,
            rx_dir_byte: rx_dir,
            next_tx_seq: 1,
            rx_window: ReplayWindow::new(),
        })
    }

    fn make_nonce(dir_byte: u8, seq: u64) -> Nonce {
        let mut n = [0u8; 12];
        n[0] = dir_byte;
        n[4..12].copy_from_slice(&seq.to_be_bytes());
        *Nonce::from_slice(&n)
    }

    pub fn seal(&mut self, mut header: QktpHeader, plaintext: &[u8]) -> Result<Vec<u8>, CryptoError> {
        let seq = self.next_tx_seq;
        self.next_tx_seq += 1;
        header.flags |= FLAG_ENCRYPTED;
        header.packet_seq = seq;

        let hdr_bytes = header.to_bytes();
        let nonce = Self::make_nonce(self.tx_dir_byte, seq);
        let ct = self
            .tx_cipher
            .encrypt(
                &nonce,
                Payload {
                    msg: plaintext,
                    aad: &hdr_bytes,
                },
            )
            .map_err(|_| CryptoError::DecryptFailed)?;

        let mut out = Vec::with_capacity(QKTP_HEADER_LEN + ct.len());
        out.extend_from_slice(&hdr_bytes);
        out.extend_from_slice(&ct);
        Ok(out)
    }

    pub fn open(&mut self, packet: &[u8]) -> Result<(QktpHeader, Vec<u8>), CryptoError> {
        let header = QktpHeader::decode(packet).map_err(|_| CryptoError::InvalidPacket)?;
        if (header.flags & FLAG_ENCRYPTED) == 0 {
            return Err(CryptoError::InvalidPacket);
        }
        if !self.rx_window.check(header.packet_seq) {
            return Err(CryptoError::ReplayRejected);
        }
        let aad = &packet[0..QKTP_HEADER_LEN];
        let ct = &packet[QKTP_HEADER_LEN..];
        let nonce = Self::make_nonce(self.rx_dir_byte, header.packet_seq);
        let pt = self
            .rx_cipher
            .decrypt(&nonce, Payload { msg: ct, aad })
            .map_err(|_| CryptoError::DecryptFailed)?;

        // Only advance replay window AFTER Poly1305 tag verification succeeds
        if !self.rx_window.accept(header.packet_seq) {
            return Err(CryptoError::ReplayRejected);
        }
        Ok((header, pt))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::ChannelType;

    #[test]
    fn replay_window_2048_bits() {
        let mut w = ReplayWindow::new();
        assert!(!w.check(0));
        assert!(w.accept(1));
        assert!(!w.accept(1)); // duplicate
        assert!(w.accept(2050));
        assert!(!w.check(2)); // too old (2050 - 2 = 2048 >= 2048)
        assert!(w.accept(3)); // 2050 - 3 = 2047 < 2048 -> valid
        assert!(!w.accept(3)); // duplicate inside window
        assert!(w.accept(1024));
        assert!(!w.accept(1024));
    }

    #[test]
    fn session_aead_seal_open_aad_and_replay() {
        let secret = [0x42u8; 32];
        let transcript = b"handshake-transcript";
        let mut client = SessionCrypto::derive(&secret, transcript, false).unwrap();
        let mut host = SessionCrypto::derive(&secret, transcript, true).unwrap();

        let hdr = QktpHeader::new(ChannelType::ControlJson, 0, 77, 0);
        let pkt = client.seal(hdr, b"hello qingkong").unwrap();

        // Tamper with AAD header byte -> must fail AEAD & not advance replay window
        let mut tampered = pkt.clone();
        tampered[4] ^= 0x01;
        assert_eq!(host.open(&tampered), Err(CryptoError::DecryptFailed));

        // Original packet still decrypts cleanly
        let (rx_hdr, pt) = host.open(&pkt).unwrap();
        assert_eq!(rx_hdr.session_id, 77);
        assert_eq!(pt, b"hello qingkong");

        // Replaying same packet is rejected
        assert_eq!(host.open(&pkt), Err(CryptoError::ReplayRejected));
    }
}
