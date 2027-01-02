# Testing Report Convention

Every test and benchmark pass for Vaulty MUST be saved as a permanent Markdown report inside `docs/` with:

1. **Device & Environment Specs** (OS, CPU, RAM, storage, Wi-Fi PHY/RSSI, USB link speed, commit SHA, APK/AppImage/EXE checksums).
2. **Exact Reproducible Flow & Commands** (architecture diagram, handshake sequence, exact commands executed, and cleanup steps).
3. **Measured Raw Benchmark Tables** (exact timings, MB/s, wire bytes, retry/hedge counts — including **failures**, cold spikes, and anomalies reported verbatim).
4. **Proof Screenshots** stored in `docs/screenshots/<report_name>/` and linked via relative Markdown paths so they render directly on GitHub.
5. **CI Verification & Artifact Checksums** (GitHub Actions run URLs, job outcomes, and SHA-256 hashes).
6. **Follow-Up Fixes & Remaining Bottlenecks** (distinguishing measured ceilings from open software work).

## Reports Index
- [Vaulty Desktop v0.5.0 (Rust + Tauri 2.0) — Rebuild & Multi-OS Release Report (2027-01-02)](../TAURI_DESKTOP_V05_REPORT.md)
- [Connection Binding, Retry/Rejoin & Diagnostics Verification Report (`v0.4.0-build.65`, 2027-01-02)](../CONNECT_FIX_B65_VERIFICATION_REPORT.md)
- [UX, AP-Gated QR, Fast Picker & Offline Cache Verification Report (`v0.4.0-build.63`, 2027-01-02)](../UX_OFFLINE_AND_FASTPICK_VERIFICATION_REPORT.md)
- [Vaulty `v0.4.0-build.58` Release Verification Report (2027-01-02)](../RELEASE_B58_VERIFICATION_REPORT.md)
- [Rust Data Plane v3.1 — Auto-Pruning, Hedges & Auto FastCDC Delta Sync Report (2027-01-02)](../RUST_DP_V3_1_AUTO_PRUNE_DELTA_REPORT.md)
- [Rust Data Plane v3 — Comparison & Live Benchmark Report (2027-01-02)](../RUST_DP_V3_COMPARISON_REPORT.md)
- [Rust Data Plane v2 — Optimization & Live Benchmark Report (2027-01-02)](../RUST_DP_V2_BENCHMARK_REPORT.md)
- [Multi-Size Verified Report](../MULTISIZE_VERIFIED_REPORT.md)
- [Multi-Device Test & Benchmark Report](../MULTIDEVICE_TEST_AND_BENCHMARK_REPORT.md)
