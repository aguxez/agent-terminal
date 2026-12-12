# Needs-you notifications (Android and iOS)

Last verified: 2026-11-26 (real FCM run on an emulator, task #2842)

Status: implementing (Android over FCM shipped in `29ab3d9`; iOS/APNs not started)
Owner: unassigned
Final outcome:

## Objective

- Task: an agent that waits on you reaches the phone while the app is closed,
  and simple asks can be answered from the notification, lock screen included.
- Why now: the design is settled (Open Design decision AL, 14 Nov 2026); it
  replaces `docs/architecture/DECISIONS.md` 6 ("No phone notifications in the MVP").
- Unblocked 25 Nov: Miguel made the Firebase project `redil-7488e` and the
  APNs keys for `com.redil.mobile` (decision 69; it was
  `dev.aguxez.agentterminal`, then briefly `com.redil.app`). They live in
  Proton Pass (vault `agents`, items `FCM Redil` and `APN Redil`), never in
  the repo.
- Non-goals: notifications for finished agents (never), host-trouble alerts
  (drawn and dropped), custom-drawn notifications, sound or vibration choices
  (the OS's per-channel settings own them).

Android release packaging requires `FIREBASE_API_KEY`, `FIREBASE_APP_ID`,
`FIREBASE_SENDER_ID`, and `FIREBASE_PROJECT_ID` as Dart defines. Supply them
with `--dart-define` or `--dart-define-from-file`. Use
`--dart-define=REDIL_ALLOW_NO_FIREBASE=true` only for an offline test release.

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
   name), under `~/.local/state/redil/`, mode 0600. A forgotten or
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
4. Rewrite `docs/architecture/DECISIONS.md` 6 in place when the first platform ships.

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

- 2026-11-14: designed with Miguel; Open Design decision AL written.
- 2026-11-14: built what needs no credentials (branch `notifications`):
  proto (`RegisterPush`, `PushNote`, `PushEnvelope`), host store + notifier +
  seal + outbox sender (`--push-outbox`), app Settings section, notification
  key, opening a sealed note (cross-checked against the host's
  `fixtures/push/sealed.json` and an independent Python opener), registrar,
  and the Android poster with channels, actions and the background answer.
- 2026-11-14: spike passed on an emulator, against a scratch herdr session
  and test host: a real Hermes approval was sealed by the host with no
  client connected (outbox file held no plaintext), opened, posted, and
  Deny tapped from the shade with the app process dead. The tap
  cold-started the process, osewa linked in ~550 ms, the host resolved the
  question in ~740 ms, and Hermes reported the denial.
- 2026-11-25 (goal #1488): main had moved 101 commits (several hosts,
  sessions, channels, `redil`, herdr-core), and a dry merge of the branch
  conflicted in ~30 files. The branch is carried onto main as
  `notifications-rebase` (its merge commits flattened, the commits main
  already had dropped). The host fits main's runtime and sessions: one `Push`
  for every session a host serves, and the notifier runs for the session the
  host was started for only. Not yet re-measured on the merged build: the
  background answer, which reads only the first paired host, so several hosts
  (decision 51) still break it.
- 2026-11-25 (goal #1488, task #1505): finished on `notify-finish`.
  - Several hosts and sessions: a note names its host and session, and the
    notification id, inbox key and tap payload carry both. The shade's
    answer reads every paired host and answers on the one the note names, in
    its session. The registrar remembers per host: the open host over its
    live link, the others over a short link of their own. A tapped note opens
    its host and session first.
  - The review's three items: a registration carries the pairing's osewa key
    and is dropped when its line leaves the devices file; sealed notes carry
    host, session and the second they were sealed, and the inbox drops one
    older than 10 minutes or 2 minutes ahead; sends run on one bounded queue
    off the event path.
  - FCM: `push/fcm.rs` is the HTTP v1 sender behind the sender trait
    (`--fcm-service-account <json>`, tested against a stand-in for both
    Google endpoints; it can run beside the outbox). The app's
    `firebase_messaging` (held at 16, see the commit) is the token source and
    data-message receiver, configured by `--dart-define` at build time, with
    no Firebase file committed. A background isolate asks the shade for the
    pane's episode, since it did not post the note itself.
  - Measured on an x86_64 emulator (own AVD, scratch herdr session, host with
    `--device-name-prefix at-dev-`, a stand-in `hermes` printing the TUI
    approval fixture): the host wrote the sealed note 5.1 s after the
    approval appeared (1.5 s of that is the settle); with the app process
    killed (`am kill`), tapping Deny in the shade answered in 852 ms (osewa
    link 471 ms), the pane resolved and the host sent the resolution.
    Not measured: a real FCM delivery (no Firebase project yet), a real
    Hermes turn, a second host paired at once, and iOS.
- 2026-11-25 (goal #1488, task #1697): the redraw's answers built on
  branch `design-1697`, but per-host switches (below). Host: a Holds kind and `Held` / `HoldLifted` /
  `GoalFailed` notes; the notifier diffs each channel's cached held and
  failed tasks and reads the channel's log only when they move; a channel
  seen for the first time primes its failed goals; board agents by profile;
  one thread per host and session (`devbox [ pi ]`). App: Resume and an
  inline Reply (posted to the task's thread with `resume`) from the
  background isolate, a tap opens the channel at the task, `#30 failed`,
  the header `devbox [ pi ]` with the agent's line leading the message, the
  greyed Sent tile, Settings' Channel holds row.
  - Miguel, 25 Nov 2026: "only a single host for now, keep it simple".
    Settings has no `// hosts` section (the redraw's per-host switches are
    not built), and the host notifies only from the session it was started
    for. Revisit when a second host is in daily use.
  - Open: the app still numbers board agents (`hermes 01`) until the
    profile-naming build (#697) lands, so the shade's `hermes-8` and the
    sheet's name differ until then.
  - Not measured on a device: a hold's Reply and Resume from the shade, and
    a goal failing live; both are unit-tested end to end against a gateway.
- 2026-11-26 (goal #1488, task #2842): the Acceptance list run through real
  FCM (project `redil-7488e`, release x86_64 build on an emulator, a scratch
  herdr session with a stand-in `hermes` drawing the captured TUI fixtures, a
  scratch board and core for holds). With the app process dead (`am kill`
  first): an approval reached the shade 3-4 s after the screen drew it; Allow
  and Deny from the shade answered in 560-680 ms (link ~520 ms), also with the
  screen locked behind a PIN; the note turned `Sent "Allow". hermes is working
  again.` and cleared; a password prompt posted only `Type it` (hidden on the
  lock screen), and Type it opened that pane's sheet; Approvals off removed
  that kind from the registration and the host sent no approval (24 before and
  after) while Passwords still went; a failed turn, a question (`Choose…`), a
  hold's Resume (task back to `ready`) and inline Reply (`blue` posted into the
  task's thread, hold lifted) and a failed goal (`#13 failed`, tap opens the
  channel) all landed. The outbox record of each send holds `v`, `epk`, `nonce`
  and `ct` only; no marker of any prompt text appears in any of 43 files, and
  neither a push token nor service-account material appears in the host,
  osewa, board or logcat logs.
  Four bugs only a real device showed, fixed on this branch:
  - A release build threw `invalid_icon` at start: resource shrinking removed
    `ic_notify`, which the plugin finds by name (`res/raw/keep.xml`).
  - The plugin returns no payload for a posted note, so a process woken by a
    push could not read which episode the shade shows, and an answer given on
    the Mac left the note up. The episode now rides in the note's tag
    (`test/notify_poster_test.dart` drives the real poster over a stand-in
    for the plugin's channel).
  - A tap that cold-started the app raced `boot()`: no hosts were loaded yet,
    so `showNoteOrigin` dropped it and Home opened instead of the sheet.
  - Hermes puts the command in its question's text, and the expanded note
    added it again.
  Not verified: a real Hermes turn (a stand-in drew the screens), a second
  host paired at once, iOS.
- 26 Nov (#2857): the host forgets a phone FCM calls dead (host item 4). The
  sender answers `Gone` for FCM's `UNREGISTERED` (404) or a 400 that names
  the registration token, and the send queue drops that registration from
  `push.json` only while it still holds that token, so a phone that
  registered again since stays. Any other refusal (5xx, a bad message, a
  sender-id mismatch, an expired access token) keeps the phone. The log names
  the key's fingerprint, never the token. Tested against a stand-in for
  Google and in the queue; not seen against Google itself.
- 2026-11-28 (goal #5061, task #5078): every board event that needs the person,
  checked end to end and pinned by tests (`serve.rs` `board_events`, `notify.rs`,
  `app/test/notify_board_test.dart`). Fixed:
  - A goal whose lead did not start is a fact only the host holds (the board
    still has the goal ready), so the channel's marks never moved and no phone
    heard of it. It now marks the channel, and `GoalFailed` follows.
  - A phone that registered, or switched Holds or Failed on, after a hold opened
    never heard of it, and a failure that happened while nobody listened read as
    new when someone did. The board is now read again, as for a first look, when
    a phone gains a switch: it hears the holds still open and primes the failures
    already there. Nobody listening forgets what was seen.
  - A goal that fails while on hold shared one notification id with its hold, so
    a late lift cleared the failure. A failed goal has its own id now.
  Already right: hold and goal-hold notes, the lift's clear, a parked hard-line
  question staying silent until the check-back unparks it, per-phone kind
  filters inside the notifier, channel ids equal to `NotifyKind::as_str`,
  collapse ids per host, session, channel and task, and a tap opening the
  channel at the task.
- Next: Miguel's Firebase project (then a run through Google), then iOS.

## Found in the spike (to settle before shipping)

- Hermes TUI approvals reached the host as a four-option `Choose` (Allow
  once, Allow this session, Always allow, Deny), so under the 3-button rule
  they got only `Choose…` in the shade, and the host filed them as
  Questions, not Approvals. Fixed on main (Open Design decision AM): Hermes,
  Claude Code and Codex read approvals through `at_harness::approval::Approval`,
  so all three get Allow / Deny in the shade and the other ways to allow
  folded behind **More ways to allow** in the app.
- Fixed: herdr's status flickers while Hermes draws an approval (the host
  sent asked → resolved → asked, two episodes, within 0.4 s), and after an
  answer the host reads the answered screen once more (resolved → asked →
  resolved, same episode). `crates/host/src/push/settle.rs` holds an ask
  for 1.5 s, replaces a notification whose question comes back under a new
  episode, and drops a repeat of the same episode; the notification id is
  per pane. Live: one ask and one clear for a denied Hermes approval.
- Android adds its own "Open link" smart action when the text holds a URL;
  `flutter_local_notifications` has no switch for
  `setAllowSystemGeneratedContextualActions(false)`.
- `am force-stop` clears an app's notifications; test with `am kill` from
  the background, which is what the OS does.
- The "Sent" update drops the subtitle and the tile; OD frame 2 keeps the
  subtitle and greys the tile.
- The needs-you tile is drawn at post time from the SVG logos
  (`app/lib/notify/tile.dart`); the `//` small icon and the app name are
  placeholders until the logo and name are chosen.
- Wired at startup (no Firebase needed): the poster, channels and the
  background answer handler; the Android 13+ permission, asked after
  pairing; a tapped note opens Home on that pane's sheet; Answer while
  locked re-posts waiting notes. `NotifyInbox.receive` is the one call the
  FCM/APNs receiver makes; nothing calls it until Firebase lands.
- The review of PR #56 named three items, all closed on `notify-finish`:
  registrations bound to the enrolled device, freshness in sealed notes,
  and sends off the event path.

## Decision Log

- 2026-11-14: FCM + APNs (both no-cost) over a foreground service or
  self-hosted ntfy, because only push reaches iOS and it costs no battery.
- 2026-11-14: Answer while locked on by default, with a switch; passwords
  always open the app.
- 2026-11-14: kinds are Approvals, Questions, Passwords and codes, Failed
  turns; no finished, no host trouble.
- 2026-11-14: option buttons on Android first; iOS after a device test.
- 2026-11-14: Answer while locked off is enforced at post time (no answer
  buttons), since the plugin has no per-action authentication flag.
- 2026-11-14: the host notifies off its own events and failure scans, so
  it works with no gateway client; registrations persist in
  `push.json` (0600) keyed by the phone's X25519 key.
- 2026-11-25 (task #1499, Miguel's yes to the review sheet, Telegram 10474,
  answers 1a–6a; Open Design `notifications.html?os=android-review|ios-review`,
  `settings.html?state=notify-review`):
  - Channel holds notify, as a fifth kind with its own switch:
    `<harness> needs you`, subtitle `hermes-8 · nails › #6`, the hold's
    question, Reply (inline, posted to the task's thread, lifts the hold) and
    Resume. A tap opens the channel at the hold. A goal on hold for you is the
    same note under `#23`; a lead that only talks doesn't notify. A goal that
    fails (or whose lead didn't start) notifies under Failed turns as
    `#30 failed` with the board's reason; a closed goal never notifies.
    Replaces decision 53's "holds do not notify".
  - One group (Android) / thread (iOS) per host and session, named
    `devbox [ pi ]`; a tap opens that host and session first.
  - The title keeps the harness; subtitle and group summary name the agent:
    board profile (`hermes-8`), else numbered (`claude 01`).
  - All four harnesses share the shapes; an approval with more ways to allow
    shows only Allow / Deny in the shade (AM).
  - Settings: Approvals, Questions, Channel holds, Passwords and codes, Failed
    turns (also failed goals), Answer while locked (names holds), then
    `// hosts` with a switch per paired host; a host answering `Refused`
    reads `not yet` · `This host can't send notifications yet. Update redil there.`
  - The build follows AL on the Sent update (keeps the subtitle, greys the
    tile); Android's own Open link action stays.
  - Firebase is in (25 Nov, #2151, #2164): project `redil-7488e`, app id
    `com.redil.mobile` (`com.redil.app` was taken on iOS). Left: the key on
    the host through the Ansible role `redil` once this merges, and a real
    delivery through Google (#1507). APNs after Android.
- 2026-12-12: a finished goal notifies (goal #17042, Open Design CT),
  amending "no finished": agents still don't. The settings file keeps what is
  off (`notify_off`), so a new kind starts on.
- 2026-12-12: Android's "Voice on" ongoing notification has no switch:
  Android requires it for a foreground service, and turning voice off
  removes it.
