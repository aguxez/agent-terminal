/// The sessions sheet (decision AX): the host's running herdr sessions, opened
/// by tapping `[ session ]` in Home's rail. A tap on another session redials
/// the link asking for it and closes onto that session's Home.
library;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import 'menu_parts.dart';

String _plural(int n, String word) => '$n $word${n == 1 ? '' : 's'}';

/// `6 workspaces · 7 agents · 1 needs you`: counts only, as Home counts them.
String sessionDetail(SessionSummary s) {
  final agents = s.agents == 0 ? 'shells only' : _plural(s.agents, 'agent');
  final waiting = s.blocked == 0 ? '' : ' · ${s.blocked} need${s.blocked == 1 ? 's' : ''} you';
  return '${_plural(s.workspaces, 'workspace')} · $agents$waiting';
}

/// The current session counted from what Home holds, until the host lists it.
SessionSummary currentSummary(AppState state) => SessionSummary(
      name: state.session,
      workspaces: state.workspaces.length,
      agents: state.agents.length,
      blocked: state.blockedCount,
    );

/// The rows in sheet order: the current session first, the rest by name.
List<SessionSummary> sessionRows(AppState state) {
  final listed = state.sessions ?? const <SessionSummary>[];
  final others = listed.where((s) => s.name != state.session).toList()..sort((a, b) => a.name.compareTo(b.name));
  final current = listed.where((s) => s.name == state.session).firstOrNull ?? currentSummary(state);
  return [current, ...others];
}

class SessionsSheet extends StatefulWidget {
  const SessionsSheet({required this.state, required this.onSwitch, super.key});

  final AppState state;

  /// Asks the controller to open [name]; false when the link can't carry it.
  final bool Function(String name) onSwitch;

  @override
  State<SessionsSheet> createState() => _SessionsSheetState();
}

class _SessionsSheetState extends State<SessionsSheet> {
  /// The session this sheet asked for; it closes once Home holds its fleet.
  String? _opening;

  @override
  void didUpdateWidget(SessionsSheet old) {
    super.didUpdateWidget(old);
    final state = widget.state;
    final opening = _opening;
    if (opening == null) return;
    if (state.sessionSwitch is SwitchMissed) {
      _opening = null;
      return;
    }
    if (state.session != opening || !state.fleetKnown || state.sessionSwitch != null) return;
    _opening = null;
    // Pop after this build: the sheet closes onto the other session's Home.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop();
    });
  }

  void _pick(String name) {
    if (widget.onSwitch(name)) setState(() => _opening = name);
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final sending = state.sessionSwitch;
    final switching = sending is SwitchSent ? sending.target : null;
    final live = state.connection == Connection.live;
    final rows = sessionRows(state);
    return SheetSurface(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Lbl('// ${state.host}'),
              MenuRows(
                children: [
                  for (final s in rows)
                    if (s.name == state.session)
                      MenuRow(
                        name: s.name,
                        detail: sessionDetail(s),
                        action: 'current',
                        semanticsLabel: '${s.name}, current session, ${sessionDetail(s)}',
                        onTap: () => Navigator.of(context).pop(),
                      )
                    else
                      MenuRow(
                        name: s.name,
                        detail: sessionDetail(s),
                        action: s.name == switching ? 'switching …' : '›',
                        semanticsLabel: '${s.name}, ${sessionDetail(s)}',
                        onTap: live && switching == null ? () => _pick(s.name) : null,
                      ),
                ],
              ),
              if (sending is SwitchMissed)
                MenuNote("// ${sending.target} isn't running any more", alert: true)
              else if (switching == null && state.connection == Connection.offline)
                MenuNote("// ${state.host} is offline, so you can't switch now")
              else if (switching == null && !live)
                MenuNote('// reconnecting to ${state.host}', ring: true),
            ],
          ),
        ),
      ),
    );
  }
}
