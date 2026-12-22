/// Zen's message box, shared: the box, the tray beside Enter, the dictation
/// row, the attachments above it. The terminal's composer and a goal's are
/// this one widget set (decision BG), so a change to the box lands in both.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show TargetPlatform, ValueListenable, defaultTargetPlatform;
import 'package:flutter/rendering.dart' show ClipRectLayer, RenderProxyBox;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/focus_ring.dart';
import '../design/glass.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/clipboard_image.dart';
import '../state/media.dart';
import '../state/paste_media.dart';
import '../voice/voice_input.dart';
import 'media_tiles.dart';

/// Where the box is in dictation (decision AF). [leaving] follows ✕,
/// [finishing] follows ✓ while the row folds back; [transcribing] is the
/// composer again, waiting for the words.
enum DictationPhase { idle, listening, leaving, finishing, transcribing }

/// The one line above the box when the mic couldn't be used.
enum VoiceNote { noModel, micBlocked, failed }

const _transcribeAtMost = Duration(minutes: 2);

const _waveBars = 40;
const _waveTick = Duration(milliseconds: 70);
const _waveRest = 0.04;
final _quietWave = List<double>.filled(_waveBars, _waveRest, growable: false);

/// A still shape that reads as speech, for reduced motion.
final _stillWave = List<double>.generate(_waveBars, (k) {
  final s = k * 0.09 + 2;
  final syllable = (math.sin(s * 7.3 + math.sin(s * 1.9) * 2)).abs();
  return math.max(_waveRest, 0.14 + syllable * 0.6);
}, growable: false);

/// Dictation in the message box: the mic is recorded on the phone and
/// transcribed there (decision AF); the words go back into the box and never
/// send themselves.
///
/// One instance drives the composer row: the phase, the listening clock and
/// wave, the words landing, and the one line that says why the mic could not
/// be used.
final class Dictation extends ChangeNotifier {
  Dictation({
    required TickerProvider vsync,
    required this.voice,
    required this.controller,
    required this.reduceMotion,
    this.boxFocus,
    this.canListen,
    this.onStart,
  }) {
    _listen = AnimationController(
      vsync: vsync,
      duration: AtMotion.tEnter,
      reverseDuration: AtMotion.tExit,
    );
    _listenCurve = CurvedAnimation(
      parent: _listen,
      curve: AtMotion.easeOut,
      reverseCurve: AtMotion.reverseEaseOut,
    );
    _landed = AnimationController(vsync: vsync, duration: AtMotion.tFade, value: 1);
    _landedCurve = CurvedAnimation(
      parent: _landed,
      curve: AtMotion.easeOut,
      reverseCurve: AtMotion.reverseEaseOut,
    );
    focusNode.onKeyEvent = _onKey;
  }

  /// The mic, or null when the phone cannot dictate.
  final VoiceInput? Function() voice;

  /// Where the transcribed words land.
  final TextEditingController controller;

  /// The box's focus, taken back once dictation is done with the row if the
  /// box had it when the mic opened, so the keyboard returns only where it was.
  final FocusNode? boxFocus;

  /// Asked before the row animates: reduced motion holds a still wave.
  final bool Function() reduceMotion;

  /// Whether a message can go right now; false leaves the mic inert.
  final bool Function()? canListen;

  /// Called as listening starts, so the host can close its tray.
  final VoidCallback? onStart;

  late final AnimationController _listen;
  late final CurvedAnimation _listenCurve;
  late final AnimationController _landed;
  late final CurvedAnimation _landedCurve;

  /// The listening row's own focus, so Escape cancels without the box.
  final focusNode = FocusNode(debugLabel: 'dictation');

  final _seconds = ValueNotifier<int>(0);
  final _levels = ValueNotifier<List<double>>(_quietWave);

  DictationPhase _phase = DictationPhase.idle;
  VoiceNote? _note;
  String _draft = '';

  /// Whether the box had the keyboard as the mic opened; only then does it
  /// get it back, so dictation never opens a keyboard that was down.
  bool _boxHadFocus = false;
  bool _starting = false;
  bool _disposed = false;
  Timer? _clock;
  Timer? _tick;

  DictationPhase get phase => _phase;
  VoiceNote? get note => _note;

  /// The row's entrance, 0 to 1.
  Animation<double> get listen => _listenCurve;

  /// Transcribed words land muted and settle to ink, so they read as new.
  Animation<double> get landed => _landedCurve;
  ValueListenable<int> get seconds => _seconds;
  ValueListenable<List<double>> get levels => _levels;

  bool get idle => _phase == DictationPhase.idle;
  bool get voicing => switch (_phase) {
        DictationPhase.listening || DictationPhase.leaving || DictationPhase.finishing => true,
        DictationPhase.idle || DictationPhase.transcribing => false,
      };
  bool get waiting =>
      _phase == DictationPhase.finishing || _phase == DictationPhase.transcribing;

  /// What the empty box says while the mic has it.
  String get hint => switch (_phase) {
        DictationPhase.listening || DictationPhase.leaving => 'listening…',
        DictationPhase.finishing || DictationPhase.transcribing => 'transcribing…',
        DictationPhase.idle => '',
      };

  bool get _listening => _phase == DictationPhase.listening;

  Future<void> start() async {
    final voice = this.voice();
    if (voice == null) return;
    if (!idle || _starting || !(canListen?.call() ?? true)) return;
    _starting = true;
    VoiceRefusal? refusal;
    try {
      refusal = await voice.start();
    } on Object {
      refusal = VoiceRefusal.micBlocked;
    } finally {
      _starting = false;
    }
    if (_disposed) {
      if (refusal == null) unawaited(voice.cancel());
      return;
    }
    if (refusal != null || !idle || !(canListen?.call() ?? true)) {
      if (refusal == null) unawaited(voice.cancel());
      _note = switch (refusal) {
        VoiceRefusal.noModel => VoiceNote.noModel,
        VoiceRefusal.micBlocked => VoiceNote.micBlocked,
        null => _note,
      };
      notifyListeners();
      return;
    }
    final still = reduceMotion();
    _draft = controller.text;
    _boxHadFocus = boxFocus?.hasFocus ?? false;
    focusNode.unfocus();
    _seconds.value = 0;
    _phase = DictationPhase.listening;
    _note = null;
    onStart?.call();
    // Reduced motion: the wave holds a still shape and only the time moves.
    _levels.value = still ? _stillWave : _quietWave;
    _clock = Timer.periodic(const Duration(seconds: 1), (_) => _seconds.value++);
    if (!still) {
      _tick = Timer.periodic(_waveTick, (_) {
        _levels.value = [..._levels.value.skip(1), voice.level];
      });
    }
    focusNode.requestFocus();
    if (still) {
      _listen.value = 1;
    } else {
      unawaited(_listen.forward(from: 0));
    }
    notifyListeners();
  }

  /// ✕, Escape or a swipe: the draft is back as it was.
  Future<void> cancel() async {
    if (!_listening) return;
    _stopTimers();
    _phase = DictationPhase.leaving;
    notifyListeners();
    unawaited(voice()?.cancel());
    await _leave();
    if (_disposed) return;
    _phase = DictationPhase.idle;
    focusNode.unfocus();
    _giveBackBox();
    notifyListeners();
  }

  /// ✓: the boxes's text stays grey while it reads `transcribing…`, then the
  /// words join what was typed, ready to check.
  Future<void> finish() async {
    final voice = this.voice();
    if (voice == null || !_listening) return;
    _stopTimers();
    _phase = DictationPhase.finishing;
    notifyListeners();
    final words = voice.finish();
    await _leave();
    if (_disposed) return;
    _phase = DictationPhase.transcribing;
    notifyListeners();
    String said;
    try {
      // A model that never answers must not leave the box locked.
      said = await words.timeout(_transcribeAtMost);
    } on Object {
      said = '';
      if (!_disposed) {
        _note = VoiceNote.failed;
        notifyListeners();
      }
    }
    if (_disposed) return;
    final text = [_draft.trim(), said].where((part) => part.isNotEmpty).join(' ');
    _phase = DictationPhase.idle;
    if (said.isNotEmpty) {
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      if (reduceMotion()) {
        _landed.value = 1;
      } else {
        unawaited(_landed.forward(from: 0));
      }
    }
    _giveBackBox();
    notifyListeners();
  }

  void _giveBackBox() {
    if (_boxHadFocus) boxFocus?.requestFocus();
    _boxHadFocus = false;
  }

  /// The box can't take a message any more: stop the mic at once, keep the draft.
  void drop() {
    _stopTimers();
    unawaited(voice()?.cancel());
    _listen.value = 0;
    _phase = DictationPhase.idle;
    notifyListeners();
  }

  void clearNote() {
    if (_note == null) return;
    _note = null;
    notifyListeners();
  }

  void _stopTimers() {
    _clock?.cancel();
    _tick?.cancel();
    _clock = _tick = null;
  }

  /// Plays the entrance backwards, then hands the row back to the box.
  Future<void> _leave() async {
    if (reduceMotion()) {
      _listen.value = 0;
      return;
    }
    await _listen.reverse().orCancel.catchError((Object _) {});
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (_listening && event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
      unawaited(cancel());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _disposed = true;
    if (voicing) unawaited(voice()?.cancel());
    _stopTimers();
    focusNode.dispose();
    _levels.dispose();
    _seconds.dispose();
    _listenCurve.dispose();
    _listen.dispose();
    _landedCurve.dispose();
    _landed.dispose();
    super.dispose();
  }
}

/// Whether the soft keyboard just went away: it was up and now takes no room.
/// A hardware keyboard never takes room, so it never reads as going away.
bool keyboardWentAway({required double before, required double now}) => before > 0 && now <= 0;

/// Lets the box go when the keyboard is put away (Android's back or the
/// keyboard's own ✕) with the box still focused. A box left focused under a
/// hidden keyboard reopens it on its own: when a sheet closes, the app comes
/// back, or a route hands focus back. So the box holds focus only while the
/// keyboard is up, and only a tap brings it back (goal #3866).
class KeyboardFocusGuard extends StatefulWidget {
  const KeyboardFocusGuard({required this.focus, required this.child, super.key});

  final FocusNode focus;
  final Widget child;

  @override
  State<KeyboardFocusGuard> createState() => _KeyboardFocusGuardState();
}

class _KeyboardFocusGuardState extends State<KeyboardFocusGuard> with WidgetsBindingObserver {
  double _inset = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _inset = View.of(context).viewInsets.bottom;
  }

  @override
  void didChangeMetrics() {
    if (!mounted) return;
    final now = View.of(context).viewInsets.bottom;
    final before = _inset;
    _inset = now;
    if (widget.focus.hasFocus && keyboardWentAway(before: before, now: now)) widget.focus.unfocus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The composer row as the terminal and a goal draw it: the box, the tray
/// beside Enter, and — while listening — ✕, the time and the ✓ square.
///
/// [enter] is the screen's [EnterSlot]: zen gives it a stop, a goal does not.
/// [wrapper] is applied to the inner row, for
/// the gestures and focus a screen adds around it.
class ComposerRow extends StatelessWidget {
  const ComposerRow({
    required this.controller,
    required this.focus,
    required this.enter,
    this.dictation,
    this.tray,
    this.trayOpen = false,
    this.attach = true,
    this.mic = false,
    this.onAttach,
    this.onMic,
    this.onInsert,
    this.readClipboard = readClipboardImage,
    this.readOnly = false,
    this.textStyle,
    this.wrapper,
    this.hint = '',
    super.key,
  });

  final TextEditingController controller;
  final FocusNode focus;

  /// Enter's slot. On a phone the keyboard's Enter adds a line and only this
  /// sends. On a desktop Enter sends as this slot would (nothing while it
  /// can't) and Shift+Enter adds the line; a screen's own handler on [focus]
  /// (a list picking a row) takes the key first.
  final EnterSlot enter;
  final Dictation? dictation;

  /// The tray's entrance, when the box has one.
  final Animation<double>? tray;
  final bool trayOpen;

  /// What the tray holds; a null handler leaves its button inert, not gone.
  final bool attach;
  final bool mic;
  final VoidCallback? onAttach;
  final VoidCallback? onMic;

  /// What the keyboard pastes that is not text (a copied photo, a GIF); null
  /// and the box tells the keyboard it takes text only.
  final ValueChanged<KeyboardInsertedContent>? onInsert;

  /// Reads an image from the desktop clipboard on Cmd+V / Ctrl+V.
  final ClipboardImageReader readClipboard;

  /// The box takes no typing while this is set (a raw question, a secret).
  final bool readOnly;
  final TextStyle? textStyle;

  /// Wraps the whole row (the terminal's swipe that opens the switcher).
  final Widget Function(Widget row)? wrapper;

  /// What the empty box asks while it is not listening.
  final String hint;

  @override
  Widget build(BuildContext context) {
    final dictation = this.dictation;
    final idle = dictation?.idle ?? true;
    final row = KeyboardFocusGuard(
      focus: focus,
      child: AnimatedBuilder(
        // The tray moves itself; the words landing are drawn by this row.
        animation: Listenable.merge([?dictation, ?dictation?.landed]),
        builder: (context, _) => _row(context, dictation, idle),
      ),
    );
    return wrapper == null ? row : wrapper!(row);
  }

  bool get _isDesktop => switch (defaultTargetPlatform) {
        TargetPlatform.linux || TargetPlatform.macOS || TargetPlatform.windows => true,
        TargetPlatform.android || TargetPlatform.iOS || TargetPlatform.fuchsia => false,
      };

  bool _isPasteShortcut(HardwareKeyboard keys) => switch (defaultTargetPlatform) {
        TargetPlatform.macOS =>
          keys.isMetaPressed && !keys.isControlPressed && !keys.isAltPressed && !keys.isShiftPressed,
        TargetPlatform.linux || TargetPlatform.windows =>
          keys.isControlPressed && !keys.isMetaPressed && !keys.isAltPressed && !keys.isShiftPressed,
        TargetPlatform.android || TargetPlatform.iOS || TargetPlatform.fuchsia => false,
      };

  KeyEventResult _onKey(KeyEvent event, bool idle) {
    if (!_isDesktop || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final keys = HardwareKeyboard.instance;
    if (key == LogicalKeyboardKey.keyV &&
        _isPasteShortcut(keys) &&
        onInsert != null &&
        !readOnly &&
        idle) {
      if (event is KeyDownEvent) unawaited(_paste(onInsert!));
      return KeyEventResult.handled;
    }
    if ((key != LogicalKeyboardKey.enter && key != LogicalKeyboardKey.numpadEnter) ||
        keys.isControlPressed ||
        keys.isMetaPressed ||
        keys.isAltPressed ||
        !controller.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    if (keys.isShiftPressed) {
      _newline();
    } else if (event is KeyDownEvent) {
      enter.onSend?.call();
    }
    return KeyEventResult.handled;
  }

  Future<void> _paste(ValueChanged<KeyboardInsertedContent> insert) async {
    final img = await readClipboard();
    if (focus.context == null) return;
    if (img != null) {
      insert(KeyboardInsertedContent(mimeType: img.mimeType, uri: '', data: img.bytes));
      return;
    }
    final field = focus.context?.findAncestorStateOfType<EditableTextState>();
    if (field == null || !field.mounted || field.widget.readOnly) return;
    await field.pasteText(SelectionChangedCause.keyboard);
  }

  void _newline() {
    final field = focus.context?.findAncestorStateOfType<EditableTextState>();
    if (field == null || field.widget.readOnly) return;
    final value = field.textEditingValue;
    final at = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    field.userUpdateTextEditingValue(
      TextEditingValue(
        text: value.text.replaceRange(at.start, at.end, '\n'),
        selection: TextSelection.collapsed(offset: at.start + 1),
      ),
      SelectionChangedCause.keyboard,
    );
  }

  Widget _row(BuildContext context, Dictation? dictation, bool idle) {
    final tray = this.tray;
    final voicing = dictation?.voicing ?? false;
    final base = textStyle ?? AtText.body;
    final landed = dictation?.landed.value ?? 1;
    final box = Container(
      constraints: const BoxConstraints(minHeight: 40, maxHeight: 120),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      // Above the field's own node, so a screen's handler there runs first.
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, event) => _onKey(event, idle),
        child: TextField(
          controller: controller,
          focusNode: focus,
          minLines: 1,
          maxLines: 4,
          readOnly: readOnly || !idle,
          keyboardType: TextInputType.multiline,
          textInputAction: TextInputAction.newline,
          textCapitalization: TextCapitalization.sentences,
          contentInsertionConfiguration: switch (onInsert) {
            final insert? => ContentInsertionConfiguration(onContentInserted: insert, allowedMimeTypes: pasteMimeTypes),
            null => null,
          },
          contextMenuBuilder: (_, state) => switch ((_isDesktop, onInsert, readOnly, idle)) {
            (true, final insert?, false, true) => AdaptiveTextSelectionToolbar.buttonItems(
                anchors: state.contextMenuAnchors,
                buttonItems: [
                  for (final item in state.contextMenuButtonItems)
                    if (item.type == ContextMenuButtonType.paste)
                      ContextMenuButtonItem(
                        type: item.type,
                        label: item.label,
                        onPressed: () {
                          ContextMenuController.removeAny();
                          unawaited(_paste(insert));
                        },
                      )
                    else
                      item,
                ],
              ),
            _ => AdaptiveTextSelectionToolbar.editableText(editableTextState: state),
          },
          style: base.copyWith(color: Color.lerp(AtColors.mu, AtColors.ink, landed)),
          cursorColor: AtColors.ink,
          cursorWidth: 1.5,
          cursorRadius: Radius.zero,
          decoration: InputDecoration.collapsed(
            hintText: switch (dictation?.hint) {
              final listening? when listening.isNotEmpty => listening,
              _ => hint,
            },
            hintStyle: base.copyWith(color: AtColors.mu),
          ),
        ),
      ),
    );
    return AtGlass(
      borderRadius: AtGlassRadii.chrome,
      strong: true,
      padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          // The listening row is the composer row with three parts opened up, so
          // the box never jumps. They have no width while the row is idle.
          ListenSlot(
            animation: dictation?.listen ?? const AlwaysStoppedAnimation(0),
            child: Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Semantics(
                button: true,
                label: 'Cancel dictation',
                onTap: dictation?.phase == DictationPhase.listening ? dictation!.cancel : null,
                excludeSemantics: true,
                child: Pressable(
                  onTap: dictation?.phase == DictationPhase.listening ? dictation!.cancel : null,
                  child: const SizedBox(
                    width: AtSizes.hit,
                    height: AtSizes.hit,
                    child: Center(child: Glyph(GlyphShape.close, size: 20)),
                  ),
                ),
              ),
            ),
          ),
          Expanded(
            // One shape whether listening or not, so the field is never rebuilt.
            child: Semantics(
              liveRegion: voicing ? true : null,
              label: dictation?.phase == DictationPhase.listening
                  ? 'Listening. What you already typed is kept.'
                  : null,
              child: Stack(
                children: [
                  box,
                  if (voicing && dictation != null)
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 0,
                      height: EdgeWave.height,
                      child: EdgeWave(levels: dictation.levels, reveal: dictation.listen),
                    ),
                ],
              ),
            ),
          ),
          if (tray != null)
            AttachTray(
              animation: tray,
              open: trayOpen,
              attach: attach,
              mic: mic,
              onAttach: onAttach,
              onMic: onMic,
            ),
          const SizedBox(width: AtSpace.space2),
          ListenSlot(
            animation: dictation?.listen ?? const AlwaysStoppedAnimation(0),
            child: Container(
              height: AtSizes.hit,
              constraints: const BoxConstraints(minWidth: 32),
              margin: const EdgeInsets.only(right: 8),
              alignment: Alignment.centerRight,
              child: ExcludeSemantics(
                child: ValueListenableBuilder(
                  valueListenable: dictation?.seconds ?? ValueNotifier<int>(0),
                  builder: (context, seconds, _) => Text(
                    '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}',
                    style: AtText.mono.copyWith(
                      fontSize: 12,
                      color: AtColors.ink,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (voicing && dictation != null)
            DoneSquare(
              animation: dictation.listen,
              onTap: dictation.phase == DictationPhase.listening ? dictation.finish : null,
              child: enter,
            )
          else
            enter,
        ],
      ),
    );
  }
}

/// Enter's slot (decisions U, AO, BI): the ↵ fill sweeps in from the box side
/// when the box can send and draws back the same way when it can't. Where a
/// screen has a stop, it is the outlined ■ the fill sweeps over. The outline
/// under the fill changes at once, so a letter typed and deleted reverses
/// mid-way instead of jumping and no in-between colour shows.
class EnterSlot extends StatefulWidget {
  const EnterSlot({
    required this.onSend,
    this.stop = false,
    this.name = '',
    this.onStop,
    this.sendName,
    super.key,
  });

  /// What a screen reader calls ↵ where it sends something with a name of its
  /// own; without it the key reads as itself.
  final String? sendName;

  /// Stop shows in place of ↵ (zen, while the agent works and the box is empty).
  final bool stop;
  final String name;
  final VoidCallback? onStop;

  /// Null while ↵ can't send: the slot is the outline alone.
  final VoidCallback? onSend;

  @override
  State<EnterSlot> createState() => _EnterSlotState();
}

class _EnterSlotState extends State<EnterSlot> with SingleTickerProviderStateMixin {
  late final AnimationController _fill;

  /// The ■ stays in the outline while the fill sweeps in over a stop.
  bool _fromStop = false;

  /// What the fill sends while it draws back, after [EnterSlot.onSend] has gone null.
  VoidCallback? _drawnSend;

  bool get _filled => !widget.stop && widget.onSend != null;

  @override
  void initState() {
    super.initState();
    _drawnSend = widget.onSend;
    _fill = AnimationController(vsync: this, value: _filled ? 1 : 0)..addStatusListener(_settled);
  }

  void _settled(AnimationStatus status) {
    if (status.isCompleted && _fromStop) setState(() => _fromStop = false);
    if (status.isDismissed && _drawnSend != null && widget.onSend == null) setState(() => _drawnSend = null);
  }

  /// Reduced motion turned on mid-sweep lands it at once.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_fill.isAnimating && MediaQuery.disableAnimationsOf(context)) _fill.value = _filled ? 1 : 0;
  }

  @override
  void didUpdateWidget(EnterSlot old) {
    super.didUpdateWidget(old);
    _drawnSend = widget.onSend ?? _drawnSend;
    final was = !old.stop && old.onSend != null;
    if (widget.stop) {
      _fromStop = false;
    } else if (old.stop) {
      _fromStop = true;
    }
    if (was == _filled) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _fill.value = _filled ? 1 : 0;
      _fromStop = false;
    } else if (_filled) {
      _fill.animateTo(1, duration: AtMotion.tFade, curve: AtMotion.easeOut);
    } else {
      _fill.animateBack(0, duration: AtMotion.tExit, curve: AtMotion.easeOut);
    }
  }

  @override
  void dispose() {
    _fill.dispose();
    super.dispose();
  }

  Widget _named(Widget key) {
    final name = widget.sendName;
    if (name == null) return key;
    return Semantics(
      container: true,
      button: true,
      enabled: widget.onSend != null,
      label: name,
      onTap: widget.onSend,
      child: key,
    );
  }

  @override
  Widget build(BuildContext context) {
    final stop = widget.stop;
    final send = widget.onSend;
    final ring = stop ? AtColors.ink : send == null ? AtColors.line : AtColors.acc;
    final pill = BorderRadius.circular(AtGlassRadii.pill);
    final outline = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: pill,
        border: Border.all(color: ring, width: 1.5),
      ),
      child: Center(
        child: stop || _fromStop
            ? SizedBox.square(
                dimension: 12,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: AtColors.ink,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              )
            // Not a Text: the one ↵ the fill carries is the slot's label to readers and finders.
            : RichText(
                textScaler: MediaQuery.textScalerOf(context),
                text: TextSpan(text: '↵', style: AtText.small.copyWith(color: AtColors.mu)),
              ),
      ),
    );
    return SizedBox.square(
      dimension: AtSizes.hit,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (stop)
            Semantics(
              container: true,
              button: true,
              label: 'Stop ${widget.name}',
              onTap: widget.onStop,
              excludeSemantics: true,
              child: Pressable(onTap: widget.onStop, child: outline),
            )
          else
            ExcludeSemantics(child: outline),
          AnimatedBuilder(
            animation: _fill,
            builder: (context, fill) => stop && _fill.value == 0
                ? const SizedBox.shrink()
                : ClipRRect(
                    borderRadius: pill,
                    child: SweepClip(part: _fill.value, child: fill),
                  ),
            child: ExcludeFocus(excluding: stop || send == null, child: IgnorePointer(
              ignoring: stop || send == null,
              child: _named(
                ExcludeSemantics(
                  excluding: stop || widget.sendName != null,
                  child: AtButton(label: '↵', small: true, onPressed: send ?? _drawnSend),
                ),
              ),
            )),
          ),
        ],
      ),
    );
  }
}

/// Paints the left [part] (0 to 1) of its child. Unlike a [ClipRect] it
/// clips no taps, so ↵ takes one from the first frame of its sweep.
class SweepClip extends SingleChildRenderObjectWidget {
  const SweepClip({required this.part, required super.child, super.key});

  final double part;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderSweepClip(part);

  @override
  void updateRenderObject(BuildContext context, RenderSweepClip renderObject) => renderObject.part = part;
}

class RenderSweepClip extends RenderProxyBox {
  RenderSweepClip(this._part);

  double _part;

  set part(double value) {
    if (value == _part) return;
    _part = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & Size(size.width * _part.clamp(0, 1), size.height),
      super.paint,
      oldLayer: layer as ClipRectLayer?,
    );
  }
}

/// The tray beside Enter: the + (attach media or files), and the mic when voice
/// input is on. No width while closed, so the message box keeps the row.
class AttachTray extends StatelessWidget {
  const AttachTray({
    required this.animation,
    required this.open,
    required this.attach,
    required this.mic,
    required this.onAttach,
    required this.onMic,
    super.key,
  });

  final Animation<double> animation;
  final bool open;

  /// Whether the + is there; [onAttach] may still be null, which leaves it inert.
  final bool attach;

  /// Whether the mic is there, by the same rule.
  final bool mic;
  final VoidCallback? onAttach;
  final VoidCallback? onMic;

  @override
  Widget build(BuildContext context) {
    return ExcludeFocus(excluding: !open, child: ExcludeSemantics(
      excluding: !open,
      child: IgnorePointer(
        ignoring: !open,
        child: SizeTransition(
          sizeFactor: animation,
          axis: Axis.horizontal,
          alignment: AlignmentDirectional.centerStart,
          child: FadeTransition(
            opacity: animation,
            child: Padding(
              padding: const EdgeInsets.only(left: AtSpace.space2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (attach) _TrayButton(label: 'Attach media or files', shape: GlyphShape.plus, onTap: onAttach),
                  if (mic) _TrayButton(label: 'Dictate a message', shape: GlyphShape.mic, onTap: onMic),
                ],
              ),
            ),
          ),
        ),
      ),
    ));
  }
}

class _TrayButton extends StatelessWidget {
  const _TrayButton({required this.label, required this.shape, required this.onTap});

  final String label;
  final GlyphShape shape;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: Container(
            width: AtSizes.hit,
            height: AtSizes.hit,
            margin: const EdgeInsets.only(right: 4),
            decoration: BoxDecoration(
              color: AtGlassTokens.tonalWell(),
              borderRadius: BorderRadius.circular(AtGlassRadii.pill),
              border: Border.all(color: AtGlassTokens.border()),
            ),
            child: Center(child: Glyph(shape, size: 20)),
          ),
        ),
      );
}

/// A part of the listening row that opens from no width: its column widens
/// with the entrance and its content fades in a beat later.
class ListenSlot extends StatelessWidget {
  const ListenSlot({required this.animation, required this.child, super.key});

  final Animation<double> animation;
  final Widget child;

  static const _fade = Interval(0.23, 1);

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: animation,
        builder: (context, child) {
          final t = animation.value;
          if (t <= 0) return const SizedBox.shrink();
          return ClipRect(
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              widthFactor: t,
              child: Opacity(opacity: _fade.transform(t.clamp(0.0, 1.0)), child: child),
            ),
          );
        },
        child: child,
      );
}

/// The edge wave: short ink bars rising from the box's bottom edge, newest
/// on the right, drawing out from the centre of the edge as the row enters.
/// Each bar eases toward its sample over about 90 ms, so the 70 ms samples
/// read as motion rather than steps.
class EdgeWave extends StatefulWidget {
  const EdgeWave({required this.levels, required this.reveal, super.key});

  final ValueListenable<List<double>> levels;
  final Animation<double> reveal;

  static const height = 8.0;

  @override
  State<EdgeWave> createState() => _EdgeWaveState();
}

class _EdgeWaveState extends State<EdgeWave> with SingleTickerProviderStateMixin {
  late final _shown = ValueNotifier<List<double>>(List.of(widget.levels.value));
  late final _ticker = createTicker(_onTick);
  Duration _last = Duration.zero;

  static const _follow = 90.0;

  @override
  void initState() {
    super.initState();
    widget.levels.addListener(_wake);
  }

  @override
  void dispose() {
    widget.levels.removeListener(_wake);
    _ticker.dispose();
    _shown.dispose();
    super.dispose();
  }

  void _wake() {
    if (!_ticker.isActive) {
      _last = Duration.zero;
      unawaited(_ticker.start());
    }
  }

  void _onTick(Duration elapsed) {
    final dt = (elapsed - _last).inMicroseconds / 1000;
    _last = elapsed;
    final k = (dt / _follow).clamp(0.0, 1.0);
    final target = widget.levels.value;
    final shown = _shown.value;
    final next = List<double>.generate(target.length, (i) {
      final from = i < shown.length ? shown[i] : target[i];
      return from + (target[i] - from) * k;
    }, growable: false);
    _shown.value = next;
    var settled = true;
    for (var i = 0; i < next.length; i++) {
      if ((target[i] - next[i]).abs() > 0.005) settled = false;
    }
    if (settled) _ticker.stop();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: ExcludeSemantics(
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _WavePainter(levels: _shown, reveal: widget.reveal),
              size: Size.infinite,
            ),
          ),
        ),
      );
}

class _WavePainter extends CustomPainter {
  _WavePainter({required this.levels, required this.reveal})
      : super(repaint: Listenable.merge([levels, reveal]));

  final ValueListenable<List<double>> levels;
  final Animation<double> reveal;

  static const _bar = 2.0;

  @override
  void paint(Canvas canvas, Size size) {
    final bars = levels.value;
    final r = reveal.value.clamp(0.0, 1.0);
    if (r <= 0 || bars.length < 2) return;
    final paint = Paint()..color = AtColors.ink;
    final step = (size.width - _bar) / (bars.length - 1);
    final centre = size.width / 2;
    for (var i = 0; i < bars.length; i++) {
      final x = centre + (i * step - centre) * r;
      final h = size.height * bars[i].clamp(0.1, 1.0);
      canvas.drawRect(Rect.fromLTWH(x, size.height - h, _bar * r, h), paint);
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) => old.levels != levels || old.reveal != reveal;
}

/// Enter's square while listening: it fills ink as its ✓ fades and scales in
/// a beat after, then plays back to Enter on the way out. Ink, never orange.
class DoneSquare extends StatelessWidget {
  const DoneSquare({required this.animation, required this.onTap, required this.child, super.key});

  final Animation<double> animation;
  final VoidCallback? onTap;

  /// The Enter it grows out of; it sets the square's size and takes no taps.
  final Widget child;

  static const _mark = Interval(0.38, 1);

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        enabled: onTap != null,
        label: 'Stop and transcribe',
        onTap: onTap,
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: Stack(
            alignment: Alignment.center,
            children: [
              // Gone once the square is ink, so no orange edge shows around it.
              IgnorePointer(child: FadeTransition(opacity: ReverseAnimation(animation), child: child)),
              Positioned.fill(
                child: FadeTransition(
                  opacity: animation,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: AtColors.ink,
                      borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                    ),
                  ),
                ),
              ),
              AnimatedBuilder(
                animation: animation,
                builder: (context, mark) {
                  final t = _mark.transform(animation.value.clamp(0.0, 1.0));
                  return Opacity(
                    opacity: t,
                    child: Transform.scale(scale: 0.6 + 0.4 * t, child: mark),
                  );
                },
                child: Glyph(GlyphShape.check, size: 18, color: AtColors.paper),
              ),
            ],
          ),
        ),
      );
}

/// The one line above the box when the mic could not be used.
class VoiceNoteLine extends StatelessWidget {
  const VoiceNoteLine({required this.note, required this.onSettings, super.key});

  final VoiceNote note;
  final VoidCallback? onSettings;

  @override
  Widget build(BuildContext context) {
    final style = AtText.label.copyWith(color: AtColors.ink);
    return Semantics(
      liveRegion: true,
      child: switch (note) {
        VoiceNote.noModel => Text.rich(
            TextSpan(
              style: style,
              children: [
                const TextSpan(text: '// no voice model · '),
                if (onSettings case final open?)
                  WidgetSpan(
                    alignment: PlaceholderAlignment.baseline,
                    baseline: TextBaseline.alphabetic,
                    child: Semantics(
                      link: true,
                      child: FocusRing(onActivate: open, child: GestureDetector(
                        onTap: open,
                        child: Text(
                          'download in Settings',
                          style: style.copyWith(decoration: TextDecoration.underline),
                        ),
                      )),
                    ),
                  )
                else
                  const TextSpan(text: 'download in Settings'),
              ],
            ),
          ),
        VoiceNote.micBlocked => Text(
            '// mic blocked · allow it in Android settings',
            style: style,
          ),
        VoiceNote.failed => Text("// couldn't transcribe that · try again", style: style),
      },
    );
  }
}

/// What the message box carries (decision AB): a thumbnail per item with a
/// remove ✕ on its corner, then a + that opens the media sheet again.
class AttachedStrip extends StatelessWidget {
  const AttachedStrip({
    required this.media,
    required this.onRemove,
    required this.onAdd,
    super.key,
  });

  final List<Attachment> media;
  final ValueChanged<Attachment> onRemove;
  final VoidCallback? onAdd;

  static const _side = 72.0;
  static const _fileWidth = 156.0;
  static const _overhang = 11.0;
  static const _cell = _side + _overhang;

  /// The most of the room above the keyboard the cells take before they scroll,
  /// so many files never push the box off the screen. Large text needs the room
  /// for its words, but a row and a peek of the next always show.
  static const _share = 0.2;
  static const _least = _cell * 1.3;

  @override
  Widget build(BuildContext context) {
    final room = MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom;
    final large = math.max(1, MediaQuery.textScalerOf(context).scale(14) / 14);
    return Semantics(
      container: true,
      label: 'Attached to your message',
      child: Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: math.max(_least, room * _share / large)),
          child: SingleChildScrollView(
            primary: false,
            reverse: true,
            child: Wrap(
              // A file's tile grows with large text; the thumbnails stand level with its foot.
              crossAxisAlignment: WrapCrossAlignment.end,
              children: [
                for (final item in media) _thumb(context, item),
                SizedBox.square(
                  dimension: _cell,
                  child: Align(
                    alignment: Alignment.bottomLeft,
                    child: Semantics(
                      button: true,
                      label: 'Add more media or files',
                      onTap: onAdd,
                      excludeSemantics: true,
                      child: Pressable(
                        onTap: onAdd,
                        child: Container(
                          width: _side,
                          height: _side,
                          decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
                          child: Center(child: Glyph(GlyphShape.plus, size: 22, color: AtColors.mu)),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _thumb(BuildContext context, Attachment item) {
    final file = item.file;
    if (file != null) return _fileThumb(item, file, FileTile.heightFor(MediaQuery.textScalerOf(context)));
    final video = item.kind == MediaKind.video;
    final preview = item.preview;
    return SizedBox.square(
      dimension: _cell,
      child: Stack(
        children: [
          Positioned(
            left: 0,
            bottom: 0,
            width: _side,
            height: _side,
            child: Semantics(
              image: true,
              label: video ? 'Video' : 'Photo',
              child: MediaTile(kind: item.kind, bytes: preview?.bytes, seconds: preview?.seconds),
            ),
          ),
          _removeButton(label: 'Remove ${video ? 'video' : 'photo'}', onTap: () => onRemove(item)),
        ],
      ),
    );
  }

  Widget _fileThumb(Attachment item, FileInfo file, double height) => SizedBox(
        width: _fileWidth + _overhang,
        height: height + _overhang,
        child: Stack(
          children: [
            Positioned(
              left: 0,
              bottom: 0,
              width: _fileWidth,
              height: height,
              child: FileTile(file: file, ext: item.ext),
            ),
            _removeButton(label: 'Remove ${file.name}', onTap: () => onRemove(item)),
          ],
        ),
      );

  /// The ✕ on a cell's top right corner; the cell leaves it room for its whole hit area.
  Widget _removeButton({required String label, required VoidCallback onTap}) => Positioned(
        top: 0,
        right: 0,
        child: Semantics(
          button: true,
          label: label,
          onTap: onTap,
          excludeSemantics: true,
          child: Pressable(
            onTap: onTap,
            child: SizedBox.square(
              dimension: AtSizes.hit,
              child: Center(
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: AtColors.ink,
                    border: Border.all(color: AtColors.paper, width: 2),
                  ),
                  child: Center(child: Glyph(GlyphShape.close, size: 12, color: AtColors.paper)),
                ),
              ),
            ),
          ),
        ),
      );
}

/// The ink line above the box when a pick left a file out (decision AY): over
/// 25 MB, or unreadable. Sizes keep their unit on the line they start.
class FileNote extends StatelessWidget {
  const FileNote({required this.text, super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        child: Text(text, style: AtText.label.copyWith(color: AtColors.ink)),
      );
}
