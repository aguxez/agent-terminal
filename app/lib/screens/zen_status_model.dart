/// Pure immutable view model and parsing helpers for the Zen chat status
/// Accessory. Keeps all string parsing out of `build` methods.
library;

import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';

/// Hermes's own clock shape: `14s`, `10m 3s`, `1h 2m`.
String workingClock(int seconds) {
  if (seconds < 60) return '${seconds}s';
  if (seconds < 3600) return '${seconds ~/ 60}m ${seconds % 60}s';
  return '${seconds ~/ 3600}h ${seconds ~/ 60 % 60}m';
}

/// High-level phase of the Zen status Accessory pill.
enum ZenStatusPhase { idle, working, needsYou, reconnecting }

/// Normalized `Busy.extras` fields (model name, context %, remaining notes).
final class ParsedBusyExtras {
  const ParsedBusyExtras({
    this.model,
    this.contextPct,
    this.remainingExtras = const [],
  });

  final String? model;
  final int? contextPct;
  final List<String> remainingExtras;
}

/// Binary Allow/Deny approval payload rendered in the Needs-you overlay.
final class ZenNeedsApproval {
  const ZenNeedsApproval({
    required this.text,
    required this.live,
    this.command,
  });

  final String text;
  final String? command;
  final bool live;
}

/// Normalized immutable snapshot of everything the Zen status Accessory renders.
final class ZenStatusData {
  const ZenStatusData({
    required this.phase,
    required this.agentName,
    required this.verb,
    this.working,
    this.model,
    this.contextPct,
    this.remainingExtras = const [],
    this.subagents,
    this.processes,
    this.needsApproval,
  });

  final ZenStatusPhase phase;
  final String agentName;
  final String verb;
  final Working? working;
  final String? model;
  final int? contextPct;
  final List<String> remainingExtras;
  final Subagents? subagents;
  final Processes? processes;
  final ZenNeedsApproval? needsApproval;

  bool get visible => phase != ZenStatusPhase.idle;

  int get backgroundCount => (subagents?.live ?? 0) + (processes?.live ?? 0);

  bool get hasBackground => subagents != null || processes != null;

  bool get hasContextInfo =>
      model != null || contextPct != null || remainingExtras.isNotEmpty;

  /// Semantic summary of active background tasks (e.g. `2 subagents running`).
  String? get backgroundSemanticsLabel {
    final counts = [
      if (subagents != null) subagentCount(subagents!.live),
      if (processes != null) processCount(processes!.live),
    ];
    if (counts.isEmpty) return null;
    return '${counts.join(' and ')} running';
  }

  static final _contextPctPattern = RegExp(
    r'^(\d{1,3})%(?:\s+context)?$',
    caseSensitive: false,
  );
  static final _tokenCountPattern = RegExp(
    r'^[↓↑]?\s*[\d,.]+k?\s*tokens?$',
    caseSensitive: false,
  );

  /// Parses `Busy.extras` once outside `build`.
  static ParsedBusyExtras parseExtras(List<String> extras) {
    String? model;
    int? contextPct;
    final remaining = <String>[];

    for (final raw in extras) {
      final item = raw.trim();
      if (item.isEmpty) continue;

      final pctMatch = _contextPctPattern.firstMatch(item);
      if (pctMatch != null && contextPct == null) {
        final parsed = int.tryParse(pctMatch.group(1) ?? '');
        if (parsed != null) {
          contextPct = parsed.clamp(0, 100);
          continue;
        }
      }

      if (model == null &&
          !_tokenCountPattern.hasMatch(item) &&
          !item.startsWith('/')) {
        model = item;
        continue;
      }

      remaining.add(item);
    }

    return ParsedBusyExtras(
      model: model,
      contextPct: contextPct,
      remainingExtras: List.unmodifiable(remaining),
    );
  }

  /// Builds a normalized [ZenStatusData] from pane state.
  factory ZenStatusData.from({
    required String agentName,
    required AgentStatus? agentStatus,
    required Connection connection,
    required bool hasTurns,
    Working? working,
    Subagents? subagents,
    Processes? processes,
    Question? question,
  }) {
    final trouble = connection != Connection.live;
    final parsed = parseExtras(working?.busy.extras ?? const []);

    if (question != null) {
      final kind = question.kind;
      if (kind is ApproveQuestion && kind.more.isEmpty) {
        return ZenStatusData(
          phase: ZenStatusPhase.needsYou,
          agentName: agentName,
          verb: 'Needs you',
          working: working,
          model: parsed.model,
          contextPct: parsed.contextPct,
          remainingExtras: parsed.remainingExtras,
          subagents: trouble ? null : subagents,
          processes: trouble ? null : processes,
          needsApproval: ZenNeedsApproval(
            text: question.text,
            command: kind.command,
            live: !trouble,
          ),
        );
      }
      return ZenStatusData(
        phase: ZenStatusPhase.idle,
        agentName: agentName,
        verb: '',
        model: parsed.model,
        contextPct: parsed.contextPct,
        remainingExtras: parsed.remainingExtras,
      );
    }

    if (trouble) {
      return ZenStatusData(
        phase: ZenStatusPhase.reconnecting,
        agentName: agentName,
        verb: 'Reconnecting…',
        model: parsed.model,
        contextPct: parsed.contextPct,
        remainingExtras: parsed.remainingExtras,
      );
    }

    final isWorking = agentStatus == AgentStatus.working && hasTurns;
    if (isWorking) {
      return ZenStatusData(
        phase: ZenStatusPhase.working,
        agentName: agentName,
        verb: working?.busy.verb ?? 'working',
        working: working,
        model: parsed.model,
        contextPct: parsed.contextPct,
        remainingExtras: parsed.remainingExtras,
        subagents: subagents,
        processes: processes,
      );
    }

    if (subagents != null || processes != null) {
      final counts = [
        if (subagents != null) subagentCount(subagents.live),
        if (processes != null) processCount(processes.live),
      ];
      return ZenStatusData(
        phase: ZenStatusPhase.working,
        agentName: agentName,
        verb: counts.join(' · '),
        working: working,
        model: parsed.model,
        contextPct: parsed.contextPct,
        remainingExtras: parsed.remainingExtras,
        subagents: subagents,
        processes: processes,
      );
    }

    return ZenStatusData(
      phase: ZenStatusPhase.idle,
      agentName: agentName,
      verb: '',
      model: parsed.model,
      contextPct: parsed.contextPct,
      remainingExtras: parsed.remainingExtras,
    );
  }
}
