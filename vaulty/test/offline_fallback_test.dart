import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vaulty/data/cache/vault_cache.dart';
import 'package:vaulty/data/drive/account_verifier.dart';
import 'package:vaulty/data/drive/drive_api.dart';
import 'package:vaulty/data/drive/drive_codec.dart';
import 'package:vaulty/data/drive/drive_store.dart';
import 'package:vaulty/data/drive/google_identity.dart';
import 'package:vaulty/data/drive/live_repositories.dart';
import 'package:vaulty/domain/models/search_filter.dart';
import 'package:vaulty/domain/repositories/live_capabilities.dart';

import 'drive_api_test.dart' show Identity;

class _ThrowingGoogleSignInPlatform extends GoogleSignInPlatform {
  _ThrowingGoogleSignInPlatform(this.error);
  final Object error;

  @override
  Future<void> init(InitParameters params) async {}
  @override
  Future<void> signOut(SignOutParams params) async {}
  @override
  Future<void> disconnect(DisconnectParams params) async {}
  @override
  Stream<AuthenticationEvent>? get authenticationEvents => const Stream.empty();
  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(
    AttemptLightweightAuthenticationParameters params,
  ) => null;
  @override
  bool supportsAuthenticate() => true;
  @override
  bool authorizationRequiresUserInteraction() => false;
  @override
  Future<AuthenticationResults> authenticate(
    AuthenticateParameters params,
  ) async => throw UnimplementedError();
  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async => throw error;
  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'DriveAccountVerifier maps network failures to DriveOfflineFailure',
    () async {
      final verifier = DriveAccountVerifier(
        client: MockClient((_) async => throw http.ClientException('offline')),
      );
      await expectLater(
        verifier.verify('token', 'owner@example.com'),
        throwsA(isA<DriveOfflineFailure>()),
      );
    },
  );

  test(
    'GoogleIdentity.token preserves restored session when offline',
    () async {
      GoogleSignInPlatform.instance = _ThrowingGoogleSignInPlatform(
        Exception('Play Services NETWORK_ERROR'),
      );
      final identity = GoogleIdentity(
        webClientId: 'test.apps.googleusercontent.com',
      );
      identity.restoreSession({
        'id': 'user_1',
        'name': 'Owner',
        'email': 'owner@example.com',
      });

      await expectLater(
        identity.token(),
        throwsA(isA<DriveOfflineFailure>()),
      );
      expect(identity.connection.driveReady, isTrue);
      expect(identity.connection.error, isNull);
    },
  );

  test(
    'GoogleIdentity.token clears session on explicit auth revocation',
    () async {
      GoogleSignInPlatform.instance = _ThrowingGoogleSignInPlatform(
        Exception('invalid_grant: token revoked'),
      );
      final identity = GoogleIdentity(
        webClientId: 'test.apps.googleusercontent.com',
      );
      identity.restoreSession({
        'id': 'user_1',
        'name': 'Owner',
        'email': 'owner@example.com',
      });

      await expectLater(
        identity.token(),
        throwsA(isA<VaultFailure>()),
      );
      expect(identity.connection.driveReady, isFalse);
      expect(identity.connection.error, isNotNull);
    },
  );

  test(
    'DriveSearchRepository.saved falls back to cached searches when offline',
    () async {
      final identity = Identity();
      final cache = MemoryVaultCache();
      var offline = false;
      final client = MockClient((r) async {
        if (offline) throw http.ClientException('no internet');
        return http.Response(
          jsonEncode({
            'files': [
              {
                'id': 's1',
                'description': jsonEncode({
                  'name': 'Passports',
                  'query': 'passport',
                  'filter': DriveCodec.filter(const SearchFilter()),
                }),
              },
            ],
          }),
          200,
        );
      });
      final repo = DriveSearchRepository(
        DriveStore(DriveApi(identity, client: client), cache: cache),
      );

      final online = await repo.saved();
      expect(online, hasLength(1));
      expect(online.single.name, 'Passports');

      offline = true;
      final cached = await repo.saved();
      expect(cached, hasLength(1));
      expect(cached.single.query, 'passport');
    },
  );
}
