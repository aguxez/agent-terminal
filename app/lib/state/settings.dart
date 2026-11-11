/// Display settings: the labels toggle and which view Terminal opens in.
/// They live on the phone and fall back to memory when storage is blocked.
library;

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

enum TerminalView { zen, raw }

final class Settings {
  const Settings({this.labelsOn = false, this.terminalView = TerminalView.zen});

  /// Names under the agent icons on Home. Off is the calm default.
  final bool labelsOn;

  /// Which view an agent pane opens in; shells always open raw.
  final TerminalView terminalView;

  Settings copyWith({bool? labelsOn, TerminalView? terminalView}) => Settings(
        labelsOn: labelsOn ?? this.labelsOn,
        terminalView: terminalView ?? this.terminalView,
      );

  Map<String, Object?> toJson() => {'labels': labelsOn, 'terminal_view': terminalView.name};

  static Settings fromJson(Map<String, Object?> m) => Settings(
        labelsOn: m['labels'] == true,
        terminalView: m['terminal_view'] == TerminalView.raw ? TerminalView.raw : TerminalView.zen,
      );
}

abstract interface class SettingsStore {
  Future<Settings> read();
  Future<void> write(Settings settings);
}

final class SecureSettingsStore implements SettingsStore {
  SecureSettingsStore({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  static const _key = 'at.settings';

  final FlutterSecureStorage _storage;

  @override
  Future<Settings> read() async {
    try {
      final raw = await _storage.read(key: _key);
      if (raw == null) return const Settings();
      return Settings.fromJson(jsonDecode(raw) as Map<String, Object?>);
    } on Object {
      return const Settings();
    }
  }

  @override
  Future<void> write(Settings settings) async {
    try {
      await _storage.write(key: _key, value: jsonEncode(settings.toJson()));
    } on Object {
      // Memory-only is an acceptable fallback for a display setting.
    }
  }
}

final class MemorySettingsStore implements SettingsStore {
  MemorySettingsStore([this._settings = const Settings()]);

  Settings _settings;

  @override
  Future<Settings> read() async => _settings;

  @override
  Future<void> write(Settings settings) async => _settings = settings;
}
