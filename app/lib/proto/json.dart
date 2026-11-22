import 'dart:convert';

/// The single place JSON becomes typed. Nothing above this line sees a `dynamic`.
Map<String, Object?> jsonObject(String source) =>
    jsonDecode(source) as Map<String, Object?>;

/// One message per line on the gateway socket.
String encodeLine(Map<String, Object?> json) => '${jsonEncode(json)}\n';

/// Helpers for the JSON boundary: typed reads that throw a [FormatException]
/// naming the field instead of letting a wrong type through as `dynamic`.

String jsonStr(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v is! String) throw FormatException('$key: expected a string', jsonEncode(m));
  return v;
}

String? jsonOptStr(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v == null || v is String) return v as String?;
  throw FormatException('$key: expected a string or null', jsonEncode(m));
}

int jsonInt(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v is! int) throw FormatException('$key: expected an int', jsonEncode(m));
  return v;
}

int? jsonOptInt(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v == null || v is int) return v as int?;
  throw FormatException('$key: expected an int or null', jsonEncode(m));
}

bool jsonBool(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v is! bool) throw FormatException('$key: expected a bool', jsonEncode(m));
  return v;
}

Map<String, Object?> jsonMap(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v is! Map<String, Object?>) {
    throw FormatException('$key: expected an object', jsonEncode(m));
  }
  return v;
}

Map<String, Object?>? jsonOptMap(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v == null) return null;
  if (v is! Map<String, Object?>) {
    throw FormatException('$key: expected an object or null', jsonEncode(m));
  }
  return v;
}

List<Object?> jsonList(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v is! List<Object?>) throw FormatException('$key: expected a list', jsonEncode(m));
  return v;
}

List<String> jsonStrList(Map<String, Object?> m, String key) => jsonList(m, key).map((e) {
      if (e is! String) throw FormatException('$key: expected strings', jsonEncode(m));
      return e;
    }).toList(growable: false);

List<Map<String, Object?>> jsonObjectList(Map<String, Object?> m, String key) =>
    jsonList(m, key).map((e) {
      if (e is! Map<String, Object?>) {
        throw FormatException('$key: expected objects', jsonEncode(m));
      }
      return e;
    }).toList(growable: false);

/// A list the host leaves out when it is empty.
List<String> jsonOptStrList(Map<String, Object?> m, String key) =>
    m[key] == null ? const [] : jsonStrList(m, key);

List<Map<String, Object?>> jsonOptObjectList(Map<String, Object?> m, String key) =>
    m[key] == null ? const [] : jsonObjectList(m, key);
