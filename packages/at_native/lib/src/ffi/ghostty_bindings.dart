/// dart:ffi binding for the part of libghostty-vt's C API (1.0) the app uses:
/// terminal, render state, key encoder and plain-text formatter.
///
/// Handles are opaque pointers. Struct layouts mirror `include/ghostty/vt/*.h`
/// at the pinned commit used by `scripts/build-ghostty.sh`.
library;

import 'dart:ffi';

typedef TerminalHandle = Pointer<Void>;
typedef RenderStateHandle = Pointer<Void>;
typedef RowIteratorHandle = Pointer<Void>;
typedef RowCellsHandle = Pointer<Void>;
typedef KeyEncoderHandle = Pointer<Void>;
typedef KeyEventHandle = Pointer<Void>;
typedef FormatterHandle = Pointer<Void>;

const int ghosttySuccess = 0;
const int ghosttyOutOfSpace = -2;
const int ghosttyInvalidValue = -3;
const int ghosttyNoValue = -4;

final class GhosttyColorRgb extends Struct {
  @Uint8()
  external int r;
  @Uint8()
  external int g;
  @Uint8()
  external int b;
}

final class GhosttyStyleColorValue extends Union {
  @Uint64()
  external int padding;
  @Uint8()
  external int palette;
  external GhosttyColorRgb rgb;
}

final class GhosttyStyleColor extends Struct {
  @Int32()
  external int tag;
  external GhosttyStyleColorValue value;
}

const int styleColorNone = 0;
const int styleColorPalette = 1;
const int styleColorRgb = 2;

final class GhosttyStyle extends Struct {
  @Size()
  external int size;
  external GhosttyStyleColor fgColor;
  external GhosttyStyleColor bgColor;
  external GhosttyStyleColor underlineColor;
  @Bool()
  external bool bold;
  @Bool()
  external bool italic;
  @Bool()
  external bool faint;
  @Bool()
  external bool blink;
  @Bool()
  external bool inverse;
  @Bool()
  external bool invisible;
  @Bool()
  external bool strikethrough;
  @Bool()
  external bool overline;
  @Int32()
  external int underline;
}

final class GhosttyTerminalOptions extends Struct {
  @Uint16()
  external int cols;
  @Uint16()
  external int rows;
  @Size()
  external int maxScrollback;
}

/// The value side of [GhosttyTerminalScrollViewport]: a row offset or a delta,
/// in a union the header pads to 16 bytes. The padding has to be one 16-byte
/// member: at 8 bytes the struct is small enough to travel in registers, while
/// the library reads its 24 bytes from the stack.
final class GhosttyScrollViewportValue extends Union {
  @IntPtr()
  external int delta;
  @Size()
  external int row;
  @Array(2)
  external Array<Uint64> padding;
}

/// `GhosttyTerminalScrollViewport` from terminal.h: a tag and its value.
final class GhosttyTerminalScrollViewport extends Struct {
  @Int32()
  external int tag;
  external GhosttyScrollViewportValue value;
}

final class GhosttyTerminalScrollbar extends Struct {
  @Uint64()
  external int total;
  @Uint64()
  external int offset;
  @Uint64()
  external int len;
}

final class GhosttyBuffer extends Struct {
  external Pointer<Uint8> ptr;
  @Size()
  external int cap;
  @Size()
  external int len;
}

final class GhosttyFormatterScreenExtra extends Struct {
  @Size()
  external int size;
  @Bool()
  external bool cursor;
  @Bool()
  external bool style;
  @Bool()
  external bool hyperlink;
  @Bool()
  external bool protection;
  @Bool()
  external bool kittyKeyboard;
  @Bool()
  external bool charsets;
}

final class GhosttyFormatterTerminalExtra extends Struct {
  @Size()
  external int size;
  @Bool()
  external bool palette;
  @Bool()
  external bool modes;
  @Bool()
  external bool scrollingRegion;
  @Bool()
  external bool tabstops;
  @Bool()
  external bool pwd;
  @Bool()
  external bool keyboard;
  external GhosttyFormatterScreenExtra screen;
}

final class GhosttyFormatterTerminalOptions extends Struct {
  @Size()
  external int size;
  @Int32()
  external int emit;
  @Bool()
  external bool unwrap;
  @Bool()
  external bool trim;
  external GhosttyFormatterTerminalExtra extra;
  external Pointer<Void> selection;
}

const int formatterFormatPlain = 0;

// Render state data kinds.
const int dataCols = 1;
const int dataRows = 2;
const int dataDirty = 3;
const int dataRowIterator = 4;
const int rowDataCells = 3;

// Terminal data kinds (GhosttyTerminalData in terminal.h, not the render
// state's kinds above).
const int terminalDataCursorX = 3;
const int terminalDataCursorY = 4;
const int terminalDataCursorVisible = 7;
const int terminalDataScrollbar = 9;
const int terminalDataMouseTracking = 11;
const int terminalDataTotalRows = 14;
const int terminalDataScrollbackRows = 15;

// GhosttyTerminalScrollViewportTag: top, bottom, delta, row.
const int scrollViewportBottom = 1;
const int scrollViewportRow = 3;

// Cell data kinds.
const int cellStyle = 2;
const int cellGraphemesLen = 3;
const int cellGraphemesUtf8 = 9;

// Key encoder / event.
const int keyActionPress = 1;
const int modsShift = 1 << 0;
const int modsCtrl = 1 << 2;
const int modsAlt = 1 << 3;

class GhosttyLibrary {
  GhosttyLibrary(DynamicLibrary lib)
      : terminalNew = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>, GhosttyTerminalOptions),
            int Function(Pointer<Void>, Pointer<Pointer<Void>>,
                GhosttyTerminalOptions)>('ghostty_terminal_new'),
        terminalFree = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('ghostty_terminal_free'),
        terminalResize = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Uint16, Uint16, Uint32, Uint32),
            int Function(Pointer<Void>, int, int, int, int)>('ghostty_terminal_resize'),
        terminalVtWrite = lib.lookupFunction<
            Void Function(Pointer<Void>, Pointer<Uint8>, Size),
            void Function(Pointer<Void>, Pointer<Uint8>, int)>('ghostty_terminal_vt_write'),
        terminalGet = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Pointer<Void>),
            int Function(Pointer<Void>, int, Pointer<Void>)>('ghostty_terminal_get'),
        terminalScrollViewport = lib.lookupFunction<
            Void Function(Pointer<Void>, GhosttyTerminalScrollViewport),
            void Function(Pointer<Void>,
                GhosttyTerminalScrollViewport)>('ghostty_terminal_scroll_viewport'),
        renderStateNew = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
            int Function(Pointer<Void>, Pointer<Pointer<Void>>)>('ghostty_render_state_new'),
        renderStateFree = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('ghostty_render_state_free'),
        renderStateUpdate = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Void>)>('ghostty_render_state_update'),
        renderStateGet = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Pointer<Void>),
            int Function(Pointer<Void>, int, Pointer<Void>)>('ghostty_render_state_get'),
        rowIteratorNew = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
            int Function(Pointer<Void>, Pointer<Pointer<Void>>)>(
            'ghostty_render_state_row_iterator_new'),
        rowIteratorFree = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('ghostty_render_state_row_iterator_free'),
        rowIteratorNext = lib.lookupFunction<Bool Function(Pointer<Void>),
            bool Function(Pointer<Void>)>('ghostty_render_state_row_iterator_next'),
        rowGet = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32, Pointer<Void>),
            int Function(Pointer<Void>, int, Pointer<Void>)>('ghostty_render_state_row_get'),
        rowCellsNew = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
            int Function(Pointer<Void>, Pointer<Pointer<Void>>)>(
            'ghostty_render_state_row_cells_new'),
        rowCellsNext = lib.lookupFunction<Bool Function(Pointer<Void>),
            bool Function(Pointer<Void>)>('ghostty_render_state_row_cells_next'),
        rowCellsGet = lib.lookupFunction<Int32 Function(Pointer<Void>, Int32, Pointer<Void>),
            int Function(Pointer<Void>, int, Pointer<Void>)>(
            'ghostty_render_state_row_cells_get'),
        rowCellsFree = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('ghostty_render_state_row_cells_free'),
        keyEncoderNew = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
            int Function(Pointer<Void>, Pointer<Pointer<Void>>)>('ghostty_key_encoder_new'),
        keyEncoderFree = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('ghostty_key_encoder_free'),
        keyEncoderSetoptFromTerminal = lib.lookupFunction<
            Void Function(Pointer<Void>, Pointer<Void>),
            void Function(Pointer<Void>, Pointer<Void>)>(
            'ghostty_key_encoder_setopt_from_terminal'),
        keyEncoderEncode = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Uint8>, Size, Pointer<Size>),
            int Function(Pointer<Void>, Pointer<Void>, Pointer<Uint8>, int,
                Pointer<Size>)>('ghostty_key_encoder_encode'),
        keyEventNew = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
            int Function(Pointer<Void>, Pointer<Pointer<Void>>)>('ghostty_key_event_new'),
        keyEventFree = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('ghostty_key_event_free'),
        keyEventSetAction = lib.lookupFunction<Void Function(Pointer<Void>, Int32),
            void Function(Pointer<Void>, int)>('ghostty_key_event_set_action'),
        keyEventSetKey = lib.lookupFunction<Void Function(Pointer<Void>, Int32),
            void Function(Pointer<Void>, int)>('ghostty_key_event_set_key'),
        keyEventSetMods = lib.lookupFunction<Void Function(Pointer<Void>, Int32),
            void Function(Pointer<Void>, int)>('ghostty_key_event_set_mods'),
        formatterNew = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>, Pointer<Void>,
                GhosttyFormatterTerminalOptions),
            int Function(Pointer<Void>, Pointer<Pointer<Void>>, Pointer<Void>,
                GhosttyFormatterTerminalOptions)>('ghostty_formatter_terminal_new'),
        formatterFree = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('ghostty_formatter_free'),
        formatterFormatAlloc = lib.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Uint8>>, Pointer<Size>),
            int Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Uint8>>,
                Pointer<Size>)>('ghostty_formatter_format_alloc'),
        free = lib.lookupFunction<Void Function(Pointer<Void>, Pointer<Uint8>, Size),
            void Function(Pointer<Void>, Pointer<Uint8>, int)>('ghostty_free');

  final int Function(Pointer<Void>, Pointer<Pointer<Void>>, GhosttyTerminalOptions)
      terminalNew;
  final void Function(Pointer<Void>) terminalFree;
  final int Function(Pointer<Void>, int, int, int, int) terminalResize;
  final void Function(Pointer<Void>, Pointer<Uint8>, int) terminalVtWrite;
  final int Function(Pointer<Void>, int, Pointer<Void>) terminalGet;
  final void Function(Pointer<Void>, GhosttyTerminalScrollViewport)
      terminalScrollViewport;
  final int Function(Pointer<Void>, Pointer<Pointer<Void>>) renderStateNew;
  final void Function(Pointer<Void>) renderStateFree;
  final int Function(Pointer<Void>, Pointer<Void>) renderStateUpdate;
  final int Function(Pointer<Void>, int, Pointer<Void>) renderStateGet;
  final int Function(Pointer<Void>, Pointer<Pointer<Void>>) rowIteratorNew;
  final void Function(Pointer<Void>) rowIteratorFree;
  final bool Function(Pointer<Void>) rowIteratorNext;
  final int Function(Pointer<Void>, int, Pointer<Void>) rowGet;
  final int Function(Pointer<Void>, Pointer<Pointer<Void>>) rowCellsNew;
  final bool Function(Pointer<Void>) rowCellsNext;
  final int Function(Pointer<Void>, int, Pointer<Void>) rowCellsGet;
  final void Function(Pointer<Void>) rowCellsFree;
  final int Function(Pointer<Void>, Pointer<Pointer<Void>>) keyEncoderNew;
  final void Function(Pointer<Void>) keyEncoderFree;
  final void Function(Pointer<Void>, Pointer<Void>) keyEncoderSetoptFromTerminal;
  final int Function(Pointer<Void>, Pointer<Void>, Pointer<Uint8>, int, Pointer<Size>)
      keyEncoderEncode;
  final int Function(Pointer<Void>, Pointer<Pointer<Void>>) keyEventNew;
  final void Function(Pointer<Void>) keyEventFree;
  final void Function(Pointer<Void>, int) keyEventSetAction;
  final void Function(Pointer<Void>, int) keyEventSetKey;
  final void Function(Pointer<Void>, int) keyEventSetMods;
  final int Function(Pointer<Void>, Pointer<Pointer<Void>>, Pointer<Void>,
      GhosttyFormatterTerminalOptions) formatterNew;
  final void Function(Pointer<Void>) formatterFree;
  final int Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Uint8>>,
      Pointer<Size>) formatterFormatAlloc;
  final void Function(Pointer<Void>, Pointer<Uint8>, int) free;
}
