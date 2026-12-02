/// What zen's box and a goal's or a workspace's box share for carrying things
/// (decisions AB, AY): the attached strip, the tray a left swipe slides out, the
/// + menu and the two pickers, and the mic. All of them build from this, so a
/// change here reaches each (decision BI).
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';
import '../state/attach_files.dart';
import '../state/media.dart';
import '../state/paste_media.dart';
import 'attach_menu.dart';
import 'composer.dart';
import 'conversation.dart' show boxSwipe;
import 'media_sheet.dart';

/// The media sheet a box opens unless a test picks for it.
Future<List<Attachment>?> sheetMedia(BuildContext context, List<Attachment> attached) =>
    openMediaSheet(context, attached: attached);

mixin BoxAttach<T extends StatefulWidget> on State<T>, TickerProvider {
  late final _attach = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tExit,
  );

  /// The tray's slide, for [ComposerRow.tray].
  late final attachCurve = CurvedAnimation(
    parent: _attach,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  bool attachOpen = false;
  Offset? swipeFrom;

  /// Photos, videos and files riding in the box until the next Enter. Files
  /// come after the media.
  List<Attachment> attached = const [];

  /// The first file a pick left out for being over [fileMax]; the ink note
  /// above the box says so until the strip changes or the message is sent.
  String? fileNote;

  Dictation get dictation;
  FocusNode get boxFocus;
  Future<List<Attachment>?> pickMedia(BuildContext context, List<Attachment> attached);
  Future<List<PickedFile>?> pickFiles();

  /// False while the box has nowhere to send what it would carry.
  bool get canAttach => true;

  @override
  void dispose() {
    attachCurve.dispose();
    _attach.dispose();
    super.dispose();
  }

  void setAttach(bool open) {
    if (open == attachOpen) return;
    setState(() => attachOpen = open);
    if (MediaQuery.disableAnimationsOf(context)) {
      _attach.value = open ? 1 : 0;
    } else if (open) {
      _attach.forward();
    } else {
      _attach.reverse();
    }
  }

  /// A left swipe on the box slides the tray out, a right one folds it back;
  /// on the listening row a right swipe cancels, like closing the tray.
  void swipeEnd(PointerUpEvent event) {
    final from = swipeFrom;
    swipeFrom = null;
    if (from == null) return;
    final d = event.position - from;
    if (d.dx.abs() < boxSwipe || d.dx.abs() <= d.dy.abs()) return;
    if (dictation.phase == DictationPhase.listening) {
      if (d.dx > 0) unawaited(dictation.cancel());
      return;
    }
    if (!dictation.idle) return;
    setAttach(d.dx < 0);
  }

  /// The mic: opens dictation, or says why it can't. The tray folds away
  /// either way, so the row — or the note — has the box to itself.
  Future<void> startVoice() async {
    if (!dictation.idle) return;
    await dictation.start();
    if (dictation.voicing || dictation.note != null) setAttach(false);
  }

  /// The + in the box and in the tray: a short menu, Media or Files.
  Future<void> openAttach() async {
    if (!canAttach) return;
    // A Mac has no camera plugin, and asking for its photo library without a
    // usage string gets the app killed, so only Files is left: open it directly.
    // The keyboard comes back after a pick only if it was up before it.
    final refocus = boxFocus.hasFocus;
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      await _openFiles(refocus: refocus);
      return;
    }
    final choice = await showAttachMenu(context);
    if (!mounted || choice == null) return;
    // The pop resolves as the menu starts leaving; the next sheet waits for it to go.
    if (!MediaQuery.disableAnimationsOf(context)) await Future<void>.delayed(AtMotion.tExit);
    if (!mounted) return;
    if (choice == AttachChoice.media) {
      await _openMedia(refocus: refocus);
    } else {
      await _openFiles(refocus: refocus);
    }
  }

  /// The sheet only picks; what it attached waits in the box for Enter.
  Future<void> _openMedia({required bool refocus}) async {
    boxFocus.unfocus();
    final picked = await pickMedia(context, attached);
    if (!mounted) return;
    setAttach(false);
    if (picked != null && picked.isNotEmpty) {
      setState(() {
        attached = [...picked, ...attached.where((a) => a.file != null)];
        fileNote = null;
      });
    }
    _giveBackBox(refocus);
  }

  /// Android's picker, multi-select. Files that fit join the box after the
  /// media; the first one over 25 MB stays out and the ink note says why.
  Future<void> _openFiles({required bool refocus}) async {
    boxFocus.unfocus();
    final FilePick pick;
    try {
      final picked = await pickFiles();
      if (picked == null || picked.isEmpty) {
        if (mounted) _giveBackBox(refocus);
        return;
      }
      pick = await attachFiles(picked);
    } on Object catch (error) {
      debugPrint('file pick failed: $error');
      if (!mounted) return;
      setState(() => fileNote = '// that file could not be read · try again');
      _giveBackBox(refocus);
      return;
    }
    if (!mounted) return;
    setAttach(false);
    final held = {for (final a in attached) a.id};
    setState(() {
      attached = [...attached, ...pick.attached.where((a) => held.add(a.id))];
      fileNote = _tooBigNote(pick.tooBig);
    });
    _giveBackBox(refocus);
  }

  void _giveBackBox(bool refocus) {
    if (refocus) boxFocus.requestFocus();
  }

  /// What the keyboard pasted into the box joins it as a pick would: photos
  /// and videos before the files, files after, the same 25 MB note.
  Future<void> insertContent(KeyboardInsertedContent content) async {
    if (!canAttach) return;
    final bytes = content.data;
    if (bytes == null || bytes.isEmpty) {
      setState(() => fileNote = '// that file could not be read · try again');
      return;
    }
    final pick = await pastedAttachment(content.mimeType, bytes);
    if (!mounted) return;
    final held = {for (final a in attached) a.id};
    final fresh = [...pick.attached.where((a) => held.add(a.id))];
    setState(() {
      attached = [
        ...attached.where((a) => a.file == null),
        ...fresh.where((a) => a.file == null),
        ...attached.where((a) => a.file != null),
        ...fresh.where((a) => a.file != null),
      ];
      fileNote = _tooBigNote(pick.tooBig);
    });
  }

  String? _tooBigNote(PickedFile? big) => switch (big) {
        final big? => '// ${big.name} is ${fileSize(big.size).replaceAll(' ', '\u00a0')} · limit '
            '${fileMax ~/ 1000000}\u00a0MB',
        null => null,
      };

  void unattach(Attachment item) {
    setState(() {
      attached = [for (final a in attached) if (a.id != item.id) a];
      fileNote = null;
    });
  }
}
