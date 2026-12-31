import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as c;
import 'package:cryptography/cryptography.dart';
import 'direct_share_ffi.dart';

/// End-to-end encryption for multi-path transfers:
/// - Ephemeral X25519 ECDH key agreement
/// - HKDF-SHA256 session key derivation
/// - Deterministic 6-digit SAS pairing PIN
/// - Hardware-accelerated AES-256-GCM via Rust FFI (AES-NI / PCLMULQDQ on x86_64)
///   with identical pure-Dart fallback (`package:cryptography`)
class TransferCrypto {
  TransferCrypto._(this._sessionKey, this._rawKey, this.pairingPin);

  static final _x25519 = X25519();
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final _aesGcm = AesGcm.with256bits();

  final SecretKey _sessionKey;
  final Uint8List _rawKey;
  final String pairingPin;

  /// Copy of the 32-byte HKDF-derived session key for local native Rust data-plane FFI.
  Uint8List get sessionKeyBytes => Uint8List.fromList(_rawKey);

  static Future<SimpleKeyPair> generateKeyPair() => _x25519.newKeyPair();

  static Future<Uint8List> exportPublicKey(SimpleKeyPair pair) async {
    final pub = await pair.extractPublicKey();
    return Uint8List.fromList(pub.bytes);
  }

  /// Derives a shared AES-256 session key and 6-digit SAS PIN from peer public key.
  static Future<TransferCrypto> derive({
    required SimpleKeyPair localPair,
    required List<int> remotePublicKeyBytes,
    String salt = 'vaulty-transfer-v1',
  }) async {
    final remotePub = SimplePublicKey(
      remotePublicKeyBytes,
      type: KeyPairType.x25519,
    );
    final shared = await _x25519.sharedSecretKey(
      keyPair: localPair,
      remotePublicKey: remotePub,
    );
    final derived = await _hkdf.deriveKey(
      secretKey: shared,
      nonce: utf8.encode(salt),
      info: utf8.encode('vaulty-aes-256-gcm'),
    );
    final keyBytes = Uint8List.fromList(await derived.extractBytes());
    final pinDigest = c.sha256.convert(keyBytes).bytes;
    final pinInt =
        ((pinDigest[0] << 24) |
                (pinDigest[1] << 16) |
                (pinDigest[2] << 8) |
                pinDigest[3]) &
            0x7FFFFFFF;
    final pin = (pinInt % 1000000).toString().padLeft(6, '0');
    return TransferCrypto._(derived, keyBytes, pin);
  }

  /// Builds a collision-free 12-byte nonce partitioned by (linkId, counter, direction).
  static Uint8List buildNonce({
    required int linkId,
    required int counter,
    required bool isSender,
  }) {
    final out = Uint8List(12);
    final bd = ByteData.sublistView(out);
    bd.setUint16(0, linkId & 0xFFFF, Endian.big);
    bd.setUint16(2, (counter >> 32) & 0xFFFF, Endian.big);
    bd.setUint32(4, counter & 0xFFFFFFFF, Endian.big);
    out[8] = isSender ? 1 : 0;
    return out;
  }

  Future<Uint8List> seal({
    required Uint8List plaintext,
    required Uint8List nonce,
    required int frameTypeCode,
  }) async {
    final native = DirectShareFfi.instance.tryAes256GcmSeal(
      key: _rawKey,
      nonce: nonce,
      frameTypeCode: frameTypeCode,
      plaintext: plaintext,
    );
    if (native != null) return native;
    final box = await _aesGcm.encrypt(
      plaintext,
      secretKey: _sessionKey,
      nonce: nonce,
      aad: [frameTypeCode],
    );
    final out = Uint8List(box.cipherText.length + box.mac.bytes.length);
    out.setRange(0, box.cipherText.length, box.cipherText);
    out.setRange(box.cipherText.length, out.length, box.mac.bytes);
    return out;
  }

  /// Zero-copy scatter seal of `prefix || body` (avoids allocating a giant combined plaintext buffer).
  Future<Uint8List> sealParts({
    required Uint8List prefix,
    required Uint8List body,
    required Uint8List nonce,
    required int frameTypeCode,
  }) async {
    final native = DirectShareFfi.instance.tryAes256GcmSealParts(
      key: _rawKey,
      nonce: nonce,
      frameTypeCode: frameTypeCode,
      prefix: prefix,
      body: body,
    );
    if (native != null) return native;
    final combined = Uint8List(prefix.length + body.length);
    combined.setRange(0, prefix.length, prefix);
    combined.setRange(prefix.length, combined.length, body);
    return seal(
      plaintext: combined,
      nonce: nonce,
      frameTypeCode: frameTypeCode,
    );
  }

  Future<Uint8List> open({
    required Uint8List ciphertextWithTag,
    required Uint8List nonce,
    required int frameTypeCode,
  }) async {
    final native = DirectShareFfi.instance.tryAes256GcmOpen(
      key: _rawKey,
      nonce: nonce,
      frameTypeCode: frameTypeCode,
      ciphertextWithTag: ciphertextWithTag,
    );
    if (native != null) return native;
    if (ciphertextWithTag.length < 16) {
      throw const FormatException('Ciphertext shorter than GCM tag');
    }
    final split = ciphertextWithTag.length - 16;
    final box = SecretBox(
      Uint8List.sublistView(ciphertextWithTag, 0, split),
      nonce: nonce,
      mac: Mac(Uint8List.sublistView(ciphertextWithTag, split)),
    );
    final plain = await _aesGcm.decrypt(
      box,
      secretKey: _sessionKey,
      aad: [frameTypeCode],
    );
    return Uint8List.fromList(plain);
  }
}
