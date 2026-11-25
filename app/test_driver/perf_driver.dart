import 'dart:convert';
import 'dart:io';

import 'package:integration_test/integration_test_driver.dart';

/// Prints the frame numbers the benchmark collected (`scripts/perf.sh`) and
/// keeps them as JSON under `build/perf/` for a comparison between runs.
Future<void> main() => integrationDriver(
      responseDataCallback: (data) async {
        if (data == null) return;
        final out = File('build/perf/long_log.json')..createSync(recursive: true);
        out.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(data));
      },
    );
