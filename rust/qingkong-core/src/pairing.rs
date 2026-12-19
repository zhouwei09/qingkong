use std::collections::HashMap;
use std::fs;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use subtle::ConstantTimeEq;

use crate::crypto::{sha256_hex, CryptoError, IdentityKeypair};

type HmacSha256 = Hmac<Sha256>;

pub fn is_lan_or_loopback_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                // Carrier-grade NAT / Tailscale 100.64.0.0/10 sometimes treated carefully; restrict directConnect to RFC1918 + loopback + link-local
        }
        IpAddr::V6(v6) => {
            v6.is_loopback()
                || ((v6.segments()[0] & 0xfe00) == 0xfc00) // ULA fc00::/7
                || ((v6.segments()[0] & 0xffc0) == 0xfe80) // link-local fe80::/10
        }
    }
}

pub fn compute_pairing_mac(
    secret_20: &str,
    client_ephem: &[u8; 32],
    server_ephem: &[u8; 32],
    client_ed25519_pk: &[u8; 32],
    server_ed25519_pk: &[u8; 32],
    challenge: &[u8],
) -> [u8; 32] {
    let mut mac = <HmacSha256 as Mac>::new_from_slice(secret_20.as_bytes())
        .expect("HMAC accepts any key length");
    mac.update(client_ephem);
    mac.update(server_ephem);
    mac.update(client_ed25519_pk);
    mac.update(server_ed25519_pk);
    mac.update(challenge);
    let result = mac.finalize().into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&result);
    out
}

pub fn verify_pairing_mac(
    secret_20: &str,
    client_ephem: &[u8; 32],
    server_ephem: &[u8; 32],
    client_ed25519_pk: &[u8; 32],
    server_ed25519_pk: &[u8; 32],
    challenge: &[u8],
    expected_tag: &[u8; 32],
) -> bool {
    let actual = compute_pairing_mac(
        secret_20,
        client_ephem,
        server_ephem,
        client_ed25519_pk,
        server_ed25519_pk,
        challenge,
    );
    bool::from(actual.ct_eq(expected_tag))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrustedPeer {
    pub fingerprint_hex: String,
    pub ed25519_pk_hex: String,
    pub last_ip: String,
    pub trusted_at_unix: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct TrustStoreFile {
    peers: HashMap<String, TrustedPeer>, // fingerprint_hex -> TrustedPeer
    ip_pin: HashMap<String, String>,     // ip_str -> last fingerprint_hex
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PeerTrustDecision {
    Trusted(String),
    UnknownTofu(String),
    ExpectedFingerprintMismatch { expected: String, actual: String },
    KeyMutationConflict { ip: String, pinned: String, actual: String },
}

pub struct TrustStore {
    path: Option<PathBuf>,
    data: TrustStoreFile,
}

impl TrustStore {
    pub fn load(identity_dir: Option<&Path>) -> Self {
        if let Some(dir) = identity_dir {
            let path = dir.join("trust_store.json");
            let data = if path.exists() {
                fs::read_to_string(&path)
                    .ok()
                    .and_then(|s| serde_json::from_str::<TrustStoreFile>(&s).ok())
                    .unwrap_or_default()
            } else {
                TrustStoreFile::default()
            };
            Self {
                path: Some(path),
                data,
            }
        } else {
            Self {
                path: None,
                data: TrustStoreFile::default(),
            }
        }
    }

    pub fn check_peer(
        &self,
        peer_ip: IpAddr,
        ed25519_pk: &[u8; 32],
        expected_fingerprint_hex: Option<&str>,
    ) -> PeerTrustDecision {
        let actual_fp = sha256_hex(ed25519_pk);
        if let Some(exp) = expected_fingerprint_hex {
            let exp_norm = exp.trim().to_ascii_lowercase();
            if !exp_norm.is_empty() && exp_norm != actual_fp {
                return PeerTrustDecision::ExpectedFingerprintMismatch {
                    expected: exp_norm,
                    actual: actual_fp,
                };
            }
        }
        let ip_str = peer_ip.to_string();
        if let Some(pinned_fp) = self.data.ip_pin.get(&ip_str) {
            if pinned_fp != &actual_fp {
                return PeerTrustDecision::KeyMutationConflict {
                    ip: ip_str,
                    pinned: pinned_fp.clone(),
                    actual: actual_fp,
                };
            }
        }
        if self.data.peers.contains_key(&actual_fp) {
            PeerTrustDecision::Trusted(actual_fp)
        } else {
            PeerTrustDecision::UnknownTofu(actual_fp)
        }
    }

    pub fn pin_peer(&mut self, peer_ip: IpAddr, ed25519_pk: &[u8; 32]) -> String {
        let fp = sha256_hex(ed25519_pk);
        let pk_hex = crate::crypto::bytes_to_hex(ed25519_pk);
        let ip_str = peer_ip.to_string();
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);

        self.data.ip_pin.insert(ip_str.clone(), fp.clone());
        self.data.peers.insert(
            fp.clone(),
            TrustedPeer {
                fingerprint_hex: fp.clone(),
                ed25519_pk_hex: pk_hex,
                last_ip: ip_str,
                trusted_at_unix: now,
            },
        );
        self.save();
        fp
    }

    pub fn is_trusted(&self, fingerprint_hex: &str) -> bool {
        self.data.peers.contains_key(&fingerprint_hex.to_ascii_lowercase())
    }

    fn save(&self) {
        let Some(path) = &self.path else {
            return;
        };
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(json) = serde_json::to_string_pretty(&self.data) {
            let tmp = path.with_extension("json.tmp");
            if fs::write(&tmp, json).is_ok() {
                let _ = fs::rename(&tmp, path);
            }
        }
    }
}

/// Handshake wire payloads carried on `ChannelType::Handshake (0x01)`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HandshakeMsg {
    ClientHello {
        client_ed25519_pk: [u8; 32],
        client_x25519_pk: [u8; 32],
        challenge: [u8; 32],
        has_secret: bool,
        client_sig: [u8; 64],
    },
    ServerHello {
        session_id: u32,
        server_ed25519_pk: [u8; 32],
        server_x25519_pk: [u8; 32],
        server_challenge: [u8; 32],
        client_challenge_echo: [u8; 32],
        hmac_tag: [u8; 32],
        server_sig: [u8; 64],
    },
    ClientFinish {
        session_id: u32,
        client_hmac_tag: [u8; 32],
        server_challenge_echo: [u8; 32],
        client_sig: [u8; 64],
    },
    ServerEstablished {
        session_id: u32,
    },
    Reject {
        code: u8, // 1=BadSecret, 2=DirectDisabled, 3=KeyMismatch, 4=Protocol
        reason: String,
    },
}

pub fn client_hello_sign_transcript(client_x25519_pk: &[u8; 32], challenge: &[u8; 32]) -> Vec<u8> {
    let mut v = Vec::with_capacity(12 + 64);
    v.extend_from_slice(b"QK-C2S-HELLO");
    v.extend_from_slice(client_x25519_pk);
    v.extend_from_slice(challenge);
    v
}

pub fn server_hello_sign_transcript(
    server_x25519_pk: &[u8; 32],
    client_x25519_pk: &[u8; 32],
    client_challenge: &[u8; 32],
    server_challenge: &[u8; 32],
    client_ed25519_pk: &[u8; 32],
) -> Vec<u8> {
    let mut v = Vec::with_capacity(12 + 160);
    v.extend_from_slice(b"QK-S2C-HELLO");
    v.extend_from_slice(server_x25519_pk);
    v.extend_from_slice(client_x25519_pk);
    v.extend_from_slice(client_challenge);
    v.extend_from_slice(server_challenge);
    v.extend_from_slice(client_ed25519_pk);
    v
}

pub fn client_finish_sign_transcript(
    server_x25519_pk: &[u8; 32],
    client_x25519_pk: &[u8; 32],
    server_challenge: &[u8; 32],
    client_hmac_tag: &[u8; 32],
) -> Vec<u8> {
    let mut v = Vec::with_capacity(13 + 128);
    v.extend_from_slice(b"QK-C2S-FINISH");
    v.extend_from_slice(server_x25519_pk);
    v.extend_from_slice(client_x25519_pk);
    v.extend_from_slice(server_challenge);
    v.extend_from_slice(client_hmac_tag);
    v
}

pub fn combined_challenge_transcript(c_chal: &[u8; 32], s_chal: &[u8; 32]) -> [u8; 64] {
    let mut out = [0u8; 64];
    out[0..32].copy_from_slice(c_chal);
    out[32..64].copy_from_slice(s_chal);
    out
}

impl HandshakeMsg {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(256);
        match self {
            HandshakeMsg::ClientHello {
                client_ed25519_pk,
                client_x25519_pk,
                challenge,
                has_secret,
                client_sig,
            } => {
                out.push(1);
                out.extend_from_slice(client_ed25519_pk);
                out.extend_from_slice(client_x25519_pk);
                out.extend_from_slice(challenge);
                out.push(if *has_secret { 1 } else { 0 });
                out.extend_from_slice(client_sig);
            }
            HandshakeMsg::ServerHello {
                session_id,
                server_ed25519_pk,
                server_x25519_pk,
                server_challenge,
                client_challenge_echo,
                hmac_tag,
                server_sig,
            } => {
                out.push(2);
                out.extend_from_slice(&session_id.to_be_bytes());
                out.extend_from_slice(server_ed25519_pk);
                out.extend_from_slice(server_x25519_pk);
                out.extend_from_slice(server_challenge);
                out.extend_from_slice(client_challenge_echo);
                out.extend_from_slice(hmac_tag);
                out.extend_from_slice(server_sig);
            }
            HandshakeMsg::ClientFinish {
                session_id,
                client_hmac_tag,
                server_challenge_echo,
                client_sig,
            } => {
                out.push(3);
                out.extend_from_slice(&session_id.to_be_bytes());
                out.extend_from_slice(client_hmac_tag);
                out.extend_from_slice(server_challenge_echo);
                out.extend_from_slice(client_sig);
            }
            HandshakeMsg::ServerEstablished { session_id } => {
                out.push(4);
                out.extend_from_slice(&session_id.to_be_bytes());
            }
            HandshakeMsg::Reject { code, reason } => {
                out.push(5);
                out.push(*code);
                let bytes = reason.as_bytes();
                let len = bytes.len().min(255);
                out.push(len as u8);
                out.extend_from_slice(&bytes[..len]);
            }
        }
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, CryptoError> {
        if buf.is_empty() {
            return Err(CryptoError::InvalidPacket);
        }
        match buf[0] {
            1 => {
                if buf.len() < 1 + 32 + 32 + 32 + 1 + 64 {
                    return Err(CryptoError::InvalidPacket);
                }
                let mut client_ed25519_pk = [0u8; 32];
                let mut client_x25519_pk = [0u8; 32];
                let mut challenge = [0u8; 32];
                let mut client_sig = [0u8; 64];
                client_ed25519_pk.copy_from_slice(&buf[1..33]);
                client_x25519_pk.copy_from_slice(&buf[33..65]);
                challenge.copy_from_slice(&buf[65..97]);
                let has_secret = buf[97] != 0;
                client_sig.copy_from_slice(&buf[98..162]);
                Ok(HandshakeMsg::ClientHello {
                    client_ed25519_pk,
                    client_x25519_pk,
                    challenge,
                    has_secret,
                    client_sig,
                })
            }
            2 => {
                if buf.len() < 1 + 4 + 32 * 5 + 64 {
                    return Err(CryptoError::InvalidPacket);
                }
                let session_id = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]);
                let mut server_ed25519_pk = [0u8; 32];
                let mut server_x25519_pk = [0u8; 32];
                let mut server_challenge = [0u8; 32];
                let mut client_challenge_echo = [0u8; 32];
                let mut hmac_tag = [0u8; 32];
                let mut server_sig = [0u8; 64];
                server_ed25519_pk.copy_from_slice(&buf[5..37]);
                server_x25519_pk.copy_from_slice(&buf[37..69]);
                server_challenge.copy_from_slice(&buf[69..101]);
                client_challenge_echo.copy_from_slice(&buf[101..133]);
                hmac_tag.copy_from_slice(&buf[133..165]);
                server_sig.copy_from_slice(&buf[165..229]);
                Ok(HandshakeMsg::ServerHello {
                    session_id,
                    server_ed25519_pk,
                    server_x25519_pk,
                    server_challenge,
                    client_challenge_echo,
                    hmac_tag,
                    server_sig,
                })
            }
            3 => {
                if buf.len() < 1 + 4 + 32 + 32 + 64 {
                    return Err(CryptoError::InvalidPacket);
                }
                let session_id = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]);
                let mut client_hmac_tag = [0u8; 32];
                let mut server_challenge_echo = [0u8; 32];
                let mut client_sig = [0u8; 64];
                client_hmac_tag.copy_from_slice(&buf[5..37]);
                server_challenge_echo.copy_from_slice(&buf[37..69]);
                client_sig.copy_from_slice(&buf[69..133]);
                Ok(HandshakeMsg::ClientFinish {
                    session_id,
                    client_hmac_tag,
                    server_challenge_echo,
                    client_sig,
                })
            }
            4 => {
                if buf.len() < 5 {
                    return Err(CryptoError::InvalidPacket);
                }
                let session_id = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]);
                Ok(HandshakeMsg::ServerEstablished { session_id })
            }
            5 => {
                if buf.len() < 3 {
                    return Err(CryptoError::InvalidPacket);
                }
                let code = buf[1];
                let len = buf[2] as usize;
                if buf.len() < 3 + len {
                    return Err(CryptoError::InvalidPacket);
                }
                let reason = String::from_utf8_lossy(&buf[3..3 + len]).to_string();
                Ok(HandshakeMsg::Reject { code, reason })
            }
            _ => Err(CryptoError::InvalidPacket),
        }
    }
}

/// Helper for verifying an identity signature.
pub fn verify_peer_sig(pk: &[u8; 32], msg: &[u8], sig: &[u8; 64]) -> bool {
    IdentityKeypair::verify_pk(pk, msg, sig).is_ok()
}

/// QR / Pairing URI payload (`qingkong://pair?ip=...&port=...&fp=...&secret=...&direct=...`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingUri {
    pub host_ip: String,
    pub port: u16,
    pub fingerprint_hex: String,
    pub secret_20: String,
    pub allow_direct: bool,
}

impl PairingUri {
    pub fn format(&self) -> String {
        format!(
            "qingkong://pair?ip={}&port={}&fp={}&secret={}&direct={}",
            self.host_ip,
            self.port,
            self.fingerprint_hex,
            self.secret_20,
            if self.allow_direct { 1 } else { 0 }
        )
    }

    pub fn parse(uri: &str) -> Option<Self> {
        let rest = uri.strip_prefix("qingkong://pair?")?;
        let mut host_ip = None;
        let mut port = None;
        let mut fp = String::new();
        let mut secret = String::new();
        let mut allow_direct = false;

        for pair in rest.split('&') {
            let (k, v) = pair.split_once('=')?;
            match k {
                "ip" => host_ip = Some(v.to_string()),
                "port" => port = v.parse::<u16>().ok(),
                "fp" => fp = v.to_string(),
                "secret" => secret = v.to_string(),
                "direct" => allow_direct = v == "1" || v.eq_ignore_ascii_case("true"),
                _ => {}
            }
        }
        Some(Self {
            host_ip: host_ip?,
            port: port?,
            fingerprint_hex: fp,
            secret_20: secret,
            allow_direct,
        })
    }
}

/// LAN UDP discovery beacon (`b"QKBC"` magic).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LanBeacon {
    pub host_name: String,
    pub port: u16,
    pub fingerprint_hex: String,
    pub allow_direct: bool,
}

impl LanBeacon {
    pub const MAGIC: &'static [u8; 4] = b"QKBC";

    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(128);
        out.extend_from_slice(Self::MAGIC);
        if let Ok(json) = serde_json::to_vec(self) {
            out.extend_from_slice(&json);
        }
        out
    }

    pub fn decode(buf: &[u8]) -> Option<Self> {
        if buf.len() < 4 || &buf[0..4] != Self::MAGIC {
            return None;
        }
        serde_json::from_slice(&buf[4..]).ok()
    }
}

#[allow(dead_code)]
pub fn socket_addr_is_lan(addr: SocketAddr) -> bool {
    is_lan_or_loopback_ip(addr.ip())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::Ipv4Addr;

    #[test]
    fn tofu_pinning_and_mitm_conflict_detection() {
        let mut store = TrustStore::load(None);
        let ip = IpAddr::V4(Ipv4Addr::new(192, 168, 1, 50));
        let pk_a = [0x11u8; 32];
        let pk_b = [0x22u8; 32];
        let fp_a = sha256_hex(&pk_a);
        let fp_b = sha256_hex(&pk_b);

        // First seen: UnknownTofu
        assert_eq!(
            store.check_peer(ip, &pk_a, None),
            PeerTrustDecision::UnknownTofu(fp_a.clone())
        );

        // Wrong expected fingerprint rejected immediately
        assert_eq!(
            store.check_peer(ip, &pk_a, Some(&fp_b)),
            PeerTrustDecision::ExpectedFingerprintMismatch {
                expected: fp_b.clone(),
                actual: fp_a.clone(),
            }
        );

        // Pin peer A
        store.pin_peer(ip, &pk_a);
        assert_eq!(
            store.check_peer(ip, &pk_a, Some(&fp_a)),
            PeerTrustDecision::Trusted(fp_a.clone())
        );

        // Same IP suddenly presents different Ed25519 key -> MITM conflict!
        assert_eq!(
            store.check_peer(ip, &pk_b, None),
            PeerTrustDecision::KeyMutationConflict {
                ip: "192.168.1.50".to_string(),
                pinned: fp_a,
                actual: fp_b,
            }
        );
    }

    #[test]
    fn pairing_hmac_and_uri_roundtrip() {
        let c_ep = [1u8; 32];
        let s_ep = [2u8; 32];
        let c_pk = [3u8; 32];
        let s_pk = [4u8; 32];
        let chal = [5u8; 64];

        let tag = compute_pairing_mac("secret-20-bytes-key!", &c_ep, &s_ep, &c_pk, &s_pk, &chal);
        assert!(verify_pairing_mac("secret-20-bytes-key!", &c_ep, &s_ep, &c_pk, &s_pk, &chal, &tag));
        assert!(!verify_pairing_mac("wrong-secret-key!!!!", &c_ep, &s_ep, &c_pk, &s_pk, &chal, &tag));

        let uri = PairingUri {
            host_ip: "192.168.1.10".to_string(),
            port: 39888,
            fingerprint_hex: "abcd1234".to_string(),
            secret_20: "0123456789abcdef0123".to_string(),
            allow_direct: true,
        };
        let encoded = uri.format();
        assert_eq!(PairingUri::parse(&encoded), Some(uri));
    }
}
