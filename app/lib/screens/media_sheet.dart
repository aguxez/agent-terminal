/// Photos and videos for a message: the camera first, then the phone's
/// gallery, like Telegram's. The sheet peeks at about 60% of the screen and
/// drags up to full; the grid scrolls only once it is full. It never sends:
/// Attach hands the picks to the message box (decision AB).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';

import '../design/layout.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/media.dart';
import 'camera_view.dart';
import 'insets.dart';
import 'media_tiles.dart';

/// The media to attach, ready to upload, replacing [attached]; null when the
/// sheet was closed, which leaves the message box as it was.
Future<List<Attachment>?> openMediaSheet(
  BuildContext context, {
  required List<Attachment> attached,
}) {
  final size = MediaQuery.sizeOf(context);
  return showModalBottomSheet<List<Attachment>>(
    context: context,
    // The picker stays a bottom sheet (decision BD): on the screen's column on
    // a medium window, across an expanded one.
    constraints: BoxConstraints.tightFor(
      width: atDocksBeside(size.width, size.height) ? size.width : atColumnMax(size.width),
    ),
    isScrollControlled: true,
    backgroundColor: const Color(0x00000000),
    barrierColor: AtColors.scrim,
    sheetAnimationStyle: sheetMotion(context),
    builder: (_) => MediaSheet(attached: attached),
  );
}

/// The gallery newest first, every size. Without an order MediaStore answers
/// oldest first, so recent shots sat past the pages the sheet loads; the size
/// check drops rows whose width the scanner has not filled in yet.
FilterOptionGroup galleryFilter() => FilterOptionGroup(
      imageOption: const FilterOption(sizeConstraint: SizeConstraint(ignoreSize: true)),
      videoOption: const FilterOption(sizeConstraint: SizeConstraint(ignoreSize: true)),
      orders: const [OrderOption(type: OrderOptionType.createDate, asc: false)],
    );

class MediaSheet extends StatefulWidget {
  const MediaSheet({required this.attached, super.key});

  /// Already in the message box: the sheet opens with them picked.
  final List<Attachment> attached;

  @override
  State<MediaSheet> createState() => _MediaSheetState();
}

class _MediaSheetState extends State<MediaSheet> {
  static const _page = 60;

  final List<AssetEntity> _items = [];
  late final List<String> _picked = [
    for (final item in widget.attached) ?item.assetId,
  ];
  final Map<String, Future<Uint8List?>> _thumbs = {};
  AssetPathEntity? _all;
  int _nextPage = 0;
  bool _loading = false;
  bool _end = false;

  /// Null until the phone answered; false when it refused the gallery.
  bool? _access;
  bool _preparing = false;
  String? _note;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final permission = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        androidPermission: AndroidPermission(type: RequestType.common, mediaLocation: false),
      ),
    );
    if (!mounted) return;
    if (!permission.hasAccess) {
      setState(() => _access = false);
      return;
    }
    final paths = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      onlyAll: true,
      filterOption: galleryFilter(),
    );
    if (!mounted) return;
    setState(() {
      _access = true;
      _all = paths.isEmpty ? null : paths.first;
      _end = paths.isEmpty;
    });
    await _more();
  }

  Future<void> _more() async {
    final all = _all;
    if (all == null || _loading || _end) return;
    _loading = true;
    final page = await all.getAssetListPaged(page: _nextPage, size: _page);
    _loading = false;
    if (!mounted) return;
    setState(() {
      _nextPage++;
      _end = page.length < _page;
      final known = {for (final item in _items) item.id};
      _items.addAll(page.where((item) => !known.contains(item.id)));
    });
  }

  Future<Uint8List?> _thumb(AssetEntity item) =>
      _thumbs[item.id] ??= item.thumbnailDataWithSize(const ThumbnailSize.square(240), quality: 80);

  void _toggle(AssetEntity item) {
    setState(() {
      _note = null;
      if (!_picked.remove(item.id)) _picked.add(item.id);
    });
  }

  Future<void> _camera() async {
    final shot = await openCamera(context);
    if (shot == null || !mounted) return;
    try {
      final title = 'redil-${DateTime.now().millisecondsSinceEpoch}';
      final saved = shot.kind == MediaKind.photo
          ? await PhotoManager.editor.saveImageWithPath(shot.file.path, title: '$title.jpg')
          : await PhotoManager.editor.saveVideo(File(shot.file.path), title: '$title.mp4');
      if (!mounted) return;
      setState(() {
        _items.insert(0, saved);
        _picked.add(saved.id);
      });
    } on Object catch (error) {
      if (mounted) setState(() => _note = 'could not keep the ${shot.kind.name}: $error');
      return;
    }
    // A shot goes straight into the message box, with whatever else is picked.
    await _attach();
  }

  Future<void> _attach() async {
    if (_preparing || _picked.isEmpty) return;
    setState(() {
      _preparing = true;
      _note = null;
    });
    try {
      final byId = {for (final item in _items) item.id: item};
      // Attached items are ready already, and may sit past the pages loaded so far.
      final kept = {for (final item in widget.attached) ?item.assetId: item};
      final ready = <Attachment>[];
      for (final id in _picked) {
        final have = kept[id];
        final item = byId[id];
        if (have != null) {
          ready.add(have);
        } else if (item != null) {
          ready.add(await _attachment(item));
        }
      }
      if (mounted) Navigator.of(context).pop(ready);
    } on _Unsendable catch (error) {
      if (mounted) {
        setState(() {
          _preparing = false;
          _note = error.reason;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // Full height leaves the breadcrumb row visible; the peek is ~60% of that.
        final full = (constraints.maxHeight - 44) / constraints.maxHeight;
        final peek = full * 0.62;
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: peek,
          minChildSize: peek * 0.5,
          maxChildSize: full,
          snap: true,
          snapSizes: [peek],
          // The sheet takes no zero here; a millisecond lands the snap at once.
          snapAnimationDuration: MediaQuery.disableAnimationsOf(context) ? const Duration(milliseconds: 1) : AtMotion.tEnter,
          builder: (context, scroll) => _body(scroll),
        );
      },
    );
  }

  Widget _body(ScrollController scroll) {
    final picked = _picked.length;
    return Container(
      decoration: BoxDecoration(
        color: AtColors.paper,
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      child: Stack(
        children: [
          NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.metrics.extentAfter < 600) unawaited(_more());
              return false;
            },
            child: CustomScrollView(
              controller: scroll,
              slivers: [
                SliverPersistentHeader(pinned: true, delegate: _Header(onClose: () => Navigator.of(context).pop())),
                if (_access == false)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 4, AtSpace.edgeSheet, 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Lbl('// no access to photos'),
                          const SizedBox(height: 8),
                          Text(
                            'Allow photos and videos to pick from the gallery. The camera works without it.',
                            style: AtText.small,
                          ),
                          const SizedBox(height: 12),
                          const AtButton(
                            label: 'Open settings',
                            look: ButtonLook.ghost,
                            small: true,
                            expand: false,
                            onPressed: PhotoManager.openSetting,
                          ),
                        ],
                      ),
                    ),
                  ),
                SliverGrid.builder(
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    mainAxisSpacing: 2,
                    crossAxisSpacing: 2,
                  ),
                  itemCount: _items.length + 1,
                  itemBuilder: (context, i) => i == 0 ? _cameraTile() : _tile(_items[i - 1]),
                ),
                SliverToBoxAdapter(child: SizedBox(height: 96 + bottomGap(context))),
              ],
            ),
          ),
          Positioned(left: 0, right: 0, bottom: 0, child: _bar(picked)),
        ],
      ),
    );
  }

  Widget _cameraTile() => Semantics(
        button: true,
        label: 'Open the camera',
        onTap: _camera,
        excludeSemantics: true,
        child: Pressable(
          onTap: _camera,
          child: ColoredBox(
            color: AtColors.ink2,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Glyph(GlyphShape.camera, size: 30, color: AtColors.paper),
                SizedBox(height: 6),
                Lbl('camera', color: AtColors.paper),
              ],
            ),
          ),
        ),
      );

  Widget _tile(AssetEntity item) {
    final order = _picked.indexOf(item.id);
    final on = order >= 0;
    final video = item.type == AssetType.video;
    return Semantics(
      button: true,
      selected: on,
      label: video ? 'Video, ${item.duration} seconds' : 'Photo',
      onTap: () => _toggle(item),
      excludeSemantics: true,
      child: Pressable(
        onTap: () => _toggle(item),
        child: Stack(
          fit: StackFit.expand,
          children: [
            FutureBuilder<Uint8List?>(
              future: _thumb(item),
              builder: (context, snap) => Opacity(
                opacity: on ? 0.82 : 1,
                child: MediaTile(
                  kind: video ? MediaKind.video : MediaKind.photo,
                  bytes: snap.data,
                  seconds: video ? item.duration : null,
                ),
              ),
            ),
            if (on)
              DecoratedBox(
                decoration: BoxDecoration(
                  border: Border.fromBorderSide(BorderSide(color: AtColors.ink, width: 3)),
                ),
              ),
            Positioned(top: 6, right: 6, child: _Badge(number: on ? order + 1 : null)),
          ],
        ),
      ),
    );
  }

  Widget _bar(int picked) {
    final still = MediaQuery.disableAnimationsOf(context);
    final shown = picked > 0;
    final byId = {for (final item in _items) item.id: item};
    // One picked earlier may sit past the pages loaded so far: its attachment says what it is.
    final attached = {for (final item in widget.attached) ?item.assetId: item.kind};
    final videos = _picked.where((id) => byId[id]?.type == AssetType.video || attached[id] == MediaKind.video).length;
    final detail = _note ??
        (videos > 0 ? '${picked - videos} photo${picked - videos == 1 ? '' : 's'} · $videos video${videos == 1 ? '' : 's'}' : '');
    return ExcludeFocus(excluding: !shown, child: IgnorePointer(
      ignoring: !shown,
      child: ExcludeSemantics(
        excluding: !shown,
        child: AnimatedSlide(
          offset: shown ? Offset.zero : const Offset(0, 1),
          duration: still ? Duration.zero : (shown ? AtMotion.tEnter : AtMotion.tExit),
          curve: shown ? AtMotion.easeOut : AtMotion.easeDrawer,
          child: Container(
            padding: EdgeInsets.fromLTRB(20, 10, 12, bottomGap(context)),
            decoration: BoxDecoration(
              color: AtColors.paper,
              border: Border(top: BorderSide(color: AtColors.line)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Semantics(liveRegion: true, child: Text(shown ? '$picked selected' : '', style: AtText.ui)),
                      if (detail.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Lbl(detail, color: _note == null ? null : AtColors.accText),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Semantics(
                  label: 'Attach $picked to your message',
                  onTap: _preparing ? null : _attach,
                  excludeSemantics: true,
                  button: true,
                  child: AtButton(
                    label: _preparing ? 'Attaching …' : 'Attach',
                    small: true,
                    expand: false,
                    onPressed: _preparing ? null : _attach,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
  }
}

/// The grab bar and the title row; pinned, and dragging it moves the sheet.
class _Header extends SliverPersistentHeaderDelegate {
  const _Header({required this.onClose});

  final VoidCallback onClose;

  static const _height = 80.0;

  @override
  double get minExtent => _height;

  @override
  double get maxExtent => _height;

  @override
  bool shouldRebuild(_Header old) => false;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) => ColoredBox(
        color: AtColors.paper,
        child: Column(
          children: [
            const SizedBox(height: 10),
            Container(width: 32, height: 3, color: AtColors.line),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        header: true,
                        child: Text(
                          'Photos and videos',
                          style: AtText.title.copyWith(fontSize: 20),
                        ),
                      ),
                    ),
                    AtButton(label: 'Close', look: ButtonLook.ghost, small: true, expand: false, onPressed: onClose),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
}

/// The pick order, Telegram-style: an empty ring until picked.
class _Badge extends StatelessWidget {
  const _Badge({required this.number});

  final int? number;

  @override
  Widget build(BuildContext context) => Container(
        width: 26,
        height: 26,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: number == null ? const Color(0x47141414) : AtColors.ink,
          border: Border.all(color: AtColors.paper, width: 2),
        ),
        child: number == null
            ? null
            : Text(
                '$number',
                style: AtText.mono.copyWith(fontSize: 12, fontWeight: FontWeight.w500, color: AtColors.paper),
              ),
      );
}

final class _Unsendable implements Exception {
  const _Unsendable(this.reason);

  final String reason;
}

const _videoExts = {'mp4', 'mov', 'webm', '3gp', 'mkv'};

/// Photos go up as a JPEG about 2048px on the short side; videos as they are.
Future<Attachment> _attachment(AssetEntity item) async {
  final thumb = await item.thumbnailDataWithSize(const ThumbnailSize(720, 720), quality: 80);
  final preview = thumb == null || thumb.isEmpty
      ? null
      : MediaPreview(
          bytes: thumb,
          width: item.orientatedWidth,
          height: item.orientatedHeight,
          seconds: item.type == AssetType.video ? item.duration : null,
        );
  if (item.type == AssetType.video) {
    final file = await item.originFile;
    if (file == null) throw const _Unsendable('a video is not on this phone');
    final size = await file.length();
    if (size > uploadMax) throw _Unsendable('videos up to ${uploadMax ~/ 1024 ~/ 1024} MB');
    final digest = await sha256.bind(file.openRead()).first;
    final ext = file.path.split('.').last.toLowerCase();
    return Attachment(
      id: digest.toString(),
      ext: _videoExts.contains(ext) ? ext : 'mp4',
      kind: MediaKind.video,
      size: size,
      read: file.readAsBytes,
      preview: preview,
      assetId: item.id,
    );
  }
  final bytes = await item.thumbnailDataWithSize(const ThumbnailSize(2048, 2048), quality: 85);
  if (bytes == null || bytes.isEmpty) throw const _Unsendable('a photo could not be read');
  return Attachment(
    id: sha256.convert(bytes).toString(),
    ext: 'jpg',
    kind: MediaKind.photo,
    size: bytes.length,
    read: () async => bytes,
    preview: preview,
    assetId: item.id,
  );
}
