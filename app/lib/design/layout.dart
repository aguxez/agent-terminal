import 'package:flutter/widgets.dart';

import 'tokens.dart';

// Window size classes (OD decision BD), Material 3's bands.
//
// The app lays itself out to the window it is in: a phone stays a phone, a
// medium window gets one column, and an expanded window puts a sheet beside
// the content instead of over it. Numbers come from tokens.css; this file is
// the one place that turns a width into a decision.

/// Below this the window is a phone.
const double atMediumMin = 600;

/// At and above this a sheet docks beside the content.
const double atExpandedMin = 840;

/// Height a window needs before anything docks beside the content: a phone in
/// landscape is 1040 x 480 (expanded width, compact height), and Android's own
/// guidance is that two panes are not practical there, since the keyboard alone
/// leaves 200 of 480. Below this the sheet stays a sheet.
const double atDockMinHeight = 600;

/// Whether a window has room to put a pane beside its content (decision BD).
bool atDocksBeside(double width, double height) => width >= atExpandedMin && height >= atDockMinHeight;

/// The width a docked pane takes on an expanded window: a share of the window,
/// held between [AtSizes.paneWMin] and [AtSizes.paneW] so the content beside it
/// keeps a readable measure (627→320, 1003→401, 1203→480).
double atPaneWidth(double windowWidth) =>
    (windowWidth * AtSizes.paneFrac).clamp(AtSizes.paneWMin, AtSizes.paneW);

/// At and above this, wide and tall enough, the app is a desk of three regions
/// (decision CQ), a fourth class above the expanded one.
const double atDesktopMinWidth = 1024;

/// A shorter window shows the phone app, whatever its width.
const double atDesktopMinHeight = 600;

/// From here the desk's rail starts full instead of collapsed to marks.
const double atDesktopRoomyMin = 1280;

bool atIsDesktop(double width, double height) => width >= atDesktopMinWidth && height >= atDesktopMinHeight;

bool atIsDesktopRoomy(double width) => width >= atDesktopRoomyMin;

/// The desk's right pane before anyone drags its seam.
double atDeskDefaultPaneWidth(double windowWidth) => (windowWidth * 0.34).clamp(400.0, 560.0);

/// The width a single column may take on a medium window, centred.
double atColumnMax(double windowWidth) => windowWidth < AtSizes.colMax ? windowWidth : AtSizes.colMax;

/// One column on a medium window (decision BD): the screen keeps its own layout,
/// capped at [AtSizes.colMax] and centred, rail and foot included. Compact and
/// expanded pass straight through; a sheet beside the content is the pane's job.
/// Says what is under it already stands in a column of its own, as the canvas
/// does beside a docked goal.
class AtOwnColumn extends InheritedWidget {
  const AtOwnColumn({super.key, required this.own, required super.child});

  final bool own;

  static bool of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AtOwnColumn>()?.own ?? false;

  @override
  bool updateShouldNotify(AtOwnColumn old) => old.own != own;
}

class AtColumn extends StatelessWidget {
  const AtColumn({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    // One column on a medium window, and also on a window too short to dock a
    // pane in: a phone in landscape is expanded width, and still one column.
    final capped = !AtOwnColumn.of(context) && size.width >= atMediumMin && !atDocksBeside(size.width, size.height);
    // One shape at every width: a window that changes class keeps what is under it.
    return Center(
      child: ConstrainedBox(
        constraints: capped ? const BoxConstraints(maxWidth: AtSizes.colMax) : const BoxConstraints.expand(),
        child: child,
      ),
    );
  }
}
