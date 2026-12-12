/// Display settings: the labels toggle, which view Terminal opens in, whether
/// an open terminal keeps the screen on, which notifications reach this phone,
/// whether it answers them while locked, and whether the message box takes
/// dictation, the pane switcher's filter, plus the slash commands used last
/// per harness, which head the slash list, and when each channel and thread was
/// last open.
/// They live on the phone and fall back to memory when storage is blocked.
library;

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../proto/messages.dart';
import '../secure_storage.dart';
import 'goal_terms.dart';

enum TerminalView { zen, raw }

/// Appearance (decision BZ): follow the phone, or always light or dark.
enum ThemeChoice { system, light, dark }

/// The desk's rail (decision CQ): [auto] follows the window, full from 1280.
enum DeskRailMode { auto, open, min }

/// How many recently used slash commands the list keeps per harness.
const recentCommandsKept = 3;

final class Settings {
  const Settings({
    this.labelsOn = false,
    this.terminalView = TerminalView.zen,
    this.theme = ThemeChoice.system,
    this.keepAwake = false,
    this.recentCommands = const {},
    this.worktreeStart = '',
    this.dictation = true,
    this.captureArmed = false,
    this.captureRaw = true,
    this.lastSession = const {},
    this.switcherActive = false,
    this.channelReads = const {},
    Set<NotifyKind>? notifyKinds,
    this.answerWhileLocked = true,
    this.goalTerms = const {},
    this.canvasTaught = false,
    this.deskRail = DeskRailMode.auto,
    this.deskPaneWidth,
    this.deskWorkspace,
  }) : _kinds = notifyKinds;

  final Set<NotifyKind>? _kinds;

  /// Every kind a notification may carry; finished agents never notify, so
  /// there is no switch for them.
  static Set<NotifyKind> get allNotifyKinds => NotifyKind.values.toSet();

  /// Names under the agent icons on Home. Off is the calm default.
  final bool labelsOn;

  /// Which view an agent pane opens in; shells always open raw.
  final TerminalView terminalView;

  /// Appearance (decision BZ); System, the default, follows the phone.
  final ThemeChoice theme;

  /// Keep screen on (decision AQ): while a terminal is open, zen or raw, the
  /// phone doesn't sleep.
  final bool keepAwake;

  /// Harness name to its slash commands, most recent first.
  final Map<String, List<String>> recentCommands;

  /// What New worktree started last: a launcher's kind, or '' for only a shell.
  /// The form opens on it.
  final String worktreeStart;

  /// Voice input (decision AF): a mic in the zen message box's swipe tray.
  final bool dictation;

  /// Voice sessions are recorded for diagnosis (`voice_capture.dart`) and go
  /// to the recording host, until this is turned off.
  final bool captureArmed;

  /// A recorded session also opens the mic without Android's call processing.
  final bool captureRaw;

  /// The herdr session last open on each host (decision AX), which the phone
  /// asks for when it connects. Pairing names only the first one.
  final Map<String, String> lastSession;

  /// The pane switcher opens on `active` (decision AZ): resting agents and shells hidden.
  final bool switcherActive;

  /// When each channel and thread was last open (decision BK), in Unix
  /// seconds, by [channelReadKey].
  final Map<String, int> channelReads;

  /// The goal terms last picked in each workspace (decision BX), by channel.
  final Map<String, TermsChoice> goalTerms;

  /// The canvas has said its gestures on this phone.
  final bool canvasTaught;

  final DeskRailMode deskRail;

  /// The desk's pane as its seam was last dragged; null is the default width.
  final double? deskPaneWidth;

  /// The workspace last selected on the desk.
  final String? deskWorkspace;

  Settings withLastSession(String host, String? session) => copyWith(lastSession: {
        for (final MapEntry(:key, :value) in lastSession.entries)
          if (key != host) key: value,
        host: ?session,
      });

  /// The notification kinds this phone takes (decision AL), all on by default.
  /// The host keeps them too and filters before sending.
  Set<NotifyKind> get notifyKinds => _kinds ?? allNotifyKinds;

  /// Allow / Deny, options and replies work from the lock screen. Passwords and
  /// codes always open the app, whatever this says.
  final bool answerWhileLocked;

  Settings copyWith({
    bool? labelsOn,
    TerminalView? terminalView,
    ThemeChoice? theme,
    bool? keepAwake,
    Map<String, List<String>>? recentCommands,
    String? worktreeStart,
    bool? dictation,
    bool? captureArmed,
    bool? captureRaw,
    Map<String, String>? lastSession,
    bool? switcherActive,
    Map<String, int>? channelReads,
    Set<NotifyKind>? notifyKinds,
    bool? answerWhileLocked,
    Map<String, TermsChoice>? goalTerms,
    bool? canvasTaught,
    DeskRailMode? deskRail,
    // A function, so that null can be set and not only kept.
    double? Function()? deskPaneWidth,
    String? Function()? deskWorkspace,
  }) =>
      Settings(
        labelsOn: labelsOn ?? this.labelsOn,
        terminalView: terminalView ?? this.terminalView,
        theme: theme ?? this.theme,
        keepAwake: keepAwake ?? this.keepAwake,
        recentCommands: recentCommands ?? this.recentCommands,
        worktreeStart: worktreeStart ?? this.worktreeStart,
        dictation: dictation ?? this.dictation,
        captureArmed: captureArmed ?? this.captureArmed,
        captureRaw: captureRaw ?? this.captureRaw,
        lastSession: lastSession ?? this.lastSession,
        switcherActive: switcherActive ?? this.switcherActive,
        channelReads: channelReads ?? this.channelReads,
        notifyKinds: notifyKinds ?? _kinds,
        answerWhileLocked: answerWhileLocked ?? this.answerWhileLocked,
        goalTerms: goalTerms ?? this.goalTerms,
        canvasTaught: canvasTaught ?? this.canvasTaught,
        deskRail: deskRail ?? this.deskRail,
        deskPaneWidth: deskPaneWidth == null ? this.deskPaneWidth : deskPaneWidth(),
        deskWorkspace: deskWorkspace == null ? this.deskWorkspace : deskWorkspace(),
      );

  /// [name] moves to the front of [harness]'s recent commands.
  Settings usedCommand(String harness, String name) => copyWith(recentCommands: {
        ...recentCommands,
        harness: [
          name,
          ...?recentCommands[harness]?.where((n) => n != name),
        ].take(recentCommandsKept).toList(growable: false),
      });

  Map<String, Object?> toJson() => {
        'labels': labelsOn,
        'terminal_view': terminalView.name,
        'theme': theme.name,
        'keep_awake': keepAwake,
        'recent_commands': recentCommands,
        'worktree_start': worktreeStart,
        'dictation': dictation,
        'capture_armed': captureArmed,
        'capture_raw': captureRaw,
        'last_session': lastSession,
        'switcher_active': switcherActive,
        'channel_reads': channelReads,
        // What is off, so a kind this build does not know yet starts on; `notify`
        // stays for an older build put back over this one.
        'notify_off': [for (final kind in NotifyKind.values) if (!notifyKinds.contains(kind)) kind.name],
        'notify': [for (final kind in NotifyKind.values) if (notifyKinds.contains(kind)) kind.name],
        'answer_while_locked': answerWhileLocked,
        'goal_terms': {for (final MapEntry(:key, :value) in goalTerms.entries) key: value.toJson()},
        'canvas_taught': canvasTaught,
        'desk_rail': deskRail.name,
        'desk_pane_width': ?deskPaneWidth,
        'desk_workspace': ?deskWorkspace,
      };

  static Settings fromJson(Map<String, Object?> m) => Settings(
        labelsOn: m['labels'] == true,
        terminalView: m['terminal_view'] == TerminalView.raw ? TerminalView.raw : TerminalView.zen,
        theme: ThemeChoice.values.firstWhere((t) => t.name == m['theme'], orElse: () => ThemeChoice.system),
        keepAwake: m['keep_awake'] == true,
        recentCommands: _recent(m['recent_commands']),
        lastSession: switch (m['last_session']) {
          final Map<String, Object?> raw => {
              for (final MapEntry(:key, :value) in raw.entries)
                if (value is String) key: value,
            },
          _ => const {},
        },
        worktreeStart: switch (m['worktree_start']) { final String kind => kind, _ => '' },
        dictation: m['dictation'] != false,
        captureArmed: m['capture_armed'] == true,
        captureRaw: m['capture_raw'] != false,
        switcherActive: m['switcher_active'] == true,
        channelReads: switch (m['channel_reads']) {
          final Map<String, Object?> raw => {
              for (final MapEntry(:key, :value) in raw.entries)
                if (value is int) key: value,
            },
          _ => const {},
        },
        notifyKinds: _kindsOf(m['notify_off'], m['notify']),
        answerWhileLocked: m['answer_while_locked'] != false,
        canvasTaught: m['canvas_taught'] == true,
        deskRail: DeskRailMode.values.firstWhere((r) => r.name == m['desk_rail'], orElse: () => DeskRailMode.auto),
        deskPaneWidth: switch (m['desk_pane_width']) { final num width => width.toDouble(), _ => null },
        deskWorkspace: switch (m['desk_workspace']) { final String id => id, _ => null },
        goalTerms: switch (m['goal_terms']) {
          final Map<String, Object?> raw => {
              for (final MapEntry(:key, :value) in raw.entries)
                if (value is Map<String, Object?>) key: TermsChoice.fromJson(value),
            },
          _ => const {},
        },
      );

  /// Files written before [NotifyKind.done] list what is on, under `notify`,
  /// and cannot have chosen about it; ones from before the section have neither.
  static Set<NotifyKind> _kindsOf(Object? off, Object? on) {
    if (off is List<Object?>) {
      return allNotifyKinds.difference({for (final name in off) ?NotifyKind.tryFromJson(name)});
    }
    if (on is! List<Object?>) return allNotifyKinds;
    return {NotifyKind.done, for (final name in on) ?NotifyKind.tryFromJson(name)};
  }

  /// A map of string lists; anything else in it is dropped.
  static Map<String, List<String>> _recent(Object? raw) {
    if (raw is! Map<String, Object?>) return const {};
    return {
      for (final MapEntry(:key, :value) in raw.entries)
        if (value is List<Object?>) key: value.whereType<String>().toList(growable: false),
    };
  }
}

abstract interface class SettingsStore {
  Future<Settings> read();
  Future<void> write(Settings settings);
}

final class SecureSettingsStore implements SettingsStore {
  SecureSettingsStore({FlutterSecureStorage? storage})
      : _storage = storage ?? secureStorage;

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
