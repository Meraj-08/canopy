//! Binary media framing matching Python `struct.pack(">BdI", ...)` and Swift `ProtocolV2.swift`.
//!
//! Wire layout (13-byte big-endian header):
//! - byte 0: `kind` (`1` = Video JPEG/WebP, `2` = Audio PCM16)
//! - bytes 1..9: `timestamp_ms` (IEEE 754 `f64`, big-endian)
//! - bytes 9..13: `payload_len` (`u32`, big-endian)
//! - bytes 13..13+payload_len: raw media payload

use std::fmt;

pub const MEDIA_HEADER_LEN: usize = 13;
pub const MAX_MEDIA_PAYLOAD_BYTES: usize = 16 * 1024 * 1024; // 16 MiB hard cap

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum MediaKind {
    Video = 1,
    Audio = 2,
}

impl MediaKind {
    pub fn from_u8(v: u8) -> Result<Self, BinaryFrameError> {
        match v {
            1 => Ok(MediaKind::Video),
            2 => Ok(MediaKind::Audio),
            other => Err(BinaryFrameError::UnknownKind(other)),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct BinaryMediaFrame {
    pub kind: MediaKind,
    pub timestamp_ms: f64,
    pub payload: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BinaryFrameError {
    TooShort { actual: usize },
    UnknownKind(u8),
    PayloadTooLarge { declared: usize },
    LengthMismatch { declared: usize, actual: usize },
}

impl fmt::Display for BinaryFrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            BinaryFrameError::TooShort { actual } => {
                write!(f, "binary media frame too short: {} bytes (need >= 13)", actual)
            }
            BinaryFrameError::UnknownKind(k) => write!(f, "unknown media kind tag: {}", k),
            BinaryFrameError::PayloadTooLarge { declared } => {
                write!(f, "media payload exceeds 16 MiB cap: {} bytes", declared)
            }
            BinaryFrameError::LengthMismatch { declared, actual } => {
                write!(f, "media payload length mismatch: header={}, actual={}", declared, actual)
            }
        }
    }
}

impl std::error::Error for BinaryFrameError {}

impl BinaryMediaFrame {
    pub fn encode(&self) -> Result<Vec<u8>, BinaryFrameError> {
        if self.payload.len() > MAX_MEDIA_PAYLOAD_BYTES {
            return Err(BinaryFrameError::PayloadTooLarge {
                declared: self.payload.len(),
            });
        }
        let mut out = Vec::with_capacity(MEDIA_HEADER_LEN + self.payload.len());
        out.push(self.kind as u8);
        out.extend_from_slice(&self.timestamp_ms.to_be_bytes());
        out.extend_from_slice(&(self.payload.len() as u32).to_be_bytes());
        out.extend_from_slice(&self.payload);
        Ok(out)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, BinaryFrameError> {
        if bytes.len() < MEDIA_HEADER_LEN {
            return Err(BinaryFrameError::TooShort { actual: bytes.len() });
        }
        let kind = MediaKind::from_u8(bytes[0])?;
        let mut ts_buf = [0u8; 8];
        ts_buf.copy_from_slice(&bytes[1..9]);
        let timestamp_ms = f64::from_be_bytes(ts_buf);

        let mut len_buf = [0u8; 4];
        len_buf.copy_from_slice(&bytes[9..13]);
        let declared = u32::from_be_bytes(len_buf) as usize;

        if declared > MAX_MEDIA_PAYLOAD_BYTES {
            return Err(BinaryFrameError::PayloadTooLarge { declared });
        }
        let actual = bytes.len() - MEDIA_HEADER_LEN;
        if actual != declared {
            return Err(BinaryFrameError::LengthMismatch { declared, actual });
        }
        Ok(Self {
            kind,
            timestamp_ms,
            payload: bytes[MEDIA_HEADER_LEN..].to_vec(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn binary_media_frame_roundtrip_matches_python_header() {
        let frame = BinaryMediaFrame {
            kind: MediaKind::Video,
            timestamp_ms: 1734400123.5,
            payload: vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10],
        };
        let encoded = frame.encode().expect("encode");
        assert_eq!(encoded.len(), MEDIA_HEADER_LEN + 6);
        assert_eq!(encoded[0], 1u8);
        let decoded = BinaryMediaFrame::decode(&encoded).expect("decode");
        assert_eq!(decoded, frame);
    }

    #[test]
    fn binary_media_frame_rejects_corrupted_length() {
        let frame = BinaryMediaFrame {
            kind: MediaKind::Audio,
            timestamp_ms: 42.0,
            payload: vec![1, 2, 3, 4],
        };
        let mut encoded = frame.encode().expect("encode");
        encoded.pop();
        let err = BinaryMediaFrame::decode(&encoded).unwrap_err();
        assert_eq!(
            err,
            BinaryFrameError::LengthMismatch {
                declared: 4,
                actual: 3
            }
        );
    }
}
