// The on-device scrub for automatic error captures: the same rules, in the
// same order, as the server (docs/errors/CONTRACT.md, "Scrub", and its
// reference src/services/errorScrub.js), checked against the shared
// scrub-vectors.json (contract version 8), timing cases included.
//
// In order:
//  1. A URL (version 7's rule: the scheme starts with an ASCII letter that
//     does not follow a letter, digit, `+`, `.` or `-`) loses any
//     `user:password@` (up to the last `@` before the path), its query and
//     its fragment. A `(` or `)` does not end the query.
//  2. `Bearer <token>`, a JWT-shaped string and a `gt_` key become `[token]`.
//  3. An email address becomes `[email]`.
//  4. `C:\Users\<name>`, `C:\Documents and Settings\<name>` (either slash,
//     after any character), `/Users/<name>` and `/home/<name>` become `~`.
//     The name is the whole folder, spaces included, and may be empty.
//  5. IPv4, then IPv6 in full or compressed with `::` when it has a digit
//     become `[ip]`. Every boundary is an ASCII word boundary.
//  6. A run of 32 or more characters from `[A-Za-z0-9+/=_-]` becomes
//     `[token]` unless it is a name or a path (contract 7). Scrubbing wins
//     on doubt: the keep rules only narrow.
//  6a. A short IPv6 form ending in an IPv4 address (`::ffff:1.2.3.4`)
//     becomes `[ip]`, after the long runs so it never starts inside one.
//  7. Last (contract 8): every `://` again, with the scheme the whole word
//     before it (possibly empty), from a boundary where ASCII letters,
//     digits, `_`, `+`, `.`, `-` and every character outside ASCII are word
//     characters: first any userinfo, then the query and fragment. So
//     `1.https://` and `éhttps://` lose their query too. It only removes
//     more than version 7 did.
//
// `\s` is the ECMAScript set, the server's.
// Every rule is linear in its input: a pattern that starts with a repeated
// class has a lookbehind for that class, so a match is tried only where a
// run starts.

final RegExp _urlQuery = RegExp(r'''(?<![a-z0-9+.-])([a-z][a-z0-9+.-]*://)(?:[^\s/?#'"<>]*@)?([^\s?#'"<>]*)(?:[?#][^\s'"<>]*)?''', caseSensitive: false);
// Contract 8's last URL passes, after the long runs, so they only ever
// remove more than version 7 did. The scheme word may be empty; it never
// holds whitespace, inside ASCII or out.
final RegExp _urlUserinfo = RegExp(r'''(?<!(?:[A-Za-z0-9_+.\-]|(?!\s)[\u0080-\uFFFF]))((?:[A-Za-z0-9_+.\-]|(?!\s)[\u0080-\uFFFF])*://)[^\s/?#'"<>]*@''');
final RegExp _urlQueryLast = RegExp(r'''(?<!(?:[A-Za-z0-9_+.\-]|(?!\s)[\u0080-\uFFFF]))((?:[A-Za-z0-9_+.\-]|(?!\s)[\u0080-\uFFFF])*://)([^\s?#'"<>]*)(?:[?#][^\s'"<>]*)?''');
final RegExp _bearer = RegExp(r'\bBearer\s+[A-Za-z0-9\-._~+/]+=*', caseSensitive: false);
// A JWT starts at `eyJ` after an ASCII word boundary. Version 7's pattern is
// tried in place at each start; when it fails, the rest of that
// [A-Za-z0-9_-] segment is skipped (every later start in it fails the same
// way), so `-eyJ-eyJ-eyJ...` is linear (contract 8), with the same output.
final RegExp _jwtStart = RegExp(r'\beyJ');
final RegExp _jwtAt = RegExp(r'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*');
final RegExp _segmentRest = RegExp(r'[A-Za-z0-9_-]*');

String _replaceJwts(String text) {
  final out = StringBuffer();
  var copied = 0;
  var from = 0;
  while (from <= text.length) {
    final starts = _jwtStart.allMatches(text, from).iterator;
    if (!starts.moveNext()) break;
    final found = starts.current.start;
    final jwt = _jwtAt.matchAsPrefix(text, found);
    if (jwt != null) {
      out
        ..write(text.substring(copied, found))
        ..write('[token]');
      copied = from = jwt.end;
    } else {
      from = _segmentRest.matchAsPrefix(text, found)!.end;
    }
  }
  if (copied == 0) return text;
  out.write(text.substring(copied));
  return out.toString();
}
final RegExp _gtKey = RegExp(r'\bgt_[A-Za-z0-9_]+');
final RegExp _email = RegExp(r'(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}');
// Contract 8: an address glued right after an `[email]` (`a@b.com_c@d.com`
// is `[email]_c@d.com` after the email rule) becomes `[email]` too, as many
// times in a row as one is found. A pass after the long runs, so it never
// takes text an earlier rule would have scrubbed differently; it starts only
// at an `[email]`, so it is linear.
final RegExp _emailAt = RegExp(r'[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}');

String _replaceGluedEmails(String text) {
  final out = StringBuffer();
  var copied = 0;
  for (var at = text.indexOf('[email]'); at != -1; at = text.indexOf('[email]', at)) {
    var end = at + 7;
    var glued = 0;
    for (var m = _emailAt.matchAsPrefix(text, end); m != null; m = _emailAt.matchAsPrefix(text, end)) {
      glued++;
      end = m.end;
    }
    if (glued > 0) {
      out
        ..write(text.substring(copied, at))
        ..write('[email]' * (glued + 1));
      copied = end;
    }
    at = end;
  }
  if (copied == 0) return text;
  out.write(text.substring(copied));
  return out.toString();
}
final RegExp _homeUnix = RegExp(r'''/(?:Users|home)/[^/\\'"<>:\r\n]*''');
// No `\b` before the drive letter: `1C:\Users\ann` loses `ann` too.
final RegExp _homeWindows = RegExp(r'''[A-Za-z]:[\\/](?:Users|Documents and Settings)[\\/][^/\\'"<>:\r\n]*''', caseSensitive: false);
final RegExp _ipv4 = RegExp(r'\b(?:\d{1,3}\.){3}\d{1,3}\b');
final RegExp _ipv6Full = RegExp(r'\b(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}\b', caseSensitive: false);
final RegExp _ipv6Short = RegExp(r'(?:\b[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})?::(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6}\b)?', caseSensitive: false);
// A short form that ends in an IPv4 address (`::ffff:1.2.3.4`, already
// `::ffff:[ip]` here): a run of hex digits and colons holding `::`.
final RegExp _ipv6Mapped = RegExp(r'(?<![0-9A-Fa-f:])[0-9A-Fa-f:]*:\[ip\]');
final RegExp _longRun = RegExp(r'(?<![A-Za-z0-9+/=_-])[A-Za-z0-9+/=_-]{32,}');
final RegExp _digit = RegExp(r'\d');

// A word part: lowercase, CamelCase or an acronym of 1 to 6 capitals or
// digits, always under 32 characters. Its digits are one run of at most 4
// at its end, and an acronym with a capital and a digit is at most 3.
final List<RegExp> _wordParts = [
  RegExp(r'^[a-z0-9]+$'),
  RegExp(r'^[A-Z][a-z0-9]*(?:[A-Z][a-z0-9]+)*$'),
  RegExp(r'^[A-Z0-9]{1,6}$'),
];
final RegExp _acronym = _wordParts[2];
final RegExp _trailingNumber = RegExp(r'^[^0-9]*[0-9]{0,4}$');
final RegExp _capital = RegExp(r'[A-Z]');
final RegExp _separator = RegExp(r'[_-]');
final RegExp _digitOrSlash = RegExp(r'[\d/]');
const int _maxWord = 32;
// A real extension: 1 to 6 letters or digits, then the end or a character
// that cannot continue a run.
final RegExp _extension = RegExp(r'^\.[A-Za-z0-9]{1,6}(?![A-Za-z0-9+/=_-])');
// A combining mark right after the `(` fails closed: it is not a call.
final RegExp _combiningMark = RegExp(r'^[\u0300-\u036F\u1AB0-\u1AFF\u1DC0-\u1DFF\u20D0-\u20FF\uFE20-\uFE2F]');

bool _isWordPart(String part) =>
    part.length < _maxWord &&
    _wordParts.any((p) => p.hasMatch(part)) &&
    _trailingNumber.hasMatch(part) &&
    !(_acronym.hasMatch(part) && _capital.hasMatch(part) && _digit.hasMatch(part) && part.length > 3);

bool _isWords(String text) => text.split(_separator).every((part) => part.isEmpty || _isWordPart(part));

// A path piece has no empty part (no doubled, leading or trailing `_` or `-`).
bool _isPathWords(String text) => text.split(_separator).every(_isWordPart);

bool _callAt(String after, int at) => after.length > at && after[at] == '(' && !_combiningMark.hasMatch(after.substring(at + 1));

bool _readsAsCode(String before, String after) =>
    _callAt(after, 0) || (after.startsWith(' ') && _callAt(after, 1)) || before.endsWith('.') || before == '::';

bool _isName(String run, String before, String after) => !_digitOrSlash.hasMatch(run) && _isWords(run) && _readsAsCode(before, after);

/// True when a long run is a file path rather than a secret: it has a `/`,
/// every piece is empty or under 32 characters and made of words, and it
/// starts with `/` or is followed by a real file extension (`after` is the
/// text right after the run).
bool isPath(String run, [String after = '']) =>
    run.contains('/') &&
    (run.startsWith('/') || _extension.hasMatch(after)) &&
    run.split('/').every((piece) => piece.isEmpty || (piece.length < _maxWord && _isPathWords(piece)));

String _tokenRun(Match m) {
  final run = m[0]!;
  final whole = m.input;
  final before = whole.substring(m.start - 2 < 0 ? 0 : m.start - 2, m.start);
  final afterEnd = m.end + 8 > whole.length ? whole.length : m.end + 8;
  final after = whole.substring(m.end, afterEnd);
  return _isName(run, before, after) || isPath(run, after) ? run : '[token]';
}

/// The scrubbed text. Idempotent: scrubbing twice changes nothing more.
String scrubText(String value) {
  if (value.isEmpty) return value;
  return _rules.fold(value, (text, rule) => rule(text));
}

// The rules in contract order. Every SDK keeps this order.
final List<String Function(String)> _rules = [
  (t) => t.replaceAllMapped(_urlQuery, (m) => '${m[1]}${m[2]}'),
  (t) => t.replaceAll(_bearer, '[token]'),
  _replaceJwts,
  (t) => t.replaceAll(_gtKey, '[token]'),
  (t) => t.replaceAll(_email, '[email]'),
  (t) => t.replaceAll(_homeWindows, '~'),
  (t) => t.replaceAll(_homeUnix, '~'),
  (t) => t.replaceAll(_ipv4, '[ip]'),
  (t) => t.replaceAll(_ipv6Full, '[ip]'),
  (t) => t.replaceAllMapped(_ipv6Short, (m) => _digit.hasMatch(m[0]!) ? '[ip]' : m[0]!),
  (t) => t.replaceAllMapped(_longRun, _tokenRun),
  _replaceGluedEmails,
  (t) => t.replaceAllMapped(_ipv6Mapped, (m) => m[0]!.contains('::') ? '[ip]' : m[0]!),
  (t) => t.replaceAllMapped(_urlUserinfo, (m) => m[1]!),
  (t) => t.replaceAllMapped(_urlQueryLast, (m) => '${m[1]}${m[2]}'),
];

