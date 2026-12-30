import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../data/cache/preview_cache.dart';
import '../../../data/cache/cache_config.dart';

enum DocumentViewMode { list, tiles, grid, compact }

class UiPreferences {
  const UiPreferences({
    this.language = 'system',
    this.theme,
    this.onboarded = true,
    this.maxCacheMb = 256,
    this.documentView = DocumentViewMode.list,
  });
  final String language;
  final String? theme;
  final bool onboarded;
  final int maxCacheMb;
  final DocumentViewMode documentView;
}

final uiPreferencesProvider =
    StateNotifierProvider<UiPreferencesController, UiPreferences>(
      (ref) => UiPreferencesController(),
    );

class UiPreferencesController extends StateNotifier<UiPreferences> {
  UiPreferencesController({
    UiPreferences initial = const UiPreferences(),
    this.storage,
  }) : super(initial) {
    PreviewCache.instance.configure(maxCacheMb: initial.maxCacheMb);
    applyMaxCacheMb(initial.maxCacheMb);
  }
  final SharedPreferences? storage;
  Future<void> _queue = Future.value();
  static Future<UiPreferencesController> load() async {
    final p = await SharedPreferences.getInstance();
    final viewName = p.getString('vaulty.ui.documentView');
    final viewMode = DocumentViewMode.values.firstWhere(
      (v) => v.name == viewName,
      orElse: () => DocumentViewMode.list,
    );
    return UiPreferencesController(
      storage: p,
      initial: UiPreferences(
        language: p.getString('vaulty.ui.language') ?? 'system',
        theme: p.getString('vaulty.ui.theme'),
        onboarded: p.getBool('vaulty.ui.onboarded') ?? false,
        maxCacheMb: (p.getInt('vaulty.ui.maxCacheMb') ?? 256).clamp(32, 2048),
        documentView: viewMode,
      ),
    );
  }

  Future<void> save({
    String? language,
    String? theme,
    bool? onboarded,
    int? maxCacheMb,
    DocumentViewMode? documentView,
  }) {
    final nextCache = (maxCacheMb ?? state.maxCacheMb).clamp(32, 2048);
    final next = UiPreferences(
      language: language ?? state.language,
      theme: theme ?? state.theme,
      onboarded: onboarded ?? state.onboarded,
      maxCacheMb: nextCache,
      documentView: documentView ?? state.documentView,
    );
    state = next;
    PreviewCache.instance.configure(maxCacheMb: nextCache);
    applyMaxCacheMb(nextCache);
    final job = _queue.then((_) async {
      if (storage == null) return;
      await storage!.setString('vaulty.ui.language', next.language);
      if (next.theme != null) {
        await storage!.setString('vaulty.ui.theme', next.theme!);
      }
      await storage!.setBool('vaulty.ui.onboarded', next.onboarded);
      await storage!.setInt('vaulty.ui.maxCacheMb', next.maxCacheMb);
      await storage!.setString('vaulty.ui.documentView', next.documentView.name);
    });
    _queue = job.catchError((Object _) {});
    return job;
  }
}

final localeProvider = Provider<Locale?>((ref) {
  final code = ref.watch(uiPreferencesProvider).language;
  return code == 'system' ? null : Locale(code == 'hi' ? 'hi' : 'en');
});
