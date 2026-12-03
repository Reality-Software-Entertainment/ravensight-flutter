# Changelog

## 0.3.0 - 2026-12-03

### Added

- README: a macOS app (sandboxed by default) needs `com.apple.security.network.client` for the pause hook's loopback connection; checked with Kite Run, the platform's Flutter fixture, built with `flutter build macos --release` and played through `desktop_driver`.

- Playtest pause hook: a Ravensight playtest of a desktop build can pause
  the game between the playtester's decisions, slow it down or run it for
  an exact stretch of game time. The game registers
  `Ravensight.setPlaytestTimeHandler` (or reads
  `Ravensight.playtestTimeScale` each frame); without a handler the
  playtest is told the game cannot pause and plays it in real time. It
  starts only when the playtest launched the game with its three
  variables, on Windows, macOS or Linux, connects only to `127.0.0.1`,
  proves both sides with a challenge and response so the launch secret is
  never sent, always resumes on its own, and sends nothing to Ravensight.
  `playtestControl: false` switches it off. The core and the channel are in
  `ravensight_core` (`package:ravensight_core/playtest_io.dart` for the
  socket), checked against the shared pause hook vectors.
- Pause hook: a timed out pause and a lost playtest end the pause even when
  the game's handler refuses or throws, and the `auto_resumed` notice says
  `handler_refused`. Without a handler the hello says `pause_mode: "none"`
  (`playtestHelloMode` in `ravensight_core`, checked against the shared
  hello modes).
- Pause hook: an opt-in 3D view for the playtest.
  `Ravensight.setPlaytestViewProvider` registers a function that returns
  the camera, the player and the level bounds as a map in metres with Y up
  (or null for no view right now). With a time handler the hello offers
  `view3d`, and a `state` request with `view3d: true` answers the view,
  checked, rounded and capped (`encodePlaytestView3d` in
  `ravensight_core`), or null when the provider has none or throws. Read
  only by the playtest on the same machine that launched the game; nothing
  is sent to Ravensight. Checked against the `view3d` section of the shared
  pause hook vectors.
- Pause hook: game frames for the playtest.
  `Ravensight.setPlaytestFrameProvider` registers a function that returns
  the game's current frame as a `PlaytestFrame` (the PNG's width, height
  and bytes) or null, at once or as a `Future`, for example from a
  `RepaintBoundary`. With a time handler the hello offers `frame`, and the
  playtest sees the game through those frames, sent in pieces of 36,864
  bytes, so it needs no screen capture permission. A provider that gives
  nothing, throws, gives an image over the limits or nothing within 2,000
  ms answers no frame. Read only by the playtest on the same machine that
  launched the game; nothing is sent to Ravensight. Checked against the
  `frame` section of the shared pause hook vectors.
- Pause hook: `Ravensight.playtestViewFrames`, a ready-made frame
  provider. It waits for the next frame Flutter draws and sends the app's
  whole window at its pixel size (the window's size times its device pixel
  ratio) as a PNG, or no frame before anything is drawn. Register it with
  `Ravensight.setPlaytestFrameProvider(Ravensight.playtestViewFrames)`.

### Fixed

- The Flutter package's own code is now checked with `flutter analyze`
  and `flutter test` (Flutter 3.50.1); the analysis skips build folders.

## 0.2.1 - 2026-11-29

### Changed

- Scrub contract version 8 (it was version 6). Automatic captures are
  scrubbed on the device with exactly the server's rules, checked against
  the shared test cases:
  - A run of 32 or more letters, digits and `+ / = _ -` becomes `[token]`
    with or without a digit, unless it is a function name made of words in
    a call or after `.` or `::`, or a file path (it starts with `/` or ends
    in a file extension, and every folder is made of words under 32
    characters). A digit-free secret, mixed case, base64 or words joined by
    `_` or `-`, is caught, quoted or not. A long name with no call or
    member place, a relative folder with no extension and a request path
    after a host name now become `[token]` too: scrubbing wins on doubt.
  - A URL loses any `user:password@` up to the last `@`, and its query
    and fragment no longer stop at `(` or `)`. A last pass, after every
    other rule, finds a URL wherever its scheme starts (`1.https://...`, a
    scheme joined to letters outside ASCII, a URL inside another URL's
    path), so it only ever removes more. A space character is never part
    of a scheme.
  - IPv6 short forms become `[ip]`, including one that ends in an IPv4
    address (`::ffff:1.2.3.4`).
    That rule runs after the long-run rule, so it never starts inside a
    secret and leaves part of it behind.
  - A Windows home folder is found after any character, and a home folder
    name may be empty, as on the server.
  - An email address glued right after a scrubbed one (`a@b.com_c@d.com`,
    `a@b.com+c@d.com`) becomes `[email]` too, in a pass after the other
    token rules, so it never keeps text they scrub.
  - JWT-shaped strings use the server's pattern, skipping a segment once
    it fails there, so `-eyJ-eyJ-eyJ...` no longer takes quadratic time.
  - Every rule runs in time linear in its input; the tests scrub 51
    adversarial 100,000 character lines, each within 3 seconds.

## 0.2.0 - 2026-11-19

Identify needs a Ravensight server with `POST /identify` and `identify.salt`
on the session answer; until then identify sends nothing.

### Added

- `Ravensight.identify(accountId)`, `Ravensight.resetIdentity()` and
  `Ravensight.isIdentified` for games with their own login. Only a salted
  hash of the id (`accountHash`, HMAC-SHA256 keyed with the game's salt from
  the session answer) is sent, with the session token, once per session; the
  raw id is never sent or saved and is held in memory only until the salt is
  known. The hash is saved beside the device id (`ravensight_identity` in
  the browser's storage). An id that is empty, over 256 bytes of UTF-8 or
  contains `@` is refused: `false` and one warning with the reason, never a
  throw. A different account first resets the identity, which also switches
  to a fresh device id; `resetDeviceId()` alone keeps it. A failed or
  refused request is tried again at the next session, never in a loop, and
  two `no_session` answers in a row stop it until `resetIdentity()`.
  Without a key or before an opt-in yes nothing is saved or sent, and
  opting out deletes the saved hash.
- `Ravensight.setCampaignLink(linkId)` passes a Ravensight campaign link on
  from an app's own deep link handling. A link id (24 hex characters, sent
  lowercased) goes as `campaignLink` on the next session the SDK opens, and
  is cleared only when that session answers with a token. Returns `true`,
  or `false` and one warning naming `invalid_link`. Memory only, with the
  same consent and key rules as everything else. On the web the SDK reads
  `rs_link` from the page address once, at `init`.

### Changed

- The README marks the SDK as a preview (not yet verified inside a Flutter
  app; tested with `dart test` and `flutter test` in CI) and installs it as
  a git dependency on the public repository at tag `v0.2.0`; nothing is
  published to a package registry. CI runs nightly on weekdays and on
  demand instead of on every push, and a pre-push hook in `.githooks` runs
  the tests first.
- `resetDeviceId()` ignores a session answer still in flight for the old
  id, and before the opt-in yes it forgets the old id without making a new
  one.

## 0.1.0 - 2026-11-06

### Added

- First release, version 0.1.0: `ravensight` for Flutter and its pure Dart
  core, `ravensight_core`.
- Delivery contract: queue format 2 with origins, saved atomically per key,
  500 events and 89 days; `rs_event_id` on every event; the response table,
  backoff from 10 seconds doubling to 300 with jitter, `Retry-After` exact;
  gzip at 1,024 bytes on native platforms; HMAC-SHA256 signatures.
- Error capture through `FlutterError.onError` and
  `PlatformDispatcher.onError`, chained, scrubbed (scrub vectors version 6)
  and capped; the shared error queue rules.
- Typed events, ads with micros, attribution once per install, remote config
  with exposure tags, feedback.
- The mobile background rule and a desktop quit hook.
