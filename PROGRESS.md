# wp-flutter progress

## Done
- Scaffolded `app/` (Flutter 3.50, Android+iOS, applicationId dev.aguxez.agentterminal, minSdk 26,
  label "Agent Terminal", `agentterminal://pair` intent filter, singleTask).
- `tool/gen_tokens.dart` generates `lib/design/tokens.dart` from the Open Design tokens.css (67 tokens).
- Geist/GeistMono bundled; hermes/claude/codex/opencode/pi logos copied from Open Design + a generic mark.
- `lib/proto`: typed models for every ServerMsg/ClientMsg/PairCode/PairRequest/PairResponse, PairLink
  encode/decode. `test/proto_test.dart`: 31 tests, every fixtures/proto/messages.jsonl line round-trips.

## Next
- state reducer, gateway client, pairing service, screens, goldens, apk.

## Notes
- `packages/at_native/pubspec.yaml` is created locally (untracked) so `pub get` can resolve the path
  dependency before wp-native lands; not committed.
