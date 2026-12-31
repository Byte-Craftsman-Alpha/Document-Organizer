//! Unified 25-state transfer lifecycle shared across Linux, Windows, and Android.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransferState {
    Idle,
    Initializing,
    DetectingCapabilities,
    Discovering,
    Pairing,
    Connecting,
    Authenticating,
    Benchmarking,
    WaitingForAcceptance,
    Accepted,
    Rejected,
    PreparingFiles,
    Compressing,
    Transferring,
    VerifyingChunks,
    Reassembling,
    Decompressing,
    VerifyingFinalFile,
    Completed,
    Paused,
    Resuming,
    Cancelling,
    Cancelled,
    Failed,
    Recovering,
    Resumable,
}

impl TransferState {
    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Completed | Self::Rejected | Self::Cancelled | Self::Failed
        )
    }

    pub fn is_active(self) -> bool {
        matches!(
            self,
            Self::PreparingFiles
                | Self::Compressing
                | Self::Transferring
                | Self::VerifyingChunks
                | Self::Reassembling
                | Self::Decompressing
                | Self::VerifyingFinalFile
                | Self::Resuming
                | Self::Recovering
        )
    }

    pub fn can_pause(self) -> bool {
        matches!(self, Self::Transferring | Self::Compressing | Self::PreparingFiles)
    }

    pub fn can_resume(self) -> bool {
        matches!(self, Self::Paused | Self::Resumable | Self::Recovering)
    }
}
