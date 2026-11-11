/// Agent output, formatted rather than flattened: headings, lists, inline code,
/// tables and code tiles that scroll inside themselves. Small on purpose — the
/// adapter sends markdown, the app draws the parts the design names.
library;

import 'package:flutter/widgets.dart';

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

/// Rough line count of a piece of markdown at [width], for the 12-line fold.
int estimateMarkdownLines(String source, double width) {
  final painter = TextPainter(textDirection: TextDirection.ltr);
  var count = 0;
  for (final block in _parse(source)) {
    switch (block) {
      case _Heading(:final text):
        painter.text = TextSpan(text: text, style: AtText.body.copyWith(fontWeight: FontWeight.w500));
        painter.layout(maxWidth: width);
        count += painter.computeLineMetrics().length;
      case _Paragraph(:final text):
        painter.text = TextSpan(text: text, style: AtText.body);
        painter.layout(maxWidth: width);
        count += painter.computeLineMetrics().length;
      case _Bullets(:final items):
        for (final item in items) {
          painter.text = TextSpan(text: item, style: AtText.body);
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

/// Inline `code` and **bold**; nothing else is kept from the harness's markdown.
Widget _inline(String text, {TextStyle? style}) {
  final base = style ?? AtText.body;
  final spans = <InlineSpan>[];
  final pattern = RegExp(r'`([^`]+)`|\*\*([^*]+)\*\*');
  var index = 0;
  for (final match in pattern.allMatches(text)) {
    if (match.start > index) spans.add(TextSpan(text: text.substring(index, match.start)));
    final code = match.group(1);
    if (code != null) {
      spans.add(
        TextSpan(
          text: code,
          style: base.copyWith(
            fontFamily: AtFonts.mono,
            fontSize: base.fontSize! * 0.82,
            height: 1.4,
            backgroundColor: AtColors.tile,
          ),
        ),
      );
    } else {
      spans.add(TextSpan(
        text: match.group(2),
        style: base.copyWith(fontWeight: FontWeight.w500),
      ));
    }
    index = match.end;
  }
  if (index < text.length) spans.add(TextSpan(text: text.substring(index)));
  return Text.rich(TextSpan(style: base, children: spans));
}
