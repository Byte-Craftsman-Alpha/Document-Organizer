# Direct Share — Cross-Platform Security Model

## 1. Threat Model
Direct Share transfers files over potentially shared local networks (Wi-Fi LAN, public hotspots, USB tunnels). It protects against:
- Passive eavesdropping on LAN traffic.
- Active man-in-the-middle (MITM) tampering or chunk modification.
- Replay attacks on old QR descriptors or captured frames.
- Path traversal / arbitrary file overwrite on the receiver filesystem.
- Denial of service via oversized frames or unbounded memory allocation.

## 2. Cryptographic Controls
- **Key exchange:** Ephemeral X25519 (per session) with 6-digit Short Authentication String (SAS) pairing PIN verification.
- **Transport encryption:** AEAD (`AES-256-GCM` / `ChaCha20-Poly1305`) with strictly unique 96-bit nonces encoding `(link_id, direction, monotonic_counter)`.
- **No silent downgrade:** A peer configured for encrypted mode refuses plaintext frames.
- **Integrity verification:** Per-chunk fast checksum during streaming + whole-file `SHA-256` (or `BLAKE3` in Rust core) verification before exposing the destination file.
- **QR Session Descriptor:** Cryptographically random `session_id` (128-bit), short expiration (`<= 180s`), protocol version, ephemeral public key fingerprint, and endpoint hints only — no unnecessary personal data.

## 3. Filesystem Safety (All OSes)
Incoming filenames are **never trusted**:
1. Strip all directory components (`/` and `\`), rejecting `..` and `.`.
2. Replace control characters and Windows-forbidden characters (`< > : " / \ | ? *`).
3. Prefix Windows reserved device names (`CON`, `PRN`, `AUX`, `NUL`, `COM1..9`, `LPT1..9`).
4. Enforce maximum byte length (`<= 240` bytes) and avoid silent overwrites (append numeric suffix on collision).
5. Write into a temporary/checkpointed location and expose the final file only after verification completes.

## 4. Logging & Privacy
- Logs never print cryptographic keys, session tokens, or full private file contents.
- Performance history stores aggregate throughput/chunk metrics only — never personal filenames.
