// The playtest pause hook, platform free: lets a Ravensight playtest freeze
// the game's clock between the playtester's decisions. Contract:
// docs/playtest/PAUSE_HOOK_CONTRACT.md in the platform repository; the
// shared vectors are test/fixtures/pause-hook-vectors.json.
//
// This file has no dart:io, so the web build compiles it; it never starts
// there. The socket lives in `package:ravensight_core/playtest_io.dart`.
//
// The channel starts only when the playtest runner launched the game with
// RAVENSIGHT_PLAYTEST_CONTROL, RAVENSIGHT_PLAYTEST_TOKEN and
// RAVENSIGHT_PLAYTEST_RUN_ID set, on a desktop platform. A player's build
// never has them. It sends nothing to Ravensight, and the nonce is never
// sent, logged or written anywhere.
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const int playtestProtocol = 1;
const int playtestMaxLineBytes = 65536;
const int playtestConnectAttempts = 40;
const int playtestConnectIntervalMs = 250;
const int playtestTimeoutDefault = 30000;
const int playtestTimeoutMin = 1000;
const int playtestTimeoutMax = 300000;
const int playtestAdvanceMin = 1;
const int playtestAdvanceMax = 10000;
const double playtestGuardExtraMs = 5000;

/// Every capability a game with a registered time handler advertises.
const List<String> playtestCapabilities = ['pause', 'resume', 'time_scale', 'advance', 'state'];

final RegExp _control = RegExp(r'^tcp://127\.0\.0\.1:([1-9][0-9]{0,4})/([0-9a-f]{64})$');

/// The parsed RAVENSIGHT_PLAYTEST_CONTROL.
class PlaytestControlString {
  const PlaytestControlString(this.port, this.nonce);
  final int port;
  final String nonce;
}

/// Parses RAVENSIGHT_PLAYTEST_CONTROL: only exactly
/// `tcp://127.0.0.1:<port>/<64 lower case hex>` with the port 1 to 65535.
PlaytestControlString? parsePlaytestControl(Object? value) {
  if (value is! String) return null;
  // Dart's `$` without multiLine matches only at the very end, but a value
  // ending in a newline must be refused too, so check it plainly.
  if (value.contains('\n') || value.contains('\r')) return null;
  final m = _control.firstMatch(value);
  if (m == null) return null;
  final port = int.parse(m.group(1)!);
  if (port < 1 || port > 65535) return null;
  return PlaytestControlString(port, m.group(2)!);
}

/// True for exactly 64 lower case hex characters (a nonce, challenge or proof).
bool isHex64(Object? value) {
  if (value is! String || value.length != 64) return false;
  for (final c in value.codeUnits) {
    if (!((c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66))) return false;
  }
  return true;
}

/// Constant time comparison of two well formed hex strings, after the shape check.
bool sameHex(Object? a, Object? b) {
  if (!isHex64(a) || !isHex64(b)) return false;
  final left = (a as String).codeUnits;
  final right = (b as String).codeUnits;
  if (left.length != right.length) return false;
  var diff = 0;
  for (var i = 0; i < left.length; i++) {
    diff |= left[i] ^ right[i];
  }
  return diff == 0;
}

List<int> _hexBytes(String hex) => List<int>.generate(hex.length ~/ 2, (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16));

/// proof(label, challenge): HMAC-SHA256 keyed with the nonce's 32 bytes
/// over `label|challenge`, as lower case hex.
String playtestProof(String nonceHex, String label, String challenge) =>
    Hmac(sha256, _hexBytes(nonceHex)).convert(utf8.encode('$label|$challenge')).toString();

/// 32 bytes from a cryptographic generator, as hex.
String newPlaytestChallenge([Random? random]) {
  final r = random ?? Random.secure();
  return List<String>.generate(32, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// An integral JSON number as an int, anything else null.
int? playtestInt(Object? value) {
  if (value is int) return value;
  if (value is double && value.isFinite && value == value.truncateToDouble() && value.abs() < 9e15) return value.toInt();
  return null;
}

/// Step 3 of the handshake: the game's check of the runner's answer to its
/// hello. Returns the game_proof to send, or null to close and resume.
String? verifyRunnerAnswer(Object? message, String nonceHex, String gameChallenge) {
  if (message is! Map) return null;
  if (message['jsonrpc'] != '2.0' || message.containsKey('method') || playtestInt(message['id']) != 0) return null;
  final r = message['result'];
  if (r is! Map) return null;
  if (playtestInt(r['protocol']) != playtestProtocol) return null;
  if (!sameHex(r['runner_proof'], playtestProof(nonceHex, 'runner', gameChallenge))) return null;
  final runnerChallenge = r['runner_challenge'];
  if (!isHex64(runnerChallenge) || runnerChallenge == gameChallenge) return null;
  return playtestProof(nonceHex, 'game', runnerChallenge as String);
}

/// Whether the channel may start (contract section 1). [platform] is
/// `desktop`, `web` or `mobile`.
bool shouldActivatePlaytestControl(Map<String, String> env, {required String platform, bool switchedOff = false}) {
  if (switchedOff || platform != 'desktop') return false;
  if ((env['RAVENSIGHT_PLAYTEST_TOKEN'] ?? '').isEmpty) return false;
  if ((env['RAVENSIGHT_PLAYTEST_RUN_ID'] ?? '').isEmpty) return false;
  return parsePlaytestControl(env['RAVENSIGHT_PLAYTEST_CONTROL']) != null;
}

/// The 3D view's limits (contract section 9, vectors view3d.limits).
const int playtestView3dMaxBytes = 4096;
const int playtestView3dMaxNameChars = 64;
const double playtestView3dMaxAbs = 1000000;
const double playtestView3dMinDirectionLength = 0.000001;
const int playtestView3dDecimals = 3;

/// A game's 3D view provider (contract section 9). It returns the view the
/// player sees right now as a plain map with the wire's keys, in metres
/// with Y up, or null when there is no 3D view right now:
///
/// ```dart
/// {
///   'camera': {'position': [x, y, z], 'forward': [x, y, z], 'up': [x, y, z],
///              'obstructed': false, 'obstructed_by': 'Wall_03' /* optional */},
///   'player': {'name': 'Player', 'position': [x, y, z], 'velocity': [x, y, z],
///              'grounded': true, 'against_wall': false},          // optional
///   'world': {'min': [x, y, z], 'max': [x, y, z]},              // optional
///   'game_paused': false,
/// }
/// ```
///
/// Vectors are lists of three numbers. The SDK checks, rounds and caps the
/// view before it is sent ([encodePlaytestView3d]).
typedef PlaytestViewProvider = Map<String, Object?>? Function();

/// The hello's capabilities with the 3D view (contract section 9, vectors
/// view3d.hello): `view3d` after `state` only when the game can answer it
/// and the hello's pause_mode is not `none` (a `none` hello lists nothing).
///
/// With [frame] the list ends with `frame` (contract section 11, vectors
/// frame.hello), after `view3d` when that is listed.
List<String> playtestHelloCapabilities(Map mode, {required bool view3d, bool frame = false}) {
  final caps = List<String>.of((mode['capabilities'] as List? ?? const []).cast<String>());
  if (mode['pause_mode'] == 'none') return caps;
  if (view3d) caps.add('view3d');
  if (frame) caps.add('frame');
  return caps;
}

/// Game frames' limits (contract section 11, vectors frame.limits).
const int playtestFrameChunkBytes = 36864;
const int playtestFrameMaxBytes = 16777216;
const int playtestFrameMaxSide = 16384;
const double playtestFrameCaptureGuardMs = 2000;

/// One frame of the game for the playtest (contract section 11): the PNG's
/// own [width] and [height] in pixels and its bytes.
class PlaytestFrame {
  const PlaytestFrame({required this.width, required this.height, required this.png});
  final int width;
  final int height;
  final List<int> png;

  /// Sides of 1 to 16,384 pixels and 1 to 16,777,216 bytes.
  bool get inLimits =>
      width >= 1 && width <= playtestFrameMaxSide && height >= 1 && height <= playtestFrameMaxSide && png.isNotEmpty && png.length <= playtestFrameMaxBytes;
}

/// A game's frame provider (contract section 11). It returns the whole
/// drawable area of the game, at its pixel size, as a PNG, or null when it
/// has no frame. It may answer at once or with a Future (Flutter's
/// `RenderRepaintBoundary.toImage` and `Image.toByteData` are both
/// asynchronous); the SDK waits at most 2,000 ms of real time.
typedef PlaytestFrameProvider = FutureOr<PlaytestFrame?> Function();

/// Rounded to 3 decimals, half away from zero, never -0.
double _round3(double value) {
  final r = value.sign * (value.abs() * 1000).round() / 1000;
  return r == 0 ? 0.0 : r;
}

// Vectors spell NaN and the infinities as strings inside a view.
Object? _numberOf(Object? value) => value == 'NaN'
    ? double.nan
    : value == 'Infinity'
        ? double.infinity
        : value == '-Infinity'
            ? double.negativeInfinity
            : value;

final RegExp _nameControl = RegExp('[\\u0000-\\u001f\\u007f]');

/// What the SDK sends for the view the game gave (contract section 9, "What
/// an SDK sends"; vectors view3d.encode), or null when there is none to
/// send: no camera, a number that is not finite or above 1,000,000 in size,
/// a vector that is not 3 numbers, a direction shorter than 0.000001, or
/// more than 4,096 bytes as JSON. Directions are scaled to unit length,
/// numbers rounded to 3 decimals, names lose control characters and are cut
/// to 64 characters; an empty player name is `player`, an empty or
/// unobstructed `obstructed_by` and a `world` with min above max are left out.
Map<String, Object?>? encodePlaytestView3d(Object? raw) {
  if (raw is! Map) return null;
  final c = raw['camera'];
  if (c is! Map) return null;
  var bad = false;
  List<double> vec(Object? value) {
    if (value is! List || value.length != 3) {
      bad = true;
      return const [0.0, 0.0, 0.0];
    }
    final out = <double>[];
    for (final item in value) {
      final n = _numberOf(item);
      if (n is! num || !n.isFinite || n.abs() > playtestView3dMaxAbs) {
        bad = true;
        out.add(0.0);
      } else {
        out.add(n.toDouble());
      }
    }
    return out;
  }

  List<double> rounded(Object? value) => vec(value).map(_round3).toList();
  List<double> unit(Object? value) {
    final v = vec(value);
    final length = sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (bad || !(length >= playtestView3dMinDirectionLength)) {
      bad = true;
      return const [0.0, 0.0, 0.0];
    }
    return v.map((n) => _round3(n / length)).toList();
  }

  String name(Object? value) {
    final text = value == null ? '' : (value is String ? value : value.toString());
    final clean = text.replaceAll(_nameControl, '');
    final runes = clean.runes;
    return runes.length <= playtestView3dMaxNameChars ? clean : String.fromCharCodes(runes.take(playtestView3dMaxNameChars));
  }

  final camera = <String, Object?>{
    'position': rounded(c['position']),
    'forward': unit(c['forward']),
    'up': unit(c['up']),
    'obstructed': c['obstructed'] == true,
  };
  if (camera['obstructed'] == true) {
    final by = name(c['obstructed_by']);
    if (by.isNotEmpty) camera['obstructed_by'] = by;
  }
  final out = <String, Object?>{'camera': camera};
  final p = raw['player'];
  if (p is Map) {
    final n = name(p['name']);
    out['player'] = {
      'name': n.isEmpty ? 'player' : n,
      'position': rounded(p['position']),
      'velocity': rounded(p['velocity']),
      'grounded': p['grounded'] == true,
      'against_wall': p['against_wall'] == true,
    };
  }
  final w = raw['world'];
  if (w is Map) {
    final min = rounded(w['min']);
    final max = rounded(w['max']);
    if (min[0] <= max[0] && min[1] <= max[1] && min[2] <= max[2]) out['world'] = {'min': min, 'max': max};
  }
  out['game_paused'] = raw['game_paused'] == true;
  if (bad) return null;
  if (utf8.encode(jsonEncode(out)).length > playtestView3dMaxBytes) return null;
  return out;
}

class _Capture {
  _Capture(this.id, this.startReal);
  final int id;
  final double startReal;
  bool open = true;
  bool delivered = false;
  PlaytestFrame? image;

  void deliver(PlaytestFrame? value) {
    if (!open || delivered) return;
    delivered = true;
    image = value;
  }
}

class _Advance {
  _Advance(this.id, this.ms, this.timeout, this.startClock, this.startReal, this.guard);
  final int id;
  final int ms;
  final int timeout;
  final double startClock;
  final double startReal;
  final double guard;
}

/// The state machine every SDK shares. [apply] gets the scale the game
/// should run at (0 paused) whenever it changes and returns false to
/// refuse it; without one the scale is only a value the game reads. A
/// refused runner request changes nothing, but the watchdog and a lost
/// runner end the pause whatever [apply] answers.
///
/// [view], when set, is the game's 3D view provider (contract section 9): a
/// `state` request with `view3d: true` adds its encoded answer, or null when
/// it returns nothing, throws or cannot be sent.
///
/// [frameProvider], when set, is the game's frame provider (contract section
/// 11): a `frame` capture is deferred like `advance` until the provider
/// answers or the 2,000 ms capture guard runs out; chunks answer at once.
/// Without one `frame` is an unknown method.
class PlaytestTimeCore {
  PlaytestTimeCore({double initialScale = 1.0, this.apply, this.view, this.frameProvider})
      : scale = initialScale,
        initialScale = initialScale;

  /// The game's handler, or null. Settable so a game can register late.
  bool Function(double scale)? apply;

  /// The game's 3D view provider, or null (no view offered).
  PlaytestViewProvider? view;

  /// The game's frame provider, or null (no frames offered).
  PlaytestFrameProvider? frameProvider;
  _Capture? _capture;
  Uint8List? _framePng;
  int _frameWidth = 0;
  int _frameHeight = 0;
  int _frameId = 0;

  /// The id of the frame kept for chunks, 0 before the first capture.
  int get currentFrameId => _frameId;
  final double initialScale;
  bool paused = false;
  double scale;
  double clockMs = 0;
  int frames = 0;
  double _realNow = 0;
  double _watchdogAt = -1;
  int _timeoutMs = playtestTimeoutDefault;
  _Advance? _advance;
  final List<Map<String, Object?>> _out = [];

  bool get busy => _advance != null || _capture != null;

  /// The scale the game should run at now: 0 paused.
  double get engineScale => paused ? 0.0 : scale;

  Map<String, Object?> state() => {'paused': paused, 'scale': scale, 'clock_ms': clockMs, 'frame': frames};

  /// Answers and notifications produced by frames (a finished advance, a
  /// watchdog resume), in order.
  List<Map<String, Object?>> take() {
    final taken = List<Map<String, Object?>>.of(_out);
    _out.clear();
    return taken;
  }

  static Map<String, Object?> _error(Object? id, int code, String message) => {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      };

  Map<String, Object?> _ok(int id) => {'jsonrpc': '2.0', 'id': id, 'result': state()};

  void _arm(int timeout) {
    _timeoutMs = timeout;
    _watchdogAt = _realNow + timeout;
  }

  // Asks the game's handler for [target] when it changes; true when applied.
  bool _ask(double target) {
    final handler = apply;
    if (handler == null || (target - engineScale).abs() <= 1e-9) return true;
    try {
      return handler(target);
    } catch (_) {
      return false;
    }
  }

  bool _move(bool toPaused, double toScale) {
    if (!_ask(toPaused ? 0.0 : toScale)) return false;
    paused = toPaused;
    scale = toScale;
    return true;
  }

  // The watchdog and a lost runner (contract section 4, rules 1 and 2): ask
  // the handler once and leave the pause whatever it answers. Returns
  // whether the handler refused.
  bool _forceRun(double toScale) {
    final refused = !_ask(toScale);
    paused = false;
    scale = toScale;
    return refused;
  }

  // Returns the timeout, or an error answer.
  Object _timeout(Map params, int id) {
    if (!params.containsKey('timeout_ms')) return playtestTimeoutDefault;
    final t = playtestInt(params['timeout_ms']);
    if (t == null || t < playtestTimeoutMin || t > playtestTimeoutMax) return _error(id, -32602, 'timeout_ms out of range');
    return t;
  }

  /// Handles one request; returns the answer, or null when it is deferred
  /// (advance answers from [frame] once the game time has run).
  Map<String, Object?>? handle(Object? request) {
    if (request is! Map) return _error(null, -32600, 'invalid request');
    final rawId = request['id'];
    final id = playtestInt(rawId);
    final method = request['method'];
    if (id == null || method is! String) return _error(rawId, -32600, 'invalid request');
    Map params = const {};
    if (request.containsKey('params')) {
      final p = request['params'];
      if (p is! Map) return _error(id, -32602, 'params must be an object');
      params = p;
    }
    switch (method) {
      case 'pause':
        final t = _timeout(params, id);
        if (t is! int) return t as Map<String, Object?>;
        if (!_move(true, scale)) return _error(id, -32000, 'the game refused to pause');
        _arm(t);
        return _ok(id);
      case 'resume':
        if (!_move(false, scale)) return _error(id, -32000, 'the game refused to resume');
        _watchdogAt = -1;
        return _ok(id);
      case 'time_scale':
        final s = params['scale'];
        if (s is! num || s.isNaN || s <= 0 || s > 1) return _error(id, -32602, 'scale must be above 0 and at most 1');
        if (!_move(paused, s.toDouble())) return _error(id, -32000, 'the game refused the scale');
        return _ok(id);
      case 'advance':
        final ms = playtestInt(params['ms']);
        if (ms == null || ms < playtestAdvanceMin || ms > playtestAdvanceMax) return _error(id, -32602, 'ms out of range');
        final t = _timeout(params, id);
        if (t is! int) return t as Map<String, Object?>;
        if (!_move(false, scale)) return _error(id, -32000, 'the game refused to run');
        _watchdogAt = -1;
        _advance = _Advance(id, ms, t, clockMs, _realNow, ms / scale + playtestGuardExtraMs);
        return null;
      case 'state':
        if (params.containsKey('view3d') && params['view3d'] is! bool) return _error(id, -32602, 'view3d must be true or false');
        if (paused && _watchdogAt >= 0) _arm(_timeoutMs);
        final result = state();
        // The 3D view (section 9): only from a game with a view provider; a provider that fails answers null.
        final provider = view;
        if (params['view3d'] == true && provider != null) {
          Map<String, Object?>? encoded;
          try {
            encoded = encodePlaytestView3d(provider());
          } catch (_) {
            encoded = null;
          }
          result['view3d'] = encoded;
        }
        return {'jsonrpc': '2.0', 'id': id, 'result': result};
      case 'frame':
        // Game frames (section 11): only from a game with a frame provider.
        if (frameProvider == null) return _error(id, -32601, 'unknown method');
        return _handleFrame(id, params);
      default:
        return _error(id, -32601, 'unknown method');
    }
  }

  // {id, offset, data} of the current frame from [offset] (width, height and bytes too for a capture).
  Map<String, Object?> _frameChunk(int offset, bool withSize) {
    final png = _framePng!;
    final f = <String, Object?>{'id': _frameId};
    if (withSize) {
      f['width'] = _frameWidth;
      f['height'] = _frameHeight;
      f['bytes'] = png.length;
    }
    f['offset'] = offset;
    f['data'] = base64Encode(Uint8List.sublistView(png, offset, min(png.length, offset + playtestFrameChunkBytes)));
    return f;
  }

  // A capture's answer: a frame in limits becomes the current one, anything else is frame null and changes nothing.
  Map<String, Object?> _captureAnswer(int id, PlaytestFrame? image) {
    final result = state();
    var kept = false;
    try {
      if (image != null && image.inLimits) {
        _framePng = Uint8List.fromList(image.png);
        _frameWidth = image.width;
        _frameHeight = image.height;
        _frameId += 1;
        kept = true;
      }
    } catch (_) {
      kept = false;
    }
    result['frame'] = kept ? _frameChunk(0, true) : null;
    return {'jsonrpc': '2.0', 'id': id, 'result': result};
  }

  void _finishCapture(PlaytestFrame? image) {
    final done = _capture!;
    _capture = null;
    done.open = false;
    _out.add(_captureAnswer(done.id, image));
  }

  Map<String, Object?>? _handleFrame(int id, Map params) {
    final hasId = params.containsKey('id');
    final hasOffset = params.containsKey('offset');
    if (hasId || hasOffset) {
      // Integers only: an integral float is an integer (section 3), 1.5 or "1" is not.
      final n = playtestInt(params['id']);
      final k = playtestInt(params['offset']);
      final png = _framePng;
      if (!hasId || !hasOffset || n == null || k == null || _frameId == 0 || png == null || n != _frameId || k < 0 || k >= png.length) {
        return _error(id, -32602, 'id must be the current frame and offset inside it');
      }
      if (paused && _watchdogAt >= 0) _arm(_timeoutMs);
      final result = state()..['frame'] = _frameChunk(k, false);
      return {'jsonrpc': '2.0', 'id': id, 'result': result};
    }
    if (paused && _watchdogAt >= 0) _arm(_timeoutMs);
    final FutureOr<PlaytestFrame?> raw;
    try {
      raw = frameProvider!();
    } catch (_) {
      return _captureAnswer(id, null);
    }
    if (raw is! Future<PlaytestFrame?>) return _captureAnswer(id, raw);
    // Later: held like advance until the Future completes or the guard runs out (checked each frame).
    final capture = _Capture(id, _realNow);
    raw.then(capture.deliver, onError: (Object _) => capture.deliver(null));
    _capture = capture;
    return null;
  }

  void _finishAdvance(bool cutShort) {
    final done = _advance!;
    _advance = null;
    _move(true, scale);
    _arm(done.timeout);
    final result = state()..['advanced_ms'] = clockMs - done.startClock;
    if (cutShort) result['cut_short'] = true;
    _out.add({'jsonrpc': '2.0', 'id': done.id, 'result': result});
  }

  /// One frame: real milliseconds, and the game milliseconds the game ran
  /// (worked out from the scale when null).
  void frame(double realMs, [double? scaledMs]) {
    _realNow += realMs;
    frames += 1;
    clockMs += scaledMs ?? (paused ? 0.0 : realMs * scale);
    final adv = _advance;
    if (adv != null) {
      if (clockMs - adv.startClock >= adv.ms) {
        _finishAdvance(false);
      } else if (_realNow - adv.startReal >= adv.guard) {
        _finishAdvance(true);
      }
      return;
    }
    final capture = _capture;
    if (capture != null) {
      if (capture.delivered) {
        _finishCapture(capture.image);
      } else if (_realNow - capture.startReal >= playtestFrameCaptureGuardMs) {
        _finishCapture(null);
      }
    }
    if (paused && _watchdogAt >= 0 && _realNow >= _watchdogAt) {
      // Never left paused: a refusing handler still loses the pause.
      final refused = _forceRun(scale);
      _watchdogAt = -1;
      _out.add({
        'jsonrpc': '2.0',
        'method': 'auto_resumed',
        'params': {'reason': 'timeout', 'clock_ms': clockMs, 'handler_refused': refused},
      });
    }
  }

  /// The runner is gone: the game's own clock comes back.
  void disconnectRunner() {
    _advance = null;
    _capture?.open = false;
    _capture = null;
    _watchdogAt = -1;
    _forceRun(initialScale);
  }
}

/// The game's end of one connection, without the socket: feed it the bytes
/// the runner sent, tick it once a frame, and it writes lines through
/// [send] and calls [onClose] once when the channel ends for good.
class PlaytestSession {
  PlaytestSession({
    required this.nonce,
    required this.runId,
    required this.core,
    required this.send,
    required this.helloInfo,
    this.onClose,
    String? gameChallenge,
  }) : gameChallenge = gameChallenge ?? newPlaytestChallenge();

  final String nonce;
  final String runId;
  final PlaytestTimeCore core;

  /// Writes one line (without the newline).
  final void Function(String line) send;

  /// sdk, sdk_version, engine, capabilities, pause_mode, unscaled_time,
  /// read when the hello is sent.
  final Map<String, Object?> Function() helloInfo;
  final void Function()? onClose;

  /// Fresh for this connection; the nonce itself is never sent.
  final String gameChallenge;
  bool authenticated = false;
  bool closed = false;
  bool _helloSent = false;
  final List<int> _buffer = [];
  final List<Object?> _queue = [];

  Map<String, Object?> hello() => {
        'jsonrpc': '2.0',
        'id': 0,
        'method': 'hello',
        'params': {
          ...helloInfo(),
          'protocol': playtestProtocol,
          'game_challenge': gameChallenge,
          'run_id': runId,
          'clock_ms': core.clockMs,
          'frame': core.frames,
        },
      };

  /// Step 1: sends the hello once the socket is open.
  void start() {
    if (_helloSent || closed) return;
    _helloSent = true;
    _send(hello());
  }

  void _send(Map<String, Object?> message) {
    if (closed) return;
    try {
      send(jsonEncode(message));
    } catch (_) {
      close();
    }
  }

  /// Bytes from the runner.
  void receive(List<int> bytes) {
    if (closed) return;
    try {
      _buffer.addAll(bytes);
      while (!closed) {
        final end = _buffer.indexOf(10);
        if (end == -1) {
          if (_buffer.length > playtestMaxLineBytes) close();
          break;
        }
        if (end > playtestMaxLineBytes) {
          close();
          break;
        }
        final raw = _buffer.sublist(0, end);
        _buffer.removeRange(0, end + 1);
        _line(raw);
      }
      _serve();
    } catch (_) {
      // Nothing from the runner may break the game: close and resume.
      close();
    }
  }

  void _line(List<int> raw) {
    Object? message;
    try {
      message = jsonDecode(utf8.decode(raw));
    } catch (_) {
      close();
      return;
    }
    if (message is! Map) {
      close();
      return;
    }
    if (!authenticated) {
      // The runner must prove the nonce before anything is obeyed.
      final proof = _helloSent ? verifyRunnerAnswer(message, nonce, gameChallenge) : null;
      if (proof == null) {
        close();
        return;
      }
      _send({
        'jsonrpc': '2.0',
        'method': 'hello_proof',
        'params': {'game_proof': proof},
      });
      if (!closed) authenticated = true;
      return;
    }
    _queue.add(message);
  }

  void _serve() {
    for (final m in core.take()) {
      _send(m);
    }
    while (authenticated && !core.busy && _queue.isNotEmpty && !closed) {
      final answer = core.handle(_queue.removeAt(0));
      if (answer != null) _send(answer);
    }
  }

  /// One frame of the game.
  void tick(double realMs, [double? scaledMs]) {
    if (closed) return;
    try {
      core.frame(realMs, scaledMs);
      _serve();
    } catch (_) {
      close();
    }
  }

  /// Ends the channel for good and gives the game its own clock back.
  void close() {
    if (closed) return;
    closed = true;
    _queue.clear();
    _buffer.clear();
    core.disconnectRunner();
    onClose?.call();
  }
}

/// What the Flutter package holds: one channel per process, or none.
abstract class RsPlaytestChannel {
  /// The scale the game should run at now: 0 paused, below 1 slowed, else
  /// the game's own scale.
  double get engineScale;

  /// Registers (or replaces) the game's handler.
  void setHandler(bool Function(double scale)? handler, {bool unscaledTimeStops = false});

  /// Registers (or replaces, or with null clears) the game's 3D view provider.
  void setViewProvider(PlaytestViewProvider? provider);

  /// Registers (or replaces, or with null clears) the game's frame provider.
  void setFrameProvider(PlaytestFrameProvider? provider);

  /// One engine frame happened (Flutter's frame callback).
  void engineFrame();

  /// Ends the channel for good.
  void close();
}

/// The hello's pause_mode, unscaled_time and capabilities for a code first
/// SDK (no engine clock; vectors hello_modes, engine_clock false): with a
/// handler `callback` and every capability; without one `none`, `unknown`
/// and no capabilities, whatever the game declared.
Map<String, Object?> playtestHelloMode({required bool hasHandler, required bool unscaledTimeStops}) => hasHandler
    ? {
        'pause_mode': 'callback',
        'unscaled_time': unscaledTimeStops ? 'stops' : 'keeps_running',
        'capabilities': List<String>.of(playtestCapabilities),
      }
    : {'pause_mode': 'none', 'unscaled_time': 'unknown', 'capabilities': <String>[]};

/// The hello's game fields for a code first SDK: full capabilities only
/// when the game registered a handler, else none (the runner then plays the
/// game exactly as before). With a handler and [hasView] the capabilities
/// include `view3d`, and with [hasFrame] they end with `frame`.
Map<String, Object?> playtestHelloInfo({
  required String sdk,
  required String sdkVersion,
  required String engine,
  required bool hasHandler,
  required bool unscaledTimeStops,
  bool hasView = false,
  bool hasFrame = false,
}) {
  final mode = playtestHelloMode(hasHandler: hasHandler, unscaledTimeStops: unscaledTimeStops);
  return {
    'sdk': sdk,
    'sdk_version': sdkVersion,
    'engine': engine,
    ...mode,
    'capabilities': playtestHelloCapabilities(mode, view3d: hasView, frame: hasFrame),
  };
}
