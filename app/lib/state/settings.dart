/// Display settings: the labels toggle, which view Terminal opens in, whether
/// an open terminal keeps the screen on, which notifications reach this phone,
/// whether it answers them while locked, and whether the message box takes
/// dictation, the pane switcher's filter, plus the slash commands used last
/// per harness, which head the slash list, the workspaces marked priority, and
/// when each channel and thread was last open.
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
    this.priority = const {},
    this.captureArmed = false,
    this.captureRaw = true,
    this.lastSession = const {},
    this.switcherActive = false,
    this.channelReads = const {},
    Set<NotifyKind>? notifyKinds,
    this.answerWhileLocked = true,
    this.channelNudged = false,
    this.goalTerms = const {},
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

  /// Priority workspaces (decision AP): `host/session` to the folders marked
  /// there. Keyed by folder because herdr reuses workspace ids after a restart.
  final Map<String, List<String>> priority;

  /// The herdr session last open on each host (decision AX), which the phone
  /// asks for when it connects. Pairing names only the first one.
  final Map<String, String> lastSession;

  /// The pane switcher opens on `active` (decision AZ): resting agents and shells hidden.
  final bool switcherActive;

  /// When each channel and thread was last open (decision BK), in Unix
  /// seconds, by [channelReadKey].
  final Map<String, int> channelReads;

  /// Home's first channel row has shown its swipe once (decision BU).
  final bool channelNudged;

  /// The goal terms last picked in each workspace (decision BX), by channel.
  final Map<String, TermsChoice> goalTerms;

  /// The terms a new goal in [channel] starts on.
  TermsChoice termsFor(String channel) => goalTerms[channel] ?? const TermsChoice();

  Settings withLastSession(String host, String? session) => copyWith(lastSession: {
        for (final MapEntry(:key, :value) in lastSession.entries)
          if (key != host) key: value,
        host: ?session,
      });

  Set<String> priorityIn(String host, String session) => {...?priority[_where(host, session)]};

  /// [folder] joins or leaves the priority workspaces of [host]'s [session].
  Settings togglePriority(String host, String session, String folder) {
    final where = _where(host, session);
    final marked = priorityIn(host, session);
    if (!marked.remove(folder)) marked.add(folder);
    return copyWith(priority: {
      for (final MapEntry(:key, :value) in priority.entries)
        if (key != where) key: value,
      if (marked.isNotEmpty) where: marked.toList(growable: false),
    });
  }

  static String _where(String host, String session) => '$host/$session';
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
    Map<String, List<String>>? priority,
    bool? captureArmed,
    bool? captureRaw,
    Map<String, String>? lastSession,
    bool? switcherActive,
    Map<String, int>? channelReads,
    Set<NotifyKind>? notifyKinds,
    bool? answerWhileLocked,
    bool? channelNudged,
    Map<String, TermsChoice>? goalTerms,
  }) =>
      Settings(
        labelsOn: labelsOn ?? this.labelsOn,
        terminalView: terminalView ?? this.terminalView,
        theme: theme ?? this.theme,
        keepAwake: keepAwake ?? this.keepAwake,
        recentCommands: recentCommands ?? this.recentCommands,
        worktreeStart: worktreeStart ?? this.worktreeStart,
        dictation: dictation ?? this.dictation,
        priority: priority ?? this.priority,
        captureArmed: captureArmed ?? this.captureArmed,
        captureRaw: captureRaw ?? this.captureRaw,
        lastSession: lastSession ?? this.lastSession,
        switcherActive: switcherActive ?? this.switcherActive,
        channelReads: channelReads ?? this.channelReads,
        notifyKinds: notifyKinds ?? _kinds,
        answerWhileLocked: answerWhileLocked ?? this.answerWhileLocked,
        channelNudged: channelNudged ?? this.channelNudged,
        goalTerms: goalTerms ?? this.goalTerms,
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
        'priority': priority,
        'capture_armed': captureArmed,
        'capture_raw': captureRaw,
        'last_session': lastSession,
        'switcher_active': switcherActive,
        'channel_reads': channelReads,
        'notify': [for (final kind in NotifyKind.values) if (notifyKinds.contains(kind)) kind.name],
        'answer_while_locked': answerWhileLocked,
        'channel_nudged': channelNudged,
        'goal_terms': {for (final MapEntry(:key, :value) in goalTerms.entries) key: value.toJson()},
      };

  static Settings fromJson(Map<String, Object?> m) => Settings(
        labelsOn: m['labels'] == true,
        terminalView: m['terminal_view'] == TerminalView.raw ? TerminalView.raw : TerminalView.zen,
        theme: ThemeChoice.values.firstWhere((t) => t.name == m['theme'], orElse: () => ThemeChoice.system),
        keepAwake: m['keep_awake'] == true,
        recentCommands: _recent(m['recent_commands']),
        priority: _recent(m['priority']),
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
        channelNudged: m['channel_nudged'] == true,
        channelReads: switch (m['channel_reads']) {
          final Map<String, Object?> raw => {
              for (final MapEntry(:key, :value) in raw.entries)
                if (value is int) key: value,
            },
          _ => const {},
        },
        notifyKinds: _kindsOf(m['notify']),
        answerWhileLocked: m['answer_while_locked'] != false,
        goalTerms: switch (m['goal_terms']) {
          final Map<String, Object?> raw => {
              for (final MapEntry(:key, :value) in raw.entries)
                if (value is Map<String, Object?>) key: TermsChoice.fromJson(value),
            },
          _ => const {},
        },
      );

  /// A settings file written before the section existed has no `notify` list,
  /// and then every kind is on.
  static Set<NotifyKind> _kindsOf(Object? raw) {
    if (raw is! List<Object?>) return allNotifyKinds;
    return {
      for (final name in raw) ?NotifyKind.tryFromJson(name),
    };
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
