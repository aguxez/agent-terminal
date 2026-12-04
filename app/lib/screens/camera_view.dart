/// The camera, opened from the media sheet's first tile: full screen, photo or
/// video, ink chrome and never orange.
library;

import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';

import '../design/focus_ring.dart';
import '../design/style.dart';
import '../design/theme.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/media.dart';
import 'insets.dart';

/// What the camera took.
final class Shot {
  const Shot({required this.file, required this.kind, this.seconds});

  final XFile file;
  final MediaKind kind;
  final int? seconds;
}

Future<Shot?> openCamera(BuildContext context) {
  final still = MediaQuery.disableAnimationsOf(context);
  return Navigator.of(context).push<Shot>(PageRouteBuilder<Shot>(
    // A route of its own has no Material above it; without one, text draws the debug underline.
    pageBuilder: (_, _, _) => const Material(color: Color(0xFF000000), child: CameraView()),
    transitionDuration: still ? Duration.zero : AtMotion.tEnter,
    reverseTransitionDuration: still ? Duration.zero : AtMotion.tExit,
    transitionsBuilder: (_, animation, _, child) => RouteFade(animation: animation, child: child),
  ));
}

class CameraView extends StatefulWidget {
  const CameraView({super.key});

  @override
  State<CameraView> createState() => _CameraViewState();
}

class _CameraViewState extends State<CameraView> with WidgetsBindingObserver {
  CameraController? _camera;
  String? _trouble;
  MediaKind _mode = MediaKind.photo;
  Timer? _clock;
  int _recorded = 0;
  bool _busy = false;

  /// The microphone was refused once; videos stay silent rather than asking again.
  bool _silent = false;

  bool get _recording => _clock != null;

  /// Photos never need the microphone, so it is asked for only in video mode.
  bool get _wantsAudio => _mode == MediaKind.video && !_silent;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_open());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clock?.cancel();
    unawaited(_camera?.dispose());
    super.dispose();
  }

  // The plugin's camera does not survive the app leaving the screen.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) {
      _clock?.cancel();
      _clock = null;
      final camera = _camera;
      _camera = null;
      unawaited(camera?.dispose());
      if (mounted) setState(() {});
    } else if (state == AppLifecycleState.resumed && _camera == null) {
      unawaited(_open(audio: _wantsAudio));
    }
  }

  Future<void> _setMode(MediaKind mode) async {
    setState(() => _mode = mode);
    final camera = _camera;
    if (camera == null || camera.enableAudio == _wantsAudio) return;
    setState(() => _camera = null);
    await camera.dispose();
    await _open(audio: _wantsAudio);
  }

  Future<void> _open({bool audio = false}) async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        setState(() => _trouble = 'This phone has no camera the app can use.');
        return;
      }
      final back = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      final camera = CameraController(back, ResolutionPreset.veryHigh, enableAudio: audio);
      await camera.initialize();
      if (!mounted) {
        await camera.dispose();
        return;
      }
      setState(() {
        _camera = camera;
        _trouble = null;
      });
    } on CameraException catch (error) {
      if (!mounted) return;
      // Without the microphone, videos are silent rather than impossible.
      if (audio && error.code.startsWith('AudioAccess')) {
        _silent = true;
        await _open();
        return;
      }
      setState(() => _trouble = error.code.startsWith('CameraAccess')
          ? 'The camera is used only here, to take a photo or video for the agent. Allow it in the app\'s settings.'
          : 'The camera did not start: ${error.description ?? error.code}');
    } on Exception catch (error) {
      if (mounted) setState(() => _trouble = 'The camera did not start: $error');
    }
  }

  Future<void> _shutter() async {
    final camera = _camera;
    if (camera == null || _busy) return;
    _busy = true;
    try {
      if (_mode == MediaKind.photo) {
        final file = await camera.takePicture();
        if (mounted) Navigator.of(context).pop(Shot(file: file, kind: MediaKind.photo));
      } else if (!_recording) {
        await camera.startVideoRecording();
        setState(() {
          _recorded = 0;
          _clock = Timer.periodic(const Duration(seconds: 1), (_) => setState(() => _recorded++));
        });
      } else {
        _clock?.cancel();
        _clock = null;
        final file = await camera.stopVideoRecording();
        if (mounted) {
          Navigator.of(context).pop(Shot(file: file, kind: MediaKind.video, seconds: _recorded < 1 ? 1 : _recorded));
        }
      }
    } on CameraException catch (error) {
      if (mounted) setState(() => _trouble = 'The camera stopped: ${error.description ?? error.code}');
    } finally {
      _busy = false;
    }
  }

  Future<void> _close() async {
    final camera = _camera;
    if (_recording && camera != null) {
      _clock?.cancel();
      _clock = null;
      try {
        await camera.stopVideoRecording();
      } on CameraException {
        // a discarded take; nothing to keep
      }
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final camera = _camera;
    final trouble = _trouble;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: systemBarsOn(const Color(0xFF000000), AtColors.ink),
      child: ColoredBox(
        color: const Color(0xFF000000),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (camera != null && trouble == null) _Viewfinder(camera: camera),
                  if (trouble != null) _Trouble(text: trouble),
                  SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Semantics(
                              button: true,
                              label: 'Close camera',
                              onTap: _close,
                              excludeSemantics: true,
                              child: FocusRing(inside: true, color: AtColors.paper, onActivate: _close, child: Pressable(
                                onTap: _close,
                                child: Container(
                                  width: AtSizes.hit,
                                  height: AtSizes.hit,
                                  alignment: Alignment.center,
                                  color: const Color(0x8C141414),
                                  child: Glyph(GlyphShape.close, size: 22, color: AtColors.paper),
                                ),
                              )),
                            ),
                            if (_recording)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                color: AtColors.ink,
                                child: Lbl('● rec ${mediaClock(_recorded)}', color: AtColors.paper),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Container(
              color: AtColors.ink,
              padding: EdgeInsets.fromLTRB(20, 12, 20, bottomGap(context)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      for (final mode in MediaKind.values)
                        _ModeButton(
                          label: mode.name,
                          selected: _mode == mode,
                          onTap: _recording ? null : () => _setMode(mode),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Semantics(
                    button: true,
                    label: _mode == MediaKind.photo
                        ? 'Take photo'
                        : _recording
                            ? 'Stop recording'
                            : 'Start recording',
                    onTap: camera == null ? null : _shutter,
                    excludeSemantics: true,
                    child: FocusRing(color: AtColors.paper, onActivate: camera == null ? null : _shutter, child: Pressable(
                      onTap: camera == null ? null : _shutter,
                      child: _Shutter(mode: _mode, recording: _recording),
                    )),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Viewfinder extends StatelessWidget {
  const _Viewfinder({required this.camera});

  final CameraController camera;

  @override
  Widget build(BuildContext context) {
    // The sensor reports a landscape size; the phone holds it upright.
    final size = camera.value.previewSize;
    if (size == null) return const SizedBox.shrink();
    return ClipRect(
      child: FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(width: size.height, height: size.width, child: CameraPreview(camera)),
      ),
    );
  }
}

class _Trouble extends StatelessWidget {
  const _Trouble({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 96, AtSpace.edgeSheet, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Lbl('// no camera', color: AtColors.muInv),
            const SizedBox(height: 12),
            Text(text, style: AtText.body.copyWith(color: AtColors.paper)),
            const SizedBox(height: 16),
            FocusRing(color: AtColors.paper, onActivate: PhotoManager.openSetting, child: Pressable(
              onTap: PhotoManager.openSetting,
              child: Container(
                height: 44,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                alignment: Alignment.center,
                decoration: BoxDecoration(border: Border.all(color: AtColors.muInv)),
                child: Text('Open settings', style: AtText.small.copyWith(color: AtColors.paper)),
              ),
            )),
          ],
        ),
      );
}

class _ModeButton extends StatelessWidget {
  const _ModeButton({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        child: FocusRing(inside: true, color: AtColors.paper, onActivate: onTap, child: Pressable(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: AtSizes.hit),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            alignment: Alignment.center,
            child: Text(
              label,
              style: AtText.label.copyWith(
                color: selected ? AtColors.paper : AtColors.muInv,
                decoration: selected ? TextDecoration.underline : null,
                decorationColor: AtColors.paper,
              ),
            ),
          ),
        )),
      );
}

/// A paper ring around the button: a paper disc for photos, an ink dot in a
/// paper ring for video, and a small paper square while recording.
class _Shutter extends StatelessWidget {
  const _Shutter({required this.mode, required this.recording});

  final MediaKind mode;
  final bool recording;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final video = mode == MediaKind.video;
    // Recording draws the core at 0.45 of itself, its corners 4px as seen.
    const side = 56.0;
    const small = 0.45;
    final time = still ? Duration.zero : const Duration(milliseconds: 150);
    return Container(
      width: 72,
      height: 72,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: AtColors.paper, width: 3),
      ),
      child: AnimatedScale(
        scale: recording ? small : 1,
        duration: time,
        curve: AtMotion.easeOut,
        child: AnimatedContainer(
          duration: time,
          curve: AtMotion.easeOut,
          width: side,
          height: side,
          decoration: BoxDecoration(
            color: video && !recording ? AtColors.ink : AtColors.paper,
            borderRadius: BorderRadius.circular(recording ? 4 / small : side / 2),
            border: Border.all(color: AtColors.paper, width: video && !recording ? 18 : 0),
          ),
        ),
      ),
    );
  }
}
