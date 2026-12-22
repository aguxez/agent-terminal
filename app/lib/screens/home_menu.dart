/// The Home menu: what the herdr session itself offers. Opened by holding
/// empty space on Home (decision AA). New workspace is its only row for now.
library;

import 'package:material_ui/material_ui.dart';

import '../design/glass.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../state/app_state.dart';
import 'menu_parts.dart';

final _shellSafe = RegExp(r'^[\w./~@%+=:,-]+$');
final _trailingSlashes = RegExp(r'/+$');

/// The folder's last part, which is what herdr names a workspace given no label.
String folderName(String typed) {
  final parts = typed.trim().split('/').where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? '' : parts.last;
}

/// What the form asks the host to run, as typed; shown under the fields.
String createCommand(String cwd, String label) {
  String quote(String v) =>
      _shellSafe.hasMatch(v) ? v : "'${v.replaceAll("'", r"'\''")}'";
  final folder = cwd.trim().isEmpty ? '<folder>' : quote(cwd.trim());
  final name = label.trim().isEmpty ? '' : ' --label ${quote(label.trim())}';
  return 'herdr workspace create --cwd $folder$name --no-focus';
}

class HomeMenu extends StatefulWidget {
  const HomeMenu({
    required this.state,
    required this.folders,
    required this.onCreate,
    this.startAt = 1,
    super.key,
  });

  final AppState state;

  /// Recent folders as `~/…`, offered as chips under the folder field.
  final List<String> folders;

  /// Asks the host for the workspace; the name is null when left empty.
  final void Function(String cwd, String? label) onCreate;

  /// 2 opens straight on the form (tests, and a deep link later).
  final int startAt;

  @override
  State<HomeMenu> createState() => _HomeMenuState();
}

class _HomeMenuState extends State<HomeMenu> {
  late int _level = widget.startAt;
  final _cwd = TextEditingController(text: '~/');
  final _label = TextEditingController();
  final _cwdFocus = FocusNode();
  final _labelFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _cwd.addListener(_changed);
    _label.addListener(_changed);
    if (_level == 2) _focusFolder();
  }

  @override
  void dispose() {
    _cwd.dispose();
    _label.dispose();
    _cwdFocus.dispose();
    _labelFocus.dispose();
    super.dispose();
  }

  void _changed() => setState(() {});

  @override
  void didUpdateWidget(HomeMenu old) {
    super.didUpdateWidget(old);
    final made = widget.state.creation;
    if (made is! CreateDone || old.state.creation is CreateDone || !mounted) return;
    // Pop after this build: the sheet closes onto Home, which marks the new row.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(made.workspace);
    });
  }

  void _focusFolder() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _cwdFocus.requestFocus();
      _cwd.selection = TextSelection.collapsed(offset: _cwd.text.length);
    });
  }

  void _toForm() {
    setState(() => _level = 2);
    _focusFolder();
  }

  bool get _sending => widget.state.creation is CreateSent;
  bool get _live => widget.state.connection == Connection.live;
  bool get _canCreate => _live && !_sending && _cwd.text.trim().isNotEmpty;

  void _create() {
    if (!_canCreate) return;
    final label = _label.text.trim();
    widget.onCreate(_cwd.text.trim(), label.isEmpty ? null : label);
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return PopScope(
      // Back on the form returns to the menu unless opened directly on the form.
      canPop: (widget.startAt == 2 || _level == 1) && !_sending,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && widget.startAt == 1 && _level == 2 && !_sending) setState(() => _level = 1);
      },
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: SheetSurface(
          padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: _level == 1 ? size.height * 0.6 : size.height - keyboard - MediaQuery.paddingOf(context).bottom - 80,
            ),
            child: BlurIn(key: ValueKey(_level), child: _level == 1 ? _menu() : _form()),
          ),
        ),
      ),
    );
  }

  String get _session => '// ${widget.state.host} [ ${widget.state.session} ]';

  Widget _menu() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Lbl(_session),
          MenuRows(
            children: [
              MenuRow(
                name: 'New workspace',
                action: '›',
                semanticsLabel: 'New workspace',
                onTap: _toForm,
              ),
            ],
          ),
        ],
      );

  Widget _form() {
    final state = widget.state;
    final sending = _sending;
    final off = !_live || sending;
    final failure = state.creation;
    final typed = _cwd.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Semantics(
                      button: true,
                      label: widget.startAt == 2 ? 'Close' : 'Back to Home menu',
                      child: Pressable(
                        onTap: sending
                            ? null
                            : () => widget.startAt == 2 ? Navigator.of(context).pop() : setState(() => _level = 1),
                        child: SizedBox(
                          width: AtSizes.hit,
                          height: AtSizes.hit,
                          child: Center(
                            child: Glyph(GlyphShape.back, size: 18, color: sending ? AtColors.mu : AtColors.ink),
                          ),
                        ),
                      ),
                    ),
                    Expanded(child: Lbl(_session)),
                  ],
                ),
                const SizedBox(height: 8),
                Text('New workspace', style: AtText.display),
                const SizedBox(height: 14),
                const Lbl('folder'),
                const SizedBox(height: 6),
                MenuField(
                  controller: _cwd,
                  focus: _cwdFocus,
                  label: 'Folder',
                  mono: true,
                  enabled: !off,
                  invalid: failure is CreateRefused,
                  action: TextInputAction.next,
                  onSubmitted: () => _labelFocus.requestFocus(),
                ),
                if (widget.folders.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    physics: const ClampingScrollPhysics(),
                    child: Row(
                      children: [
                        for (final folder in widget.folders) ...[
                          if (folder != widget.folders.first) const SizedBox(width: 6),
                          _Chip(
                            label: folderName(folder),
                            semanticsLabel: 'Use $folder',
                            selected: _sameFolder(folder, typed),
                            onTap: off
                                ? null
                                : () {
                                    _cwd.text = folder;
                                    _cwd.selection = TextSelection.collapsed(offset: folder.length);
                                    _labelFocus.requestFocus();
                                  },
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                const Lbl('name · optional'),
                const SizedBox(height: 6),
                MenuField(
                  controller: _label,
                  focus: _labelFocus,
                  label: 'Name, optional',
                  hint: folderName(typed).isEmpty ? "the folder's name" : folderName(typed),
                  enabled: !off,
                  action: TextInputAction.go,
                  onSubmitted: _create,
                ),
                const SizedBox(height: 18),
                ExcludeSemantics(child: Lbl('// ${createCommand(_cwd.text, _label.text)}', maxLines: null)),
                if (state.connection == Connection.offline)
                  MenuNote('// ${state.host} is offline, so nothing can start'),
                if (state.connection == Connection.reconnecting || state.connection == Connection.connecting)
                  MenuNote('// reconnecting to ${state.host}', ring: true),
                if (failure is CreateRefused) ...[
                  const MenuNote("// the workspace wasn't created", alert: true),
                  const SizedBox(height: AtSpace.space2),
                  CodeTile(failure.reason),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: AtSpace.space4),
        AtButton(
          label: sending ? 'Creating …' : 'Create workspace',
          onPressed: _canCreate ? _create : null,
        ),
      ],
    );
  }

  static bool _sameFolder(String a, String b) {
    String norm(String p) => p.trim().replaceFirst(_trailingSlashes, '');
    return b.isNotEmpty && norm(a) == norm(b);
  }
}

class _Chip extends StatelessWidget {
  const _Chip({
    required this.label,
    required this.semanticsLabel,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String semanticsLabel;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        label: semanticsLabel,
        onTap: onTap,
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: Container(
            height: AtSizes.hit,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: selected ? AtColors.ink : AtGlassTokens.tonalWell(),
              borderRadius: BorderRadius.circular(AtGlassRadii.pill),
              border: Border.all(
                color: selected ? AtColors.ink : AtGlassTokens.border(),
                width: selected ? 1.5 : 1,
              ),
            ),
            // One long folder name leaves the next chips in reach.
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 200),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AtText.mono.copyWith(
                  fontSize: AtType.textMono,
                  color: onTap == null ? AtColors.mu : (selected ? AtColors.paper : AtColors.ink2),
                ),
              ),
            ),
          ),
        ),
      );
}
