import 'dart:async';

import 'package:agent_terminal/notify/registrar.dart';

/// A push token that can rotate, as FCM does on a reinstall.
final class FakePushToken implements PushTokenSource {
  FakePushToken(this._value);

  String? _value;
  final _refreshed = StreamController<String>.broadcast();

  @override
  Future<String?> token() async => _value;

  @override
  Stream<String> get refreshes => _refreshed.stream;

  void rotate(String next) {
    _value = next;
    _refreshed.add(next);
  }
}
