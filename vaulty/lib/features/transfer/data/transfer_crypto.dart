import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as c;
import 'package:cryptography/cryptography.dart';

/// End-to-end encryption for multi-path transfers:
/// - Ephemeral X25519 ECDH key agreement
/// - HKDF-SHA256 session key derivation
/// - Deterministic 6-digit SAS pairing PIN
/// - AES-256-GCM authenticated encryption with partitioned nonce space
class TransferCrypto {
  TransferCrypto._(this._sessionKey, this.pairingPin);

  static final _x25519 = X25519();
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final _aesGcm = AesGcm.with256bits();

  final SecretKey _sessionKey;
  final String pairingPin;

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
    final keyBytes = await derived.extractBytes();
    final pinDigest = c.sha256.convert(keyBytes).bytes;
    final pinInt =
        ((pinDigest[0] << 24) |
                (pinDigest[1] << 16) |
                (pinDigest[2] << 8) |
                pinDigest[3]) &
            0x7FFFFFFF;
    final pin = (pinInt % 1000000).toString().padLeft(6, '0');
    return TransferCrypto._(derived, pin);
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

  Future<Uint8List> open({
    required Uint8List ciphertextWithTag,
    required Uint8List nonce,
    required int frameTypeCode,
  }) async {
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
