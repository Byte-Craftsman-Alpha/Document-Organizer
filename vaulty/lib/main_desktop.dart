import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'app/bootstrap.dart';
import 'app/live_bootstrap.dart';
import 'data/device/file_actions.dart';
import 'features/settings/providers/ui_preferences.dart';
import 'features/transfer/data/direct_share_ffi.dart';
import 'main.dart';

/// Full Vaulty Desktop GUI entrypoint (Linux & Windows).
///
/// Runs the **EXACT original Vaulty Flutter/Dart UI/UX** (`VaultyApp`) with
/// every screen and feature intact (Home, Documents, Detail/Preview, Upload,
/// Search, Trash, Direct Share, Settings, Onboarding, App Lock, EN/HI, themes),
/// while automatically loading the compiled **Rust native background libraries**
/// (`direct_share_core` + `vaulty_rust_chunker`) via `dart:ffi` for chunking,
/// adaptive compression selection, hashing, and zero-copy file reconstruction.
///
/// Launch modes:
/// - Supply a Google **Desktop** OAuth client ID via `--dart-define=GOOGLE_DESKTOP_CLIENT_ID=...`
///   or force live mode with `--dart-define=LIVE=true` to use `liveOverrides()`.
/// - On Linux/Windows where `google_sign_in` has no native plugin implementation,
///   defaults to full interactive local vault mode (`mockOverrides()`) so every
///   screen and Direct Share works immediately without hitting `MissingPluginException`.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache
    ..maximumSize = 80
    ..maximumSizeBytes = 48 * 1024 * 1024;
  GoogleFonts.config.allowRuntimeFetching = false;
  unawaited(pruneOpenedFiles().catchError((Object _) {}));

  // Initialize native Rust background accelerator (chunking / hashing / compression).
  final rustFfi = DirectShareFfi.instance;
  debugPrint(
    'Vaulty Desktop Rust FFI — '
    'direct_share_core: ${rustFfi.isNativeLoaded ? 'LOADED (DS${rustFfi.protocolVersion()})' : 'Dart fallback'}, '
    'vaulty_rust_chunker: ${rustFfi.isChunkerLoaded ? 'LOADED' : 'Dart fallback'}',
  );

  final ui = await UiPreferencesController.load();
  const forceDemo = bool.fromEnvironment('DEMO', defaultValue: false);
  const forceLive = bool.fromEnvironment('LIVE', defaultValue: false);
  const desktopClientId = String.fromEnvironment('GOOGLE_DESKTOP_CLIENT_ID');

  final isDesktopOs = Platform.isLinux || Platform.isWindows;
  final useLive = !forceDemo &&
      (forceLive ||
          desktopClientId.isNotEmpty ||
          !isDesktopOs);

  if (!useLive && isDesktopOs) {
    debugPrint(
      'Vaulty Desktop: google_sign_in has no native Linux/Windows plugin; '
      'starting full VaultyApp locally (Direct Share uses real network + Rust FFI).',
    );
  }

  final overrides = useLive
      ? await liveOverrides(
          clientId: desktopClientId.isNotEmpty ? desktopClientId : null,
        )
      : mockOverrides();

  runApp(
    ProviderScope(
      overrides: [
        ...overrides,
        uiPreferencesProvider.overrideWith((ref) => ui),
      ],
      child: const VaultyApp(),
    ),
  );
}
