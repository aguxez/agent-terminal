import 'package:agent_terminal/design/tokens.dart';
import 'package:material_ui/material_ui.dart';

/// The app's own frame around a screen under test: the same theme, background
/// and type the app builds, and reduced motion where a test asks for it.
Widget frame(Widget child, {bool still = false}) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      builder: still
          ? (context, app) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: app!,
              )
          : null,
      home: Material(color: AtColors.bg, child: child),
    );
