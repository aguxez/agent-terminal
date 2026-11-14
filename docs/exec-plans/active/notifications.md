# Needs-you notifications (Android and iOS)

Last verified: 2026-11-14

Status: blocked
Owner: unassigned
Final outcome:

## Objective

- Task: an agent that waits on you reaches the phone while the app is closed,
  and simple asks can be answered from the notification, lock screen included.
- Why now: the design is settled (Open Design decision AL, 14 Nov 2026); it
  replaces `docs/DECISIONS.md` 6 ("No phone notifications in the MVP").
- Blocked on: Miguel creating the Firebase project and the APNs key, which
  wait on the app's final name and its Android application id / iOS bundle id
  (today `dev.aguxez.agentterminal`). FCM and APNs registrations are tied to
  those ids, so building against the dev id would be redone.
- Non-goals: notifications for finished agents (never), host-trouble alerts
  (drawn and dropped), custom-drawn notifications, sound or vibration choices
  (the OS's per-channel settings own them).

## Design (Open Design, read-only here)

- Decision AL and step 6 in `specs/flow.md`; screens
  `app/notifications.html?os=android|ios` and `app/settings.html`
  (`// notifications`, `?state=notify-blocked`); the OS-drawn notification
  rules in `design-system/DESIGN.md` §6.
- Kinds, one switch each per phone, all on by default: Approvals, Questions,
  Passwords and codes, Failed turns. Plus Answer while locked, on by default.
- Each OS draws the notification. We supply the title (the specific need when
  the adapter knows it), `<agent> · <workspace> › <tab>`, two lines of question,
  and the needs-you tile as the image.

## Delivery

- **Android:** FCM data messages, high priority. The app decrypts and posts the
  notification itself, so the text and actions stay ours.
- **iOS:** APNs alert with `mutable-content`. A Notification Service Extension
  decrypts the text, attaches the tile image, and sets the category (actions).
  `interruption-level: time-sensitive`. One thread per host.
- **Encryption:** Google and Apple carry only ciphertext. The osewa key is
  Ed25519 (signing), so the phone makes a separate X25519 key for notifications,
  kept in the platform keystore/keychain and readable after first unlock (the
  lock screen needs it). The phone registers `{push token, platform, X25519
  public key, kinds, answer_while_locked}` with the host over the gateway. The
  host seals each payload to that key.
- **Cost:** FCM is no-cost on every Firebase plan; APNs comes with the Apple
  developer account already paid.
- **Credentials:** the FCM service-account JSON and the APNs `.p8` key live in
  Proton Pass and reach the host through the Ansible role (`agent_terminal`) at
  deploy time. Never commit them or put them on a command line.

## Host work (`crates/host`, `crates/proto`)

1. Proto: `RegisterPush { token, platform, key, kinds, answer_while_locked }`
   and `UnregisterPush`, answered by a `PushRegistered` (or `Refused`). A new
   `ClientMsg`: an older host answers `Refused` ("unreadable message") and
   keeps the connection (`serve.rs`, the client loop), so the app reads that
   as "this host has no notifications yet" and Settings says so. The host
   still ships first.
2. Device store: push registrations keyed by the osewa device (enrollment
   name), under `~/.local/state/agent-terminal/`, mode 0600. A forgotten or
   re-paired device drops its registration.
3. Notifier: one task fed by the same `Asked` / resolved / failed-turn events
   the gateway already sends. One notification per pane per episode
   (`state_change_seq`); resolution sends a clear (Android data message, iOS
   background push or replace-by-collapse-id). The text comes from the adapter's
   parsed `Question`; secrets carry only what is needed, never a value.
4. Senders: FCM HTTP v1 (OAuth from the service account) and APNs HTTP/2 (JWT
   from the `.p8`). Bounded retries; drop tokens the services reject as
   unregistered.
5. Phones connected and watching that pane still get the notification (the app
   suppresses it in the foreground); the host does not guess.

## App work (`app/`)

1. Settings `// notifications` section as drawn, the `notify-blocked` row, and
   the Android 13+ permission prompt (asked after pairing, not at launch).
2. Android: `firebase_messaging` for the token and the data messages, one
   channel per kind, `setLargeIcon` with the tile bitmap, actions (Allow, Deny,
   up to 3 short options plus Choose…, `RemoteInput` reply, Type it).
3. Answering from an action: the receiver must connect the gateway in the
   background and send `Answer` with the episode. This is the riskiest part on
   both platforms: libosewa runs through Dart FFI, so the action needs a
   headless Flutter engine (or a minimal native path) that dials osewa, says
   Hello, answers and closes within the OS's background window (iOS gives a few
   seconds). Spike this first.
4. iOS: Notification Service Extension (decrypt, tile attachment, category),
   `UNNotificationCategory` for Approve (Allow / Deny, no
   `authenticationRequired` when Answer while locked is on), text input for
   replies, Type it with `authenticationRequired`. Option rows per question
   stay off until a device test shows the extension can register a category in
   time (decision AL).
5. Deep link: a tap opens Home with the sheet on that pane's question
   (`open=<pane_id>` already exists in the design).

## Order

1. Spike: background answer on Android (headless engine + osewa + Answer) and
   on iOS (action handler time budget). Decide the path before anything else.
2. Host: proto, device store, notifier, FCM sender. Android app. Ship.
3. iOS: APNs sender, extension, categories, device test of per-question
   option rows.
4. Rewrite `docs/DECISIONS.md` 6 in place when the first platform ships.

## Acceptance

- On Miguel's Android phone with the app closed: an approval in a scratch herdr
  session notifies within seconds; Allow from the lock screen sends the answer
  and the notification turns `Sent "Allow"` and clears; answering on the Mac
  clears it too.
- A password prompt never accepts a value from the shade; Type it opens the
  terminal after unlocking.
- Each kind switch stops that kind at the host (checked with the host log of
  sends, which records kind and pane, never text).
- Payloads seen by FCM/APNs are ciphertext (log one raw send body in a test).
- The same on Miguel's iPhone once iOS starts.

## Progress

- 2026-11-14: designed with Miguel; Open Design decision AL written; nothing
  built. Waiting on the app's name, then Firebase and the APNs key.

## Decision Log

- 2026-11-14: FCM + APNs (both no-cost) over a foreground service or
  self-hosted ntfy, because only push reaches iOS and it costs no battery.
- 2026-11-14: Answer while locked on by default, with a switch; passwords
  always open the app.
- 2026-11-14: kinds are Approvals, Questions, Passwords and codes, Failed
  turns; no finished, no host trouble.
- 2026-11-14: option buttons on Android first; iOS after a device test.
