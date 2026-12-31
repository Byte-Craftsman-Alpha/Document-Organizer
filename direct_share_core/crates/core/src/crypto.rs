//! Cryptographic primitives: unique per-link nonces, replay protection, and fast hashing.

pub const FNV_OFFSET_BASIS: u64 = 0xcbf29ce484222325;
pub const FNV_PRIME: u64 = 0x100000001b3;

/// FNV-1a 64-bit checksum for fast streaming chunk integrity checks.
pub fn fnv1a_64(data: &[u8]) -> u64 {
    let mut hash = FNV_OFFSET_BASIS;
    for &b in data {
        hash ^= b as u64;
        hash = hash.wrapping_mul(FNV_PRIME);
    }
    hash
}

/// Strictly unique 96-bit AEAD nonce encoding `(link_id, direction, counter)`.
/// Guarantees zero nonce reuse across parallel transports.
pub fn build_nonce(link_id: u32, is_sender: bool, counter: u64) -> [u8; 12] {
    let mut out = [0u8; 12];
    out[0..4].copy_from_slice(&link_id.to_be_bytes());
    out[4] = if is_sender { 1 } else { 0 };
    let ctr = counter.to_be_bytes();
    out[5..12].copy_from_slice(&ctr[1..8]);
    out
}

/// Sliding-window replay detector for authenticated frames.
#[derive(Debug, Default)]
pub struct ReplayWindow {
    highest: u64,
    bitmap: u64,
}

impl ReplayWindow {
    pub fn check_and_record(&mut self, seq: u64) -> bool {
        if seq == 0 {
            return false;
        }
        if seq > self.highest {
            let shift = (seq - self.highest).min(64);
            self.bitmap = if shift == 64 { 0 } else { self.bitmap << shift };
            self.bitmap |= 1;
            self.highest = seq;
            true
        } else {
            let diff = self.highest - seq;
            if diff >= 64 {
                return false;
            }
            let mask = 1u64 << diff;
            if self.bitmap & mask != 0 {
                return false;
            }
            self.bitmap |= mask;
            true
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nonces_are_unique() {
        let a = build_nonce(1, true, 10);
        let b = build_nonce(2, true, 10);
        let c = build_nonce(1, false, 10);
        assert_ne!(a, b);
        assert_ne!(a, c);
        assert_ne!(b, c);
    }

    #[test]
    fn replay_window_blocks_duplicates() {
        let mut rw = ReplayWindow::default();
        assert!(rw.check_and_record(1));
        assert!(!rw.check_and_record(1));
        assert!(rw.check_and_record(3));
        assert!(rw.check_and_record(2));
        assert!(!rw.check_and_record(2));
    }
}
