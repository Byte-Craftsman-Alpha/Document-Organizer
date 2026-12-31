# Vaulty Rust Chunker (`vaulty_rust_chunker`)

Optional native Rust C-FFI crate providing memory-bounded (256 KiB streaming buffer) FNV-1a 64-bit chunk hashing, verification, and random-access file reconstruction for **Vaulty Direct Share**.

## Status
- Ready to build on any machine with Rust (`cargo` / `rustc`) installed.
- The Dart `MultiPathEngine` + `ChunkDiskIO` works cleanly on all platforms (Android, Linux, Windows) with zero Rust toolchain requirement.

## Build
```bash
cargo build --release
```
Output shared library:
- Android: `libvaulty_rust_chunker.so` (via `cargo-ndk` for `arm64-v8a`)
- Linux: `libvaulty_rust_chunker.so`
- Windows: `vaulty_rust_chunker.dll`
