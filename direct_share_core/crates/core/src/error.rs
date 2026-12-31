//! Structured errors with recoverability and user-facing explanations.

use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorCode {
    ProtocolVersionMismatch,
    InvalidFrame,
    PayloadTooLarge,
    AuthFailed,
    SessionExpired,
    ReceiverRejected,
    TransportDisconnected,
    TransferStalled,
    LowStorage,
    ChunkCorrupt,
    ChecksumMismatch,
    UnsafeFilename,
    CompressionFailed,
    PermissionDenied,
    UnsupportedPlatformFeature,
    IoError,
}

#[derive(Debug, Clone)]
pub struct DirectShareError {
    pub code: ErrorCode,
    pub recoverable: bool,
    pub message: String,
}

impl DirectShareError {
    pub fn new(code: ErrorCode, recoverable: bool, message: impl Into<String>) -> Self {
        Self {
            code,
            recoverable,
            message: message.into(),
        }
    }

    pub fn protocol_mismatch(local: u8, remote: u8) -> Self {
        Self::new(
            ErrorCode::ProtocolVersionMismatch,
            false,
            format!(
                "Incompatible Direct Share protocol version (local v{local}, peer v{remote}). Please update both apps."
            ),
        )
    }
}

impl fmt::Display for DirectShareError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{:?}] {}", self.code, self.message)
    }
}

impl std::error::Error for DirectShareError {}
