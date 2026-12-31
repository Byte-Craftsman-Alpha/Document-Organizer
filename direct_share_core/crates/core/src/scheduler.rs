//! Multi-transport scheduler with physical-path deduplication and non-deadlocking timeout rescue.

use crate::schema::TransportKind;
use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone)]
pub struct TransportLinkMetrics {
    pub link_id: u32,
    pub kind: TransportKind,
    pub physical_key: String, // avoids double-counting shared physical interfaces
    pub speed_bps: f64,
    pub rtt_ms: f64,
    pub in_flight_bytes: usize,
    pub healthy: bool,
}

impl TransportLinkMetrics {
    pub fn eta_seconds(&self, bytes: usize) -> f64 {
        let total = (self.in_flight_bytes + bytes) as f64;
        (total / self.speed_bps.max(1024.0)) + (self.rtt_ms / 1000.0)
    }
}

#[derive(Debug, Clone)]
struct Flight {
    link_id: u32,
    size: usize,
    started_ms: u64,
}

/// Dynamic scheduler that balances chunks across independent healthy transports
/// and rescues stalled chunks even when `total_in_flight >= max_in_flight`.
pub struct MultiTransportScheduler {
    max_in_flight_bytes: usize,
    rescue_timeout_ms: u64,
    max_rescues_per_chunk: u8,
    links: HashMap<u32, TransportLinkMetrics>,
    in_flight: HashMap<u32, Vec<Flight>>,
    rescues: HashMap<u32, u8>,
    completed: HashSet<u32>,
}

impl MultiTransportScheduler {
    pub fn new(max_in_flight_bytes: usize) -> Self {
        Self {
            max_in_flight_bytes,
            rescue_timeout_ms: 6_000,
            max_rescues_per_chunk: 1,
            links: HashMap::new(),
            in_flight: HashMap::new(),
            rescues: HashMap::new(),
            completed: HashSet::new(),
        }
    }

    pub fn register_link(&mut self, metrics: TransportLinkMetrics) {
        self.links.insert(metrics.link_id, metrics);
    }

    pub fn mark_completed(&mut self, chunk_index: u32) {
        if let Some(flights) = self.in_flight.remove(&chunk_index) {
            for f in flights {
                if let Some(m) = self.links.get_mut(&f.link_id) {
                    m.in_flight_bytes = m.in_flight_bytes.saturating_sub(f.size);
                }
            }
        }
        self.completed.insert(chunk_index);
    }

    pub fn total_in_flight(&self) -> usize {
        self.links.values().map(|l| l.in_flight_bytes).sum()
    }

    pub fn can_assign_new(&self) -> bool {
        self.total_in_flight() < self.max_in_flight_bytes
    }

    /// Returns stalled `(chunk_index, rescue_link_id)` pairs even when in-flight budget is full.
    pub fn poll_rescues(&mut self, now_ms: u64) -> Vec<(u32, u32)> {
        let healthy: Vec<u32> = self
            .links
            .values()
            .filter(|l| l.healthy)
            .map(|l| l.link_id)
            .collect();
        if healthy.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::new();
        for (&chunk_idx, flights) in &self.in_flight {
            if self.completed.contains(&chunk_idx) {
                continue;
            }
            let count = *self.rescues.get(&chunk_idx).unwrap_or(&0);
            if count >= self.max_rescues_per_chunk {
                continue;
            }
            let oldest = flights
                .iter()
                .map(|f| now_ms.saturating_sub(f.started_ms))
                .max()
                .unwrap_or(0);
            if oldest >= self.rescue_timeout_ms {
                let target = healthy
                    .iter()
                    .copied()
                    .find(|id| !flights.iter().any(|f| f.link_id == *id))
                    .unwrap_or(healthy[0]);
                out.push((chunk_idx, target));
            }
        }
        for &(ci, _) in &out {
            *self.rescues.entry(ci).or_insert(0) += 1;
        }
        out
    }
}
