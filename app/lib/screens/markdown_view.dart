/// Agent output, formatted rather than flattened: headings, lists, inline code,
/// tables and code tiles that scroll inside themselves. Small on purpose — the
/// adapter sends markdown, the app draws the parts the design names.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart';

import '../design/style.dart';
import '../design/tokens.dart';

sealed class _Block {
  const _Block();
}

final class _Heading extends _Block {
  const _Heading(this.text);

  final String text;
}

final class _Paragraph extends _Block {
  const _Paragraph(this.text);

  final String text;
}

final class _Bullets extends _Block {
  const _Bullets(this.items, {required this.ordered});

  final List<String> items;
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
  final List<List<String>> rows;
}

List<_Block> _parse(String source) {
  final blocks = <_Block>[];
  final lines = source.split('\n');
  var i = 0;
  final paragraph = <String>[];

  void flush() {
    if (paragraph.isEmpty) return;
    blocks.add(_Paragraph(paragraph.join(' ').trim()));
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
    final heading = RegExp(r'^#{1,6}\s+(.*)$').firstMatch(line.trim());
    if (heading != null) {
      flush();
      blocks.add(_Heading(heading.group(1)!.trim()));
      i += 1;
      continue;
    }
    final bullet = RegExp(r'^\s*[-*]\s+(.*)$').firstMatch(line);
    if (bullet != null) {
      flush();
      final items = <String>[];
      while (i < lines.length) {
        final m = RegExp(r'^\s*[-*]\s+(.*)$').firstMatch(lines[i]);
        if (m == null) break;
        items.add(m.group(1)!.trim());
        i += 1;
      }
      blocks.add(_Bullets(items, ordered: false));
      continue;
    }
    final numbered = RegExp(r'^\s*\d+[.)]\s+(.*)$').firstMatch(line);
    if (numbered != null) {
      flush();
      final items = <String>[];
      while (i < lines.length) {
        final m = RegExp(r'^\s*\d+[.)]\s+(.*)$').firstMatch(lines[i]);
        if (m == null) break;
        items.add(m.group(1)!.trim());
        i += 1;
      }
      blocks.add(_Bullets(items, ordered: true));
      continue;
    }
    if (line.trimLeft().startsWith('|') && i + 1 < lines.length && lines[i + 1].contains('---')) {
      flush();
      List<String> cells(String row) => row
          .trim()
          .replaceAll(RegExp(r'^\|'), '')
          .replaceAll(RegExp(r'\|$'), '')
          .split('|')
          .map((c) => c.trim())
          .toList();
      final head = cells(line);
      i += 2;
      final rows = <List<String>>[];
      while (i < lines.length && lines[i].trimLeft().startsWith('|')) {
        rows.add(cells(lines[i]));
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
String _shown(String text) => parseInline(text, style: AtText.body).map((r) => r.text).join();

/// Rough line count of a piece of markdown at [width], for the 12-line fold.
int estimateMarkdownLines(String source, double width) {
  final painter = TextPainter(textDirection: TextDirection.ltr);
  var count = 0;
  for (final block in _parse(source)) {
    switch (block) {
      case _Heading(:final text):
        painter.text = TextSpan(text: _shown(text), style: AtText.body.copyWith(fontWeight: FontWeight.w500));
        painter.layout(maxWidth: width);
        count += painter.computeLineMetrics().length;
      case _Paragraph(:final text):
        painter.text = TextSpan(text: _shown(text), style: AtText.body);
        painter.layout(maxWidth: width);
        count += painter.computeLineMetrics().length;
      case _Bullets(:final items):
        for (final item in items) {
          painter.text = TextSpan(text: _shown(item), style: AtText.body);
          painter.layout(maxWidth: width - 28);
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
    final blocks = _parse(source);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < blocks.length; i++)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : AtSpace.space2 + 2),
            child: _block(blocks[i]),
          ),
      ],
    );
  }

  Widget _block(_Block block) => switch (block) {
        _Heading(:final text) => _inline(
            text,
            style: AtText.body.copyWith(
              fontSize: 17,
              fontWeight: FontWeight.w500,
              letterSpacing: -0.17,
              height: 1.35,
            ),
          ),
        _Paragraph(:final text) => _inline(text, style: AtText.body),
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
                        width: 28,
                        child: Text(
                          ordered ? '${i + 1}.' : '–',
                          style: AtText.mono.copyWith(color: AtColors.mu, height: 1.55),
                        ),
                      ),
                      Expanded(child: _inline(items[i], style: AtText.body)),
                    ],
                  ),
                ),
            ],
          ),
        _Code(:final lines, :final language) => _CodeTileBody(text: lines, label: language),
        _Table(:final head, :final rows) => SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [for (final h in head) _cell(h, header: true)]),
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

  Widget _cell(String text, {bool header = false}) => Container(
        width: 120,
        padding: const EdgeInsets.fromLTRB(0, 8, 12, 8),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: header ? AtColors.ink : AtColors.line)),
        ),
        child: header
            ? Text(
                text.toUpperCase(),
                style: AtText.label.copyWith(letterSpacing: AtType.trackingCaps * 10.5),
              )
            : _inline(text, style: AtText.small),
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
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
              child: Text(text, style: AtText.mono.copyWith(height: 1.6)),
            ),
          ],
        ),
      );
}

Widget _inline(String text, {required TextStyle style}) =>
    InlineText(runs: parseInline(text, style: style), style: style);

/// A piece of a line: its text, a style over the paragraph's, and where it links.
@immutable
final class InlineRun {
  const InlineRun(this.text, {this.style, this.link});

  final String text;
  final TextStyle? style;
  final Uri? link;

  @override
  bool operator ==(Object other) =>
      other is InlineRun && other.text == text && other.style == style && other.link == link;

  @override
  int get hashCode => Object.hash(text, style, link);
}

final _bareUrl = RegExp(r'''https?://[^\s<>\[\]"'`]+''');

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

/// Bare http(s) URLs in plain text, as runs; everything else stays as written.
List<InlineRun> linkRuns(String text, {TextStyle? style}) {
  final runs = <InlineRun>[];
  var index = 0;
  for (final match in _bareUrl.allMatches(text)) {
    if (match.start < index) continue;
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
  final pattern = RegExp(r'`([^`]+)`|\*\*([^*]+)\*\*|\[([^\]]+)\]\(([^)\s]+)\)|<((?:https?://|mailto:)[^>\s]+)>');
  var index = 0;
  for (final match in pattern.allMatches(text)) {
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
    for (var i = 0; i < widget.runs.length; i++) {
      final link = widget.runs[i].link;
      if (link == null) continue;
      _taps[i] = TapGestureRecognizer()..onTap = () => LinkOpener.openIn(context, link);
    }
  }

  void _drop() {
    for (final tap in _taps.values) {
      tap.dispose();
    }
    _taps.clear();
  }

  @override
  Widget build(BuildContext context) => Text.rich(
        TextSpan(
          style: widget.style,
          children: [
            for (var i = 0; i < widget.runs.length; i++)
              TextSpan(
                text: widget.runs[i].text,
                style: widget.runs[i].link == null
                    ? widget.runs[i].style
                    : (widget.runs[i].style ?? const TextStyle()).copyWith(
                        decoration: TextDecoration.underline,
                        decorationColor: (widget.runs[i].style ?? widget.style).color,
                      ),
                recognizer: _taps[i],
              ),
          ],
        ),
      );
}
