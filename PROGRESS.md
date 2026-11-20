# PROGRESS: tablet windows (decision BD)

Plan: docs/exec-plans/active/tablet-layouts.md (merged, cfdf5f0). Design: OD decision BD.

1. [x] tokens + AtWindow helper: gen_tokens knows edge-seam/col-max/pane-w/pane-w-min/pane-frac (%),
       tokens.dart hand-added to match; generator parity proved by writing to /tmp and diffing
       (only reverseEaseOut/reverseDrawer/FlippedCurve differ, as documented). flutter analyze clean,
       test/design/layout_test.dart 5/5 (bands 599/600/839/840, pane 627->320, 1003->401.2, 1203->480,
       column cap, context.atWindow).
2. [ ] medium 600-839: cap Home rows and the zen log at 720, centre; sheet constraints on the column
3. [ ] expanded: Home/Settings sheets as right-hand panes at atPaneWidth, body padded, no scrim/handle
4. [ ] expanded terminal: switcher pane open by default, no Close, header toggle
5. [ ] message block: hug + min(78%, 480) cap
