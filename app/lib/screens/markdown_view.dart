/// Agent output, formatted rather than flattened: headings, lists, inline code,
/// tables and code tiles that scroll inside themselves. Small on purpose — the
/// adapter sends markdown, the app draws the parts the design names.
library;

import 'dart:math' as math;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../state/mention_mark.dart';
import 'surface.dart';

sealed class _Block {
  const _Block();
}

final class _Heading extends _Block {
  const _Heading(this.runs);

  final List<InlineRun> runs;
}

final class _Paragraph extends _Block {
  const _Paragraph(this.runs);

  final List<InlineRun> runs;
}

final class _Bullets extends _Block {
  const _Bullets(this.items, {required this.ordered});

  final List<List<InlineRun>> items;
  final bool ordered;
}

final class _Code extends _Block {
  const _Code(this.lines, this.language);

  final String lines;
  final String language;
}

final class _Table extends _Block {
  const _Table(this.head, this.rows);

  final List<String> head;
  final List<List<List<InlineRun>>> rows;
}

final _headingLine = RegExp(r'^#{1,6}\s+(.*)$');
final _bulletLine = RegExp(r'^\s*[-*]\s+(.*)$');
final _numberedLine = RegExp(r'^\s*\d+[.)]\s+(.*)$');
final _tableEdgeLeft = RegExp(r'^\|');
final _tableEdgeRight = RegExp(r'\|$');
final _inlineMarks = RegExp(r'`([^`]+)`|\*\*([^*]+)\*\*|\[([^\]]+)\]\(([^)\s]+)\)|<((?:https?://|mailto:)[^>\s]+)>');

TextStyle get _headingStyle => AtText.body.copyWith(
  fontSize: 17,
  fontWeight: FontWeight.w500,
  letterSpacing: -0.17,
  height: 1.35,
);

/// How many sources were parsed rather than found in [_parsed]; the guard
/// tests read it to prove a rebuild does not parse again.
@visibleForTesting
int markdownParses = 0;

/// How many sources were measured for the fold rather than found in [_estimated].
@visibleForTesting
int markdownMeasures = 0;

/// What a source parsed to, newest last. A long log builds its messages as they
/// scroll into view and drops them as they leave, so the parse outlives the
/// widget: scrolling back through a log reads this instead of parsing again.
final _parsed = <String, List<_Block>>{};
const _parsedKept = 512;

/// Runs keep the colours of the palette they were parsed under (inline code's
/// tile), so a theme switch (decision BZ) parses each row again once.
AtPalette? _parsedFor;

@visibleForTesting
void forgetMarkdown() {
  _parsed.clear();
  _estimated.clear();
}

List<_Block> _blocksOf(String source) {
  if (!identical(_parsedFor, AtColors.current)) {
    _parsed.clear();
    _parsedFor = AtColors.current;
  }
  final held = _parsed.remove(source);
  if (held != null) {
    _parsed[source] = held;
    return held;
  }
  markdownParses += 1;
  final blocks = _parse(source);
  _parsed[source] = blocks;
  if (_parsed.length > _parsedKept) _parsed.remove(_parsed.keys.first);
  return blocks;
}

List<InlineRun> _runs(String text, TextStyle style) => parseInline(text, style: style);

List<_Block> _parse(String source) {
  final blocks = <_Block>[];
  final lines = source.split('\n');
  var i = 0;
  final paragraph = <String>[];

  void flush() {
    if (paragraph.isEmpty) return;
    blocks.add(_Paragraph(_runs(paragraph.join(' ').trim(), AtText.body)));
    paragraph.clear();
  }

  while (i < lines.length) {
    final line = lines[i];
    if (line.trim().isEmpty) {
      flush();
      i += 1;
      continue;
    }
    if (line.trimLeft().startsWith('```')) {
      flush();
      final language = line.trim().substring(3).trim();
      final body = <String>[];
      i += 1;
      while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
        body.add(lines[i]);
        i += 1;
      }
      i += 1;
      blocks.add(_Code(body.join('\n'), language.isEmpty ? 'code' : language));
      continue;
    }
    final heading = _headingLine.firstMatch(line.trim());
    if (heading != null) {
      flush();
      blocks.add(_Heading(_runs(heading.group(1)!.trim(), _headingStyle)));
      i += 1;
      continue;
    }
    final bullet = _bulletLine.firstMatch(line);
    if (bullet != null) {
      flush();
      final items = <List<InlineRun>>[];
      while (i < lines.length) {
        final m = _bulletLine.firstMatch(lines[i]);
        if (m == null) break;
        items.add(_runs(m.group(1)!.trim(), AtText.body));
        i += 1;
      }
      blocks.add(_Bullets(items, ordered: false));
      continue;
    }
    final numbered = _numberedLine.firstMatch(line);
    if (numbered != null) {
      flush();
      final items = <List<InlineRun>>[];
      while (i < lines.length) {
        final m = _numberedLine.firstMatch(lines[i]);
        if (m == null) break;
        items.add(_runs(m.group(1)!.trim(), AtText.body));
        i += 1;
      }
      blocks.add(_Bullets(items, ordered: true));
      continue;
    }
    if (line.trimLeft().startsWith('|') && i + 1 < lines.length && lines[i + 1].contains('---')) {
      flush();
      List<String> cells(String row) => row
          .trim()
          .replaceAll(_tableEdgeLeft, '')
          .replaceAll(_tableEdgeRight, '')
          .split('|')
          .map((c) => c.trim())
          .toList();
      final head = cells(line);
      i += 2;
      final rows = <List<List<InlineRun>>>[];
      while (i < lines.length && lines[i].trimLeft().startsWith('|')) {
        rows.add([for (final cell in cells(lines[i])) _runs(cell, AtText.small)]);
        i += 1;
      }
      blocks.add(_Table(head, rows));
      continue;
    }
    paragraph.add(line.trim());
    i += 1;
  }
  flush();
  return blocks;
}

/// What a line reads once its markup is gone: a link shows its label, not its URL.
String _shown(List<InlineRun> runs) => runs.map((r) => r.text).join();

/// [estimateMarkdownLines] answers kept by source and width: a reply's fold
/// asks again each time its row is laid out.
final _estimated = <(String, double, TextScaler), int>{};

/// Rough line count of a piece of markdown at [width], its text drawn through
/// [scaler], for the 12-line fold.
int estimateMarkdownLines(String source, double width, [TextScaler scaler = TextScaler.noScaling]) {
  final key = (source, width, scaler);
  final held = _estimated.remove(key);
  if (held != null) {
    _estimated[key] = held;
    return held;
  }
  markdownMeasures += 1;
  final lines = _measure(source, width, scaler);
  _estimated[key] = lines;
  if (_estimated.length > _parsedKept) _estimated.remove(_estimated.keys.first);
  return lines;
}

/// The column a list's markers stand in: the design's 28, and wider when the
/// last number or the phone's text size needs it.
double _markerWidth(int items, bool ordered, TextScaler scaler) {
  final columns = ordered ? '$items.'.length : 1;
  return math.max(28, columns * scaler.scale(AtType.textMono) * 0.6 + 6);
}

int _measure(String source, double width, TextScaler scaler) {
  final painter = TextPainter(textDirection: TextDirection.ltr, textScaler: scaler);
  var count = 0;
  for (final block in _blocksOf(source)) {
    switch (block) {
      case _Heading(:final runs):
        painter.text = TextSpan(text: _shown(runs), style: AtText.body.copyWith(fontWeight: FontWeight.w500));
        painter.layout(maxWidth: width);
        count += painter.computeLineMetrics().length;
      case _Paragraph(:final runs):
        painter.text = TextSpan(text: _shown(runs), style: AtText.body);
        painter.layout(maxWidth: width);
        count += painter.computeLineMetrics().length;
      case _Bullets(:final items, :final ordered):
        final marker = _markerWidth(items.length, ordered, scaler);
        for (final item in items) {
          painter.text = TextSpan(text: _shown(item), style: AtText.body);
          painter.layout(maxWidth: math.max(0, width - marker));
          count += painter.computeLineMetrics().length;
        }
      case _Code(:final lines):
        count += lines.split('\n').length;
      case _Table(:final rows):
        count += rows.length + 1;
    }
  }
  return count;
}

class MarkdownView extends StatelessWidget {
  const MarkdownView(this.source, {super.key});

  final String source;

  @override
  Widget build(BuildContext context) {
    final blocks = _blocksOf(source);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < blocks.length; i++)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : AtSpace.space2 + 2),
            child: _block(blocks[i], MediaQuery.textScalerOf(context)),
          ),
      ],
    );
  }

  Widget _block(_Block block, TextScaler scaler) => switch (block) {
        _Heading(:final runs) => InlineText(runs: runs, style: _headingStyle),
        _Paragraph(:final runs) => InlineText(runs: runs, style: AtText.body),
        _Bullets(:final items, :final ordered) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < items.length; i++)
                Padding(
                  padding: EdgeInsets.only(top: i == 0 ? 0 : 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: _markerWidth(items.length, ordered, scaler),
                        child: Text(
                          ordered ? '${i + 1}.' : '–',
                          style: AtText.mono.copyWith(color: AtColors.mu, height: 1.55),
                        ),
                      ),
                      Expanded(child: InlineText(runs: items[i], style: AtText.body)),
                    ],
                  ),
                ),
            ],
          ),
        _Code(:final lines, :final language) => _CodeTileBody(text: lines, label: language),
        _Table(:final head, :final rows) => SwipeScroll(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [for (final h in head) _headCell(h)]),
                Container(height: 1, color: AtColors.ink),
                for (final row in rows)
                  Row(
                    children: [
                      for (final cell in row) _cell(cell),
                    ],
                  ),
              ],
            ),
          ),
      };

  Widget _headCell(String text) => _cellBox(
        header: true,
        child: Text(
          text.toUpperCase(),
          style: AtText.label.copyWith(letterSpacing: AtType.trackingCaps * 10.5),
        ),
      );

  Widget _cell(List<InlineRun> runs) => _cellBox(
        header: false,
        child: InlineText(runs: runs, style: AtText.small),
      );

  Widget _cellBox({required bool header, required Widget child}) => Container(
        width: 120,
        padding: const EdgeInsets.fromLTRB(0, 8, 12, 8),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: header ? AtColors.ink : AtColors.line)),
        ),
        child: child,
      );
}

class _CodeTileBody extends StatelessWidget {
  const _CodeTileBody({required this.text, required this.label});

  final String text;
  final String label;

  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        color: AtColors.tile,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
              child: Lbl(label),
            ),
            SwipeScroll(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
              child: Text(text, style: AtText.mono.copyWith(height: 1.6)),
            ),
          ],
        ),
      );
}

/// A piece of a line: its text, a style over the paragraph's, where it links,
/// and the pane it names when it is an `@name` of a member the fleet holds.
@immutable
final class InlineRun {
  const InlineRun(this.text, {this.style, this.link, this.mention});

  final String text;
  final TextStyle? style;
  final Uri? link;
  final String? mention;

  @override
  bool operator ==(Object other) =>
      other is InlineRun &&
      other.text == text &&
      other.style == style &&
      other.link == link &&
      other.mention == mention;

  @override
  int get hashCode => Object.hash(text, style, link, mention);
}

final _bareUrl = RegExp(r'''https?://[^\s<>\[\]"'`]+''');
final _linkable = RegExp('(?:${_bareUrl.pattern})|${mentionMarkPattern.pattern}');

/// http(s) and mailto only: anything else in agent output is not ours to open.
Uri? _linkTarget(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return null;
  return switch (uri.scheme) {
    'http' || 'https' when uri.host.isNotEmpty => uri,
    'mailto' when uri.path.isNotEmpty => uri,
    _ => null,
  };
}

/// Sentence punctuation after a bare URL is not part of it, nor a `)` it never opened.
String _trimUrl(String url) {
  var end = url.length;
  while (end > 0) {
    final last = url[end - 1];
    if ('.,;:!?*_'.contains(last)) {
      end -= 1;
    } else if (last == ')' &&
        '('.allMatches(url.substring(0, end)).length < ')'.allMatches(url.substring(0, end)).length) {
      end -= 1;
    } else {
      break;
    }
  }
  return url.substring(0, end);
}

/// Bare http(s) URLs and mention marks in plain text, as runs; everything else stays as written.
List<InlineRun> linkRuns(String text, {TextStyle? style}) {
  final runs = <InlineRun>[];
  var index = 0;
  for (final match in _linkable.allMatches(text)) {
    if (match.start < index) continue;
    final pane = match.group(1);
    if (pane != null) {
      if (match.start > index) runs.add(InlineRun(text.substring(index, match.start), style: style));
      runs.add(InlineRun('@${match.group(2)}', style: style, mention: pane));
      index = match.end;
      continue;
    }
    final url = _trimUrl(match.group(0)!);
    final target = _linkTarget(url);
    if (target == null) continue;
    if (match.start > index) runs.add(InlineRun(text.substring(index, match.start), style: style));
    runs.add(InlineRun(url, style: style, link: target));
    index = match.start + url.length;
  }
  if (index < text.length) runs.add(InlineRun(text.substring(index), style: style));
  return runs;
}

/// Inline `code`, **bold**, `[links](url)`, `<autolinks>` and bare URLs; nothing
/// else is kept from the harness's markdown.
List<InlineRun> parseInline(String text, {required TextStyle style}) {
  final code = style.copyWith(
    fontFamily: AtFonts.mono,
    fontSize: style.fontSize! * 0.82,
    height: 1.4,
    backgroundColor: AtColors.tile,
  );
  final bold = style.copyWith(fontWeight: FontWeight.w500);
  final runs = <InlineRun>[];
  var index = 0;
  for (final match in _inlineMarks.allMatches(text)) {
    if (match.start > index) runs.addAll(linkRuns(text.substring(index, match.start)));
    final codeText = match.group(1);
    final boldText = match.group(2);
    final label = match.group(3);
    final auto = match.group(5);
    if (codeText != null) {
      runs.add(InlineRun(codeText, style: code, link: _linkTarget(codeText)));
    } else if (boldText != null) {
      runs.addAll(linkRuns(boldText, style: bold));
    } else if (label != null) {
      final target = _linkTarget(match.group(4)!);
      runs.add(InlineRun(label, link: target));
    } else if (auto != null) {
      runs.add(InlineRun(auto, link: _linkTarget(auto)));
    }
    index = match.end;
  }
  if (index < text.length) runs.addAll(linkRuns(text.substring(index)));
  return runs;
}

/// What a tapped link does. Above the app it is the phone's browser; tests put
/// their own above the screen.
class LinkOpener extends InheritedWidget {
  const LinkOpener({required this.open, required super.child, super.key});

  final void Function(Uri) open;

  static void openIn(BuildContext context, Uri uri) {
    final opener = context.getInheritedWidgetOfExactType<LinkOpener>();
    if (opener != null) {
      opener.open(uri);
    } else {
      unawaited(launchUrl(uri, mode: LaunchMode.externalApplication).catchError((_) => false));
    }
  }

  @override
  bool updateShouldNotify(LinkOpener oldWidget) => open != oldWidget.open;
}

/// What a tap on an `@name` does (decision BW): a goal opens that agent. Where
/// nothing is above the text, as in zen, a mention is plain text.
class MentionOpener extends InheritedWidget {
  const MentionOpener({required this.open, required super.child, super.key});

  final void Function(String pane) open;

  static MentionOpener? maybeOf(BuildContext context) => context.getInheritedWidgetOfExactType<MentionOpener>();

  @override
  bool updateShouldNotify(MentionOpener oldWidget) => open != oldWidget.open;
}

/// How far past a mention's line a tap still counts, so the area is 44px tall
/// and a little wider than the words.
const _mentionReach = EdgeInsets.symmetric(horizontal: 4, vertical: 10);

/// Runs of text where links are underlined and open on a tap. Recognizers live
/// as long as the runs do, so a rebuild between finger down and up keeps the tap.
class InlineText extends StatefulWidget {
  const InlineText({required this.runs, required this.style, super.key});

  final List<InlineRun> runs;
  final TextStyle style;

  @override
  State<InlineText> createState() => _InlineTextState();
}

class _InlineTextState extends State<InlineText> {
  final _taps = <int, TapGestureRecognizer>{};
  final _paragraph = GlobalKey();
  int? _pressed;
  ({Offset at, Duration time})? _down;
  bool _mentions = false;

  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void didUpdateWidget(InlineText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.runs, widget.runs)) {
      _drop();
      _arm();
    }
  }

  @override
  void dispose() {
    _drop();
    super.dispose();
  }

  void _arm() {
    _mentions = MentionOpener.maybeOf(context) != null;
    for (var i = 0; i < widget.runs.length; i++) {
      final run = widget.runs[i];
      final link = run.link;
      if (link != null) {
        _taps[i] = TapGestureRecognizer()..onTap = () => LinkOpener.openIn(context, link);
      } else if (_mentions && run.mention != null) {
        _taps[i] = TapGestureRecognizer()
          ..onTapDown = ((_) => _press(i))
          ..onTapUp = ((_) => _press(null))
          ..onTapCancel = (() => _press(null))
          ..onTap = () => _open(i);
      }
    }
  }

  void _drop() {
    for (final tap in _taps.values) {
      tap.dispose();
    }
    _taps.clear();
  }

  void _press(int? run) {
    if (mounted && _pressed != run) setState(() => _pressed = run);
  }

  void _open(int run) {
    final pane = widget.runs[run].mention;
    if (pane != null) MentionOpener.maybeOf(context)?.open(pane);
  }

  /// The mention whose reach holds [at] (in the paragraph's own coordinates)
  /// without its words doing so: the words open it themselves.
  int? _mentionReachedAt(Offset at) {
    final paragraph = _paragraph.currentContext?.findRenderObject();
    if (paragraph is! RenderParagraph) return null;
    var start = 0;
    int? reached;
    for (var i = 0; i < widget.runs.length; i++) {
      final run = widget.runs[i];
      final end = start + run.text.length;
      if (run.mention != null) {
        for (final box in paragraph.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end))) {
          final words = box.toRect();
          if (words.contains(at)) return null;
          if (_mentionReach.inflateRect(words).contains(at)) reached ??= i;
        }
      }
      start = end;
    }
    return reached;
  }

  TextStyle? _styleOf(int i) {
    final run = widget.runs[i];
    if (run.link != null) {
      return (run.style ?? const TextStyle()).copyWith(
        decoration: TextDecoration.underline,
        decorationColor: (run.style ?? widget.style).color,
      );
    }
    if (run.mention == null || !_mentions) return run.style;
    final color = (run.style ?? widget.style).color;
    return (run.style ?? const TextStyle()).copyWith(
      decoration: TextDecoration.underline,
      decorationColor: color,
      decorationThickness: 1,
      backgroundColor: _pressed != i ? null : (color == AtColors.paper ? AtColors.inkSoft : AtColors.line),
    );
  }

  @override
  Widget build(BuildContext context) {
    final text = Text.rich(
      key: _mentions ? _paragraph : null,
      TextSpan(
        style: widget.style,
        children: [
          for (var i = 0; i < widget.runs.length; i++)
            TextSpan(
              text: widget.runs[i].text,
              style: _styleOf(i),
              recognizer: _taps[i],
              semanticsLabel: _mentions && widget.runs[i].mention != null
                  ? 'Open ${widget.runs[i].text.substring(1)}'
                  : null,
            ),
        ],
      ),
    );
    if (!_mentions) return text;
    // A pointer listener, not a tap recognizer: one in the arena would take
    // taps meant for a row around the text (your block's retry, a task line).
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        _down = (at: event.localPosition, time: event.timeStamp);
        _press(_mentionReachedAt(event.localPosition));
      },
      onPointerUp: (event) {
        final down = _down;
        _down = null;
        final held = _pressed;
        _press(null);
        if (down == null || held == null) return;
        final still = (event.localPosition - down.at).distance <= kTouchSlop;
        if (still && event.timeStamp - down.time < kLongPressTimeout) _open(held);
      },
      onPointerCancel: (_) {
        _down = null;
        _press(null);
      },
      child: text,
    );
  }
}
