# Changelog

## 0.3.0 - 2026-12-03

- Released with ravensight 0.3.0. See the CHANGELOG.md at the root of the repository.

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

- `RavensightCore.identify(accountId)` (null when accepted, else `empty`,
  `too_long` or `looks_like_email`), `resetIdentity()` and `isIdentified`,
  with the pure helpers `identifyRefusal` and `identifyAccountHash`
  (HMAC-SHA256 from `package:crypto`). The hash and its salt are saved as
  `identity` beside the device id and sent once per session as
  `POST /api/v1/identify`, never through the event queue. Tested against
  the identify vectors, version 2.
- `RavensightCore.setCampaignLink(linkId)`, `campaignLink` and the pure
  `campaignLinkId`: the link goes lowercased as `campaignLink` on the next
  session request and is cleared only by a session answer with a token.

### Changed

- Nightly and on-demand CI, the pre-push hook and the preview README, as in
  the `ravensight` package.
- `resetDeviceId()` ignores a session answer still in flight for the old
  id, and before the opt-in yes it forgets the old id without making a new
  one. Without a key it does nothing.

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
