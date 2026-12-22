/// The desk's search: workspaces, goals, agents and actions in one list
/// (decision CQ). It has no entrance and no exit: it is opened from the
/// keyboard all day.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../state/app_state.dart';
import 'desk_kbd.dart';
import 'desk_model.dart';

/// Completes with the chosen entry's `actionId`, or null when closed.
Future<String?> showDeskPalette(
  BuildContext context, {
  required AppState state,
  required bool railCollapsed,
  required int askCount,
  String query = '',
}) =>
    showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close search',
      barrierColor: AtColors.scrim,
      transitionDuration: Duration.zero,
      pageBuilder: (context, _, _) =>
          DeskPalette(state: state, railCollapsed: railCollapsed, askCount: askCount, query: query),
    );

class DeskPalette extends StatefulWidget {
  const DeskPalette({required this.state, required this.railCollapsed, required this.askCount, this.query = '', super.key});

  final AppState state;
  final bool railCollapsed;
  final int askCount;
  final String query;

  @override
  State<DeskPalette> createState() => _DeskPaletteState();
}

class _DeskPaletteState extends State<DeskPalette> {
  late final List<DeskSearchEntry> _entries =
      deskBuildSearchEntries(widget.state, railCollapsed: widget.railCollapsed, askCount: widget.askCount);
  late final _query = TextEditingController(text: widget.query);
  late var _found = deskFilterSearch(_entries, widget.query);
  final _selectedRow = GlobalKey();
  late var _typed = widget.query;
  var _selected = 0;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _search(String text) {
    // The field also reports moves of its cursor.
    if (text == _typed) return;
    setState(() {
      _typed = text;
      _found = deskFilterSearch(_entries, text);
      _selected = 0;
    });
  }

  void _move(int by) {
    final count = _found.shown.length;
    if (count == 0) return;
    setState(() => _selected = (_selected + by) % count);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = _selectedRow.currentContext;
      if (row == null) return;
      for (final policy in const [
        ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ]) {
        unawaited(Scrollable.ensureVisible(row, alignmentPolicy: policy));
      }
    });
  }

  void _run(int index) {
    if (index < _found.shown.length) Navigator.of(context).pop(_found.shown[index].actionId);
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    // While a word is being composed, the keys belong to the keyboard.
    if (event is KeyUpEvent || _query.value.composing.isValid && !_query.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final control = HardwareKeyboard.instance.isControlPressed;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown || control && key == LogicalKeyboardKey.keyN) {
      _move(1);
    } else if (key == LogicalKeyboardKey.arrowUp || control && key == LogicalKeyboardKey.keyP) {
      _move(-1);
    } else if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      if (event is KeyDownEvent) _run(_selected);
    } else if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) Navigator.of(context).pop();
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(top: screen.height * 0.12, bottom: inset),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: math.max(0, math.min(640, screen.width - 48)),
            maxHeight: math.max(0, math.min(560, screen.height - 120)),
          ),
          child: AtM3eSurface(
            borderRadius: AtGlassRadii.chrome,
            child: Material(
              type: MaterialType.transparency,
              child: Focus(
                onKeyEvent: _key,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [_field(), Rule(color: AtGlassTokens.border()), Flexible(child: _results()), Rule(color: AtGlassTokens.border()), _foot()],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _field() => Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.space3, AtSpace.space3, AtSpace.space3, AtSpace.space2),
        child: Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
          decoration: BoxDecoration(
            color: AtGlassTokens.tonalWell(),
            borderRadius: BorderRadius.circular(AtGlassRadii.pill),
            border: Border.all(color: AtGlassTokens.border()),
          ),
          child: Row(
            spacing: AtSpace.space3,
            children: [
              CustomPaint(size: const Size(18, 18), painter: _SearchGlass(AtColors.mu)),
              Expanded(
                child: Semantics(
                  label: 'Search workspaces, goals and agents',
                  textField: true,
                  child: TextField(
                    controller: _query,
                    autofocus: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    onChanged: _search,
                    // A hardware Enter is taken above; this is an on-screen keyboard's.
                    onSubmitted: (_) => _run(_selected),
                    style: AtText.body,
                    cursorColor: AtColors.ink,
                    cursorWidth: 1.5,
                    cursorRadius: Radius.zero,
                    decoration: InputDecoration.collapsed(
                      hintText: 'Workspaces, goals, agents, actions',
                      hintStyle: AtText.body.copyWith(color: AtColors.mu),
                    ),
                  ),
                ),
              ),
              const DeskKbd('Esc'),
            ],
          ),
        ),
      );

  Widget _results() {
    final (:shown, :more) = _found;
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: AtSpace.space2, vertical: AtSpace.space1),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (shown.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.space4, vertical: AtSpace.space6),
              child: Lbl(
                '// nothing matches “${_query.text.trim()}” · try a workspace, a goal number or an agent',
                maxLines: null,
              ),
            ),
          for (final (index, entry) in shown.indexed) ...[
            if (index == 0 || shown[index - 1].group != entry.group)
              Padding(
                padding: const EdgeInsets.fromLTRB(AtSpace.space4, AtSpace.space3, AtSpace.space4, AtSpace.space1),
                child: Lbl(
                  '// ${entry.group.name}'
                  '${switch (more[entry.group]) { final count? => ' · $count more, type to narrow', null => '' }}',
                  maxLines: null,
                ),
              ),
            KeyedSubtree(key: index == _selected ? _selectedRow : null, child: _option(index, entry)),
          ],
        ],
      ),
    );
  }

  Widget _option(int index, DeskSearchEntry entry) {
    final selected = index == _selected;
    final keys = entry.shortcutKeys;
    return MergeSemantics(
      child: Semantics(
        button: true,
        selected: selected,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          // Hover, not enter: rows scrolling under a still pointer keep the selection.
          onHover: (_) {
            if (_selected != index) setState(() => _selected = index);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _run(index),
            child: Container(
              constraints: const BoxConstraints(minHeight: AtSizes.hit),
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3, vertical: AtSpace.space1),
              decoration: BoxDecoration(
                color: selected ? AtColors.acc.withValues(alpha: 0.12) : null,
                borderRadius: BorderRadius.circular(AtGlassRadii.control),
                border: selected ? Border.all(color: AtColors.accText.withValues(alpha: 0.65)) : null,
              ),
              child: Row(
                spacing: AtSpace.space3,
                children: [
                  _mark(entry),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: AtSpace.spaceHalf,
                      children: [
                        Text(
                          entry.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AtText.ui,
                        ),
                        if (entry.subtitle.isNotEmpty) Lbl(entry.subtitle),
                      ],
                    ),
                  ),
                  if (keys != null) DeskKbd(keys),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _mark(DeskSearchEntry entry) {
    if (entry.harnessKind case final harness?) return _boxed(AgentLogo(harness.name, size: 18));
    if (entry.isTerminalIcon) return _boxed(const Glyph(GlyphShape.shell, size: 18));
    return switch (entry.status) {
      DeskSearchStatus.needsYou => const StatusDot(blocked: true),
      DeskSearchStatus.working => StatusDot(color: AtColors.stWorking),
      DeskSearchStatus.finished => StatusDot(color: AtColors.stDone),
      DeskSearchStatus.failed => StatusDot(color: AtColors.stFailed),
      DeskSearchStatus.resting || DeskSearchStatus.canceled => const StatusDot(),
      null => _boxed(const RotatedBox(quarterTurns: 3, child: Glyph(GlyphShape.chevronDown, size: 18))),
    };
  }

  Widget _boxed(Widget child) => SizedBox.square(dimension: 20, child: Center(child: child));

  Widget _foot() => const Padding(
        padding: EdgeInsets.symmetric(horizontal: AtSpace.space4, vertical: AtSpace.space2),
        child: Row(
          spacing: AtSpace.space4,
          children: [
            Row(mainAxisSize: MainAxisSize.min, spacing: AtSpace.space1, children: [DeskKbd('↑ ↓'), Lbl('move')]),
            Row(mainAxisSize: MainAxisSize.min, spacing: AtSpace.space1, children: [DeskKbd('↵'), Lbl('open')]),
          ],
        ),
      );
}

class _SearchGlass extends CustomPainter {
  _SearchGlass(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final u = size.width / 24;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3 * size.width / 20
      ..strokeCap = StrokeCap.round;
    canvas.drawCircle(Offset(11 * u, 11 * u), 6 * u, paint);
    canvas.drawLine(Offset(20 * u, 20 * u), Offset(15.5 * u, 15.5 * u), paint);
  }

  @override
  bool shouldRepaint(_SearchGlass old) => old.color != color;
}
