# Direct Share — Unified Protocol Specification (`DS1`)

**Protocol Version:** `1` (`magic = b"VT"` / `DS1` envelope)  
**Endianness:** Big-endian for integer headers; UTF-8 JSON (or MessagePack/Protobuf in v2) for structured metadata.  
**Byte order & architecture:** Strictly OS- and CPU-architecture-independent.

## 1. Frame Format

| Field | Size (bytes) | Description |
|---|---:|---|
| `magic` | 2 | ASCII `0x56 0x54` (`"VT"`) |
| `version` | 1 | Protocol version (`0x01`) |
| `frame_type` | 1 | Message type code (`0x01`–`0x0F`) |
| `nonce` | 12 | Unique per-frame AEAD nonce (`[link_id:4][dir:1][counter:7]`) |
| `payload_len` | 4 | Unsigned 32-bit length (max `16 MiB + 64 KiB`) |
| `payload` | `payload_len` | Plaintext (loopback/local trusted dev) or AEAD ciphertext + tag |

## 2. Frame Types

| Code | Name | Direction | Purpose |
|---:|---|---|---|
| `0x01` | `HELLO` | Both | Protocol version + ephemeral public key + `DeviceProfile` |
| `0x02` | `PAIR_OK` | Both | SAS PIN confirmation & negotiated transport list |
| `0x03` | `MANIFEST` | Sender → Receiver | File list, sizes, chunk size, compression mode, ETA metadata |
| `0x04` | `CHUNK` | Sender → Receiver | Chunk index, byte offset, optional hash, chunk bytes |
| `0x05` | `ACK` | Receiver → Sender | Emitted **only after** validated write to disk |
| `0x06` | `NACK` | Receiver → Sender | Requests immediate retry of corrupt/invalid chunk |
| `0x07` | `BITMASK` | Receiver → Sender | Compact resume bitset of verified chunks |
| `0x08` | `PING` | Sender → Receiver | RTT measurement & keepalive |
| `0x09` | `PONG` | Receiver → Sender | RTT response |
| `0x0A` | `CANCEL` | Both | Cleanly aborts transfer |
| `0x0B` | `DONE` | Sender → Receiver | Signals all chunks dispatched |
| `0x0C` | `APPROVE` | Receiver → Sender | Explicit user acceptance |
| `0x0D` | `DECLINE` | Receiver → Sender | Explicit user rejection |
| `0x0E` | `PAUSE` | Both | Pauses active workers without dropping checkpoint |
| `0x0F` | `RESUME` | Both | Resumes from persisted bitmask |

## 3. Compatibility & Version Negotiation
If a peer advertises an incompatible `version`, the receiver immediately rejects with structured error `ERR_PROTOCOL_VERSION_MISMATCH` before allocating disk space or exposing filenames.

## 4. Payload Validation Limits
- Maximum single frame payload: `16 MiB + 64 KiB`
- Maximum filename length: `240` UTF-8 bytes (sanitized against traversal and Windows reserved names)
- Maximum discovery beacon size: `4096` bytes
- Maximum QR descriptor TTL: `180` seconds
