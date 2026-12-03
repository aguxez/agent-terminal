/// What zen's box and a goal's box share for carrying things (decisions AB,
/// AY): the attached strip, the tray a left swipe slides out, the + menu and the
/// two pickers, and the mic. Both build from this, so a change here reaches each
/// (decision BI). A typed canvas note picks through the same menu and pickers.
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

typedef MediaPicker = Future<List<Attachment>?> Function(BuildContext context, List<Attachment> attached);
typedef FilePicker = Future<List<PickedFile>?> Function();

/// What a pick leaves something carrying, and why it left a file out.
typedef Picks = ({List<Attachment> attached, String? note});

/// Media or Files; null when the menu was closed.
Future<AttachChoice?> chooseAttach(BuildContext context) async {
  // A Mac has no camera plugin, and asking for its photo library without a
  // usage string gets the app killed, so only Files is left: open it directly.
  if (defaultTargetPlatform == TargetPlatform.macOS) return AttachChoice.files;
  final choice = await showAttachMenu(context);
  if (choice == null || !context.mounted) return null;
  // The pop resolves as the menu starts leaving; the next sheet waits for it to go.
  if (!MediaQuery.disableAnimationsOf(context)) await Future<void>.delayed(AtMotion.tExit);
  return choice;
}

/// The media sheet's picks take the place of [held]'s photos and videos, ahead
/// of its files and drawings, which the sheet never showed.
List<Attachment> withMedia(List<Attachment> held, List<Attachment> picked) =>
    [...picked, ...held.where((a) => a.file != null || a.drawn)];

/// Files that fit join after what [held] has.
List<Attachment> withFiles(List<Attachment> held, List<Attachment> picked) {
  final ids = {for (final a in held) a.id};
  return [...held, ...picked.where((a) => ids.add(a.id))];
}

String? _tooBigLine(PickedFile? big) => big == null ? null : tooBigNote(big);

/// The + menu and its pickers, for what has no box to hold the keyboard: null
/// when nothing was picked.
Future<Picks?> pickCarried(
  BuildContext context,
  List<Attachment> held, {
  required MediaPicker media,
  required FilePicker files,
}) async {
  final choice = await chooseAttach(context);
  if (choice == null || !context.mounted) return null;
  if (choice == AttachChoice.media) {
    final picked = await media(context, held);
    return picked == null || picked.isEmpty ? null : (attached: withMedia(held, picked), note: null);
  }
  try {
    final picked = await files();
    if (picked == null || picked.isEmpty) return null;
    final pick = await attachFiles(picked);
    return (attached: withFiles(held, pick.attached), note: _tooBigLine(pick.tooBig));
  } on Object catch (error) {
    debugPrint('file pick failed: $error');
    return (attached: held, note: unreadNote);
  }
}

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
    // The keyboard comes back after a pick only if it was up before it.
    final refocus = boxFocus.hasFocus;
    final choice = await chooseAttach(context);
    if (!mounted || choice == null) return;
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
        attached = withMedia(attached, picked);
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
      setState(() => fileNote = unreadNote);
      _giveBackBox(refocus);
      return;
    }
    if (!mounted) return;
    setAttach(false);
    setState(() {
      attached = withFiles(attached, pick.attached);
      fileNote = _tooBigLine(pick.tooBig);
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
      setState(() => fileNote = unreadNote);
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
      fileNote = _tooBigLine(pick.tooBig);
    });
  }

  void unattach(Attachment item) {
    setState(() {
      attached = [for (final a in attached) if (a.id != item.id) a];
      fileNote = null;
    });
  }
}
