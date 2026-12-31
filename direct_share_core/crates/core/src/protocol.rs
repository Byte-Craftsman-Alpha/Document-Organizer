//! Versioned DS1 binary wire protocol codec with strict validation.

use crate::error::{DirectShareError, ErrorCode};

pub const MAGIC: [u8; 2] = *b"VT";
pub const PROTOCOL_VERSION: u8 = 1;
pub const HEADER_SIZE: usize = 20;
pub const MAX_FRAME_PAYLOAD: usize = 16 * 1024 * 1024 + 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameType {
    Hello = 0x01,
    PairOk = 0x02,
    Manifest = 0x03,
    Chunk = 0x04,
    Ack = 0x05,
    Nack = 0x06,
    Bitmask = 0x07,
    Ping = 0x08,
    Pong = 0x09,
    Cancel = 0x0A,
    Done = 0x0B,
    Approve = 0x0C,
    Decline = 0x0D,
    Pause = 0x0E,
    Resume = 0x0F,
}

impl FrameType {
    pub fn from_u8(v: u8) -> Option<Self> {
        Some(match v {
            0x01 => Self::Hello,
            0x02 => Self::PairOk,
            0x03 => Self::Manifest,
            0x04 => Self::Chunk,
            0x05 => Self::Ack,
            0x06 => Self::Nack,
            0x07 => Self::Bitmask,
            0x08 => Self::Ping,
            0x09 => Self::Pong,
            0x0A => Self::Cancel,
            0x0B => Self::Done,
            0x0C => Self::Approve,
            0x0D => Self::Decline,
            0x0E => Self::Pause,
            0x0F => Self::Resume,
            _ => return None,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub version: u8,
    pub frame_type: FrameType,
    pub nonce: [u8; 12],
    pub payload: Vec<u8>,
}

impl Frame {
    pub fn new(frame_type: FrameType, nonce: [u8; 12], payload: Vec<u8>) -> Self {
        Self {
            version: PROTOCOL_VERSION,
            frame_type,
            nonce,
            payload,
        }
    }

    pub fn encode(&self) -> Result<Vec<u8>, DirectShareError> {
        if self.payload.len() > MAX_FRAME_PAYLOAD {
            return Err(DirectShareError::new(
                ErrorCode::PayloadTooLarge,
                false,
                "Frame payload exceeds maximum allowed size.",
            ));
        }
        let mut out = Vec::with_capacity(HEADER_SIZE + self.payload.len());
        out.extend_from_slice(&MAGIC);
        out.push(self.version);
        out.push(self.frame_type as u8);
        out.extend_from_slice(&self.nonce);
        out.extend_from_slice(&(self.payload.len() as u32).to_be_bytes());
        out.extend_from_slice(&self.payload);
        Ok(out)
    }

    pub fn decode(buf: &[u8]) -> Result<(Self, usize), DirectShareError> {
        if buf.len() < HEADER_SIZE {
            return Err(DirectShareError::new(
                ErrorCode::InvalidFrame,
                true,
                "Incomplete frame header.",
            ));
        }
        if buf[0..2] != MAGIC {
            return Err(DirectShareError::new(
                ErrorCode::InvalidFrame,
                false,
                "Invalid DS1 magic header.",
            ));
        }
        let version = buf[2];
        if version != PROTOCOL_VERSION {
            return Err(DirectShareError::protocol_mismatch(PROTOCOL_VERSION, version));
        }
        let frame_type = FrameType::from_u8(buf[3]).ok_or_else(|| {
            DirectShareError::new(ErrorCode::InvalidFrame, false, "Unknown frame type.")
        })?;
        let mut nonce = [0u8; 12];
        nonce.copy_from_slice(&buf[4..16]);
        let len = u32::from_be_bytes([buf[16], buf[17], buf[18], buf[19]]) as usize;
        if len > MAX_FRAME_PAYLOAD {
            return Err(DirectShareError::new(
                ErrorCode::PayloadTooLarge,
                false,
                "Incoming frame exceeds max payload limit.",
            ));
        }
        let total = HEADER_SIZE + len;
        if buf.len() < total {
            return Err(DirectShareError::new(
                ErrorCode::InvalidFrame,
                true,
                "Incomplete frame payload.",
            ));
        }
        Ok((
            Self {
                version,
                frame_type,
                nonce,
                payload: buf[HEADER_SIZE..total].to_vec(),
            },
            total,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_frame() {
        let f = Frame::new(FrameType::Ping, [1u8; 12], vec![1, 2, 3, 4]);
        let encoded = f.encode().unwrap();
        let (decoded, consumed) = Frame::decode(&encoded).unwrap();
        assert_eq!(consumed, encoded.len());
        assert_eq!(decoded, f);
    }

    #[test]
    fn rejects_wrong_version() {
        let mut bytes = Frame::new(FrameType::Ping, [0u8; 12], vec![]).encode().unwrap();
        bytes[2] = 99;
        let err = Frame::decode(&bytes).unwrap_err();
        assert_eq!(err.code, ErrorCode::ProtocolVersionMismatch);
    }
}
