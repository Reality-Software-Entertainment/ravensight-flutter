// Game frames on the playtest pause hook (PAUSE_HOOK_CONTRACT.md section 11)
// against the frame section of the shared vectors (a byte identical copy of
// the platform's docs/playtest/pause-hook-vectors.json), plus a real
// loopback socket whose hello offers frames and whose runner reads a capture
// in chunks.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:ravensight_core/playtest_io.dart';
import 'package:ravensight_core/ravensight_core.dart' show sdkVersion;
import 'package:test/test.dart';

import 'playtest_control_test.dart' show FakeRunner;

final Map<String, dynamic> frameVectors =
    (jsonDecode(File('test/fixtures/pause-hook-vectors.json').readAsStringSync()) as Map<String, dynamic>)['frame'] as Map<String, dynamic>;

const double frameMs = 16;
const double maxWaitMs = 2100;

/// The vectors' image: [length] bytes where byte i is (i * 7 + 3) mod 256.
Uint8List imageBytes(int length) => Uint8List.fromList(List<int>.generate(length, (i) => (i * 7 + 3) % 256));

/// The row's provider. [form] `sync` answers inside the call when the row's
/// delivery is immediate; `future` always answers with a Future (already
/// complete for immediate). after_frame hands the image back after the next
/// engine frame, through [later].
PlaytestFrameProvider? providerFor(Map row, String form, List<void Function()> later) {
  final image = row['image'] as Map?;
  final frame = image == null ? null : PlaytestFrame(width: image['width'] as int, height: image['height'] as int, png: imageBytes(image['length'] as int));
  final deferred = row['delivery'] == 'after_frame';
  FutureOr<PlaytestFrame?> give(PlaytestFrame? value) {
    if (deferred) {
      final c = Completer<PlaytestFrame?>();
      later.add(() => c.complete(value));
      return c.future;
    }
    return form == 'future' ? Future<PlaytestFrame?>.value(value) : value;
  }

  switch (row['provider']) {
    case 'image':
      return () => give(frame);
    case 'nothing':
      return () => give(null);
    case 'throws':
      if (form == 'future') return () => Future<PlaytestFrame?>.error(StateError('no frame yet'));
      return () => throw StateError('no frame yet');
    case 'never':
      return () => Completer<PlaytestFrame?>().future;
    case 'none':
      return null;
  }
  fail('${row['name']}: provider ${row['provider']}');
}

/// Sends one request and runs 16 ms frames until it is answered (2,100 ms at most).
Future<(Map<String, Object?>, double)> exchange(PlaytestTimeCore core, List<void Function()> later, Map<String, Object?> request, String where) async {
  final pausedBefore = core.paused;
  final scaleBefore = core.scale;
  var answer = core.handle(request);
  var waited = 0.0;
  while (answer == null) {
    expect(waited < maxWaitMs, isTrue, reason: '$where: no answer within $maxWaitMs ms');
    core.frame(frameMs);
    waited += frameMs;
    final due = List.of(later);
    later.clear();
    for (final deliver in due) {
      deliver();
    }
    await Future<void>.delayed(Duration.zero);
    for (final m in core.take()) {
      if (m['id'] == request['id']) answer = m;
    }
  }
  // Neither form changes the pause or the scale.
  expect(core.paused, pausedBefore, reason: '$where: paused unchanged');
  expect(core.scale, scaleBefore, reason: '$where: scale unchanged');
  return (answer, waited);
}

void checkFrame(Object? actual, Object? expected, bool capture, String where) {
  if (expected == null) {
    expect(actual, isNull, reason: '$where: frame null');
    return;
  }
  expect(actual, isA<Map>(), reason: '$where: a frame object');
  final a = actual as Map;
  final e = expected as Map;
  // A capture carries the size; a chunk carries only id, offset and data.
  expect(a.keys.toSet(), capture ? {'id', 'width', 'height', 'bytes', 'offset', 'data'} : {'id', 'offset', 'data'}, reason: '$where: frame keys');
  for (final k in e.keys) {
    if (k == 'chunk_length' || k == 'chunk_sha256') continue;
    expect(a[k], e[k], reason: '$where: frame.$k');
  }
  final data = a['data'] as String;
  expect(RegExp(r'^[A-Za-z0-9+/]*={0,2}$').hasMatch(data), isTrue, reason: '$where: standard base64');
  final bytes = base64Decode(data);
  expect(base64Encode(bytes), data, reason: '$where: canonical, padded base64');
  expect(bytes.length, e['chunk_length'], reason: '$where: chunk length');
  expect(crypto.sha256.convert(bytes).toString(), e['chunk_sha256'], reason: '$where: chunk sha256');
}

Future<void> runRow(Map row, String form) async {
  final where = '${row['name']} ($form)';
  final later = <void Function()>[];
  final core = PlaytestTimeCore(frameProvider: providerFor(row, form, later));
  if (row['start'] == 'paused') {
    final paused = core.handle({'jsonrpc': '2.0', 'id': 999, 'method': 'pause'})!;
    expect((paused['result'] as Map)['paused'], isTrue);
  }
  var id = 1;
  final steps = row['steps'] as List;
  for (var i = 0; i < steps.length; i++) {
    final step = steps[i] as Map;
    final req = step['request'] as Map;
    final request = <String, Object?>{'jsonrpc': '2.0', 'id': id++, 'method': req['method']};
    if (req.containsKey('params')) request['params'] = req['params'];
    final (answer, waited) = await exchange(core, later, request, '$where step $i');
    final e = step['expect'] as Map;
    expect(answer['id'], request['id'], reason: where);
    if (e.containsKey('error')) {
      expect((answer['error'] as Map?)?['code'], e['error'], reason: '$where step $i');
      expect(answer.containsKey('result'), isFalse, reason: where);
      continue;
    }
    final result = answer['result'] as Map;
    for (final entry in ((e['result'] as Map?) ?? const {}).entries) {
      expect(result[entry.key], entry.value, reason: '$where result.${entry.key}');
    }
    expect(result.containsKey('frame'), isTrue, reason: '$where: a frame key');
    checkFrame(result['frame'], e['frame'], !req.containsKey('params'), '$where step $i');
    if (row['provider'] == 'never') {
      expect(waited >= (frameVectors['limits'] as Map)['capture_guard_ms'], isTrue, reason: '$where: answered at the guard, not before');
    }
  }
}

Map<String, Object?> req(int id, [Map<String, Object?>? params]) => {'jsonrpc': '2.0', 'id': id, 'method': 'frame', if (params != null) 'params': params};

void main() {
  test('frame limits match the vectors', () {
    final l = frameVectors['limits'] as Map;
    expect(playtestFrameChunkBytes, l['chunk_bytes']);
    expect(playtestFrameMaxBytes, l['max_bytes']);
    expect(playtestFrameMaxSide, l['max_side']);
    expect(playtestFrameCaptureGuardMs, l['capture_guard_ms']);
    // The edges: a side of 16,384 and 16,777,216 bytes are kept, one more is not.
    final big = Uint8List(playtestFrameMaxBytes);
    expect(PlaytestFrame(width: playtestFrameMaxSide, height: 1, png: big).inLimits, isTrue);
    expect(PlaytestFrame(width: playtestFrameMaxSide + 1, height: 1, png: big).inLimits, isFalse);
    expect(PlaytestFrame(width: 1, height: 1, png: Uint8List(playtestFrameMaxBytes + 1)).inLimits, isFalse);
  });

  test('frame.base64: every row (the chunks use dart:convert base64)', () {
    final rows = frameVectors['base64'] as List;
    expect(rows, isNotEmpty);
    for (final row in rows.cast<Map>()) {
      final hex = row['bytes_hex'] as String;
      final bytes = List<int>.generate(hex.length ~/ 2, (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16));
      expect(base64Encode(bytes), row['base64'], reason: hex);
    }
  });

  test('frame.hello: every row, the code first rows through the hello', () {
    for (final row in (frameVectors['hello'] as List).cast<Map>()) {
      final want = row['expect']['capabilities'];
      if (row['engine_clock'] == true) {
        final engine = {'pause_mode': 'engine', 'capabilities': playtestCapabilities};
        expect(playtestHelloCapabilities(engine, view3d: row['view3d'] as bool, frame: row['frame'] as bool), want, reason: row['name'] as String);
      } else {
        final info = playtestHelloInfo(
          sdk: 'flutter',
          sdkVersion: sdkVersion,
          engine: 'Flutter',
          hasHandler: row['handler'] as bool,
          unscaledTimeStops: false,
          hasView: row['view3d'] as bool,
          hasFrame: row['frame'] as bool,
        );
        expect(info['capabilities'], want, reason: row['name'] as String);
      }
    }
  });

  test('frame.requests: every row, a provider that answers at once and one that answers with a Future', () async {
    final rows = (frameVectors['requests'] as List).cast<Map>();
    expect(rows, isNotEmpty);
    for (final row in rows) {
      await runRow(row, 'sync');
      if (row['provider'] != 'none') await runRow(row, 'future');
    }
  });

  test('a capture holds later requests and re-arms the watchdog; a late answer is ignored', () async {
    final late = Completer<PlaytestFrame?>();
    final core = PlaytestTimeCore(frameProvider: () => late.future);
    core.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'pause',
      'params': {'timeout_ms': 2500},
    });
    core.frame(800);
    expect(core.handle(req(2)), isNull);
    expect(core.busy, isTrue);
    // Re-armed at 800 ms of real time, so the watchdog is due at 3,300 and the guard (2,000 ms) comes first.
    for (var t = 0; t < 1900; t += 100) {
      core.frame(100);
    }
    expect(core.take(), isEmpty, reason: 'still waiting at 1,900 ms');
    core.frame(100);
    final out = core.take();
    expect(out.map((m) => m['id']).toList(), [2]);
    expect((out.first['result'] as Map)['frame'], isNull);
    expect((out.first['result'] as Map)['paused'], isTrue, reason: 'without the re-arm the watchdog would have resumed at 2,500');
    expect(core.busy, isFalse);
    late.complete(PlaytestFrame(width: 1, height: 1, png: [1]));
    await Future<void>.delayed(Duration.zero);
    core.frame(16);
    expect(core.take().where((m) => m['id'] == 2), isEmpty, reason: 'a late frame is not answered twice');
    expect(core.currentFrameId, 0, reason: 'a late frame is not kept');

    // A chunk re-arms the watchdog too.
    final quick = PlaytestTimeCore(frameProvider: () => PlaytestFrame(width: 1, height: 1, png: [9]));
    quick.handle(req(1));
    quick.handle({
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'pause',
      'params': {'timeout_ms': 1000},
    });
    quick.frame(800);
    expect(((quick.handle(req(3, {'id': 1, 'offset': 0}))!['result'] as Map)['frame'] as Map)['data'], 'CQ==');
    quick.frame(800);
    expect(quick.paused, isTrue);
    quick.frame(300);
    expect(quick.paused, isFalse);
    expect((quick.take().first['params'] as Map)['reason'], 'timeout');
  });

  test('a refused chunk changes nothing, even with a pending watchdog', () {
    final core = PlaytestTimeCore(frameProvider: () => PlaytestFrame(width: 1, height: 1, png: [9]));
    core.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'pause',
      'params': {'timeout_ms': 1000},
    });
    core.frame(800);
    for (final params in <Map<String, Object?>>[
      {'id': 1, 'offset': 0},
      {'id': 1},
      {'offset': 0},
      {'id': null, 'offset': 0},
    ]) {
      expect((core.handle(req(2, params))!['error'] as Map)['code'], -32602, reason: '$params');
    }
    core.frame(300);
    expect(core.paused, isFalse, reason: 'the refused requests did not re-arm the watchdog');
  });

  test('an integral float id and offset are integers; the bytes are copied; the provider can be swapped', () {
    final buffer = Uint8List.fromList([1, 2, 3]);
    final core = PlaytestTimeCore(frameProvider: () => PlaytestFrame(width: 1, height: 1, png: buffer));
    expect(((core.handle(req(1))!['result'] as Map)['frame'] as Map)['data'], 'AQID');
    buffer[0] = 99;
    expect(((core.handle(req(2, {'id': 1.0, 'offset': 0.0}))!['result'] as Map)['frame'] as Map)['data'], 'AQID');
    core.frameProvider = null;
    expect((core.handle(req(3))!['error'] as Map)['code'], -32601);
  });

  test('loopback: the hello offers frames last and the runner reads a capture in chunks', () async {
    final runner = await FakeRunner.start();
    final png = imageBytes(80000);
    final channel = PlaytestSocketChannel.start(
      sdk: 'flutter',
      sdkVersion: sdkVersion,
      engine: 'Flutter',
      environment: runner.env,
      handler: (_) => true,
      // A Future, as RenderRepaintBoundary.toImage gives one.
      frameProvider: () async => PlaytestFrame(width: 320, height: 200, png: png),
      frameInterval: const Duration(milliseconds: 5),
    )!;
    final hello = await runner.next();
    final params = hello['params'] as Map;
    expect(params['capabilities'], ['pause', 'resume', 'time_scale', 'advance', 'state', 'frame']);
    runner.send({
      'jsonrpc': '2.0',
      'id': 0,
      'result': {'protocol': 1, 'runner_proof': playtestProof(runner.nonce, 'runner', params['game_challenge'] as String), 'runner_challenge': newPlaytestChallenge()},
    });
    expect((await runner.next())['method'], 'hello_proof');

    runner.send({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'pause',
      'params': {'timeout_ms': 5000},
    });
    expect(((await runner.next())['result'] as Map)['paused'], isTrue);
    // A capture and a state request behind it: the state waits for the capture.
    runner.send(req(2));
    runner.send({'jsonrpc': '2.0', 'id': 3, 'method': 'state'});
    final first = await runner.next();
    expect(first['id'], 2);
    final f = (first['result'] as Map)['frame'] as Map;
    expect([f['id'], f['width'], f['height'], f['bytes'], f['offset']], [1, 320, 200, 80000, 0]);
    expect((first['result'] as Map)['paused'], isTrue);
    expect((await runner.next())['id'], 3);
    final parts = <int>[...base64Decode(f['data'] as String)];
    var id = 4;
    for (var offset = playtestFrameChunkBytes; offset < (f['bytes'] as int); offset += playtestFrameChunkBytes) {
      runner.send(req(id++, {'id': f['id'], 'offset': offset}));
      final chunk = ((await runner.next())['result'] as Map)['frame'] as Map;
      expect(chunk['offset'], offset);
      parts.addAll(base64Decode(chunk['data'] as String));
    }
    expect(parts, png, reason: 'the runner put the same bytes back together');
    runner.send(req(id++, {'id': 2, 'offset': 0}));
    expect(((await runner.next())['error'] as Map)['code'], -32602);
    // A provider cleared after the hello: the method is unknown again, and the channel stays up.
    channel.setFrameProvider(null);
    runner.send(req(id++));
    expect(((await runner.next())['error'] as Map)['code'], -32601);
    expect(channel.closed, isFalse);
    channel.close();
    await runner.stop();
  });

  test('loopback: a frame provider without a time handler is not offered', () async {
    final runner = await FakeRunner.start();
    final channel = PlaytestSocketChannel.start(
      sdk: 'flutter',
      sdkVersion: sdkVersion,
      engine: 'Flutter',
      environment: runner.env,
      frameProvider: () => null,
      frameInterval: const Duration(milliseconds: 5),
    )!;
    final params = (await runner.next())['params'] as Map;
    expect(params['capabilities'], isEmpty);
    expect(params['pause_mode'], 'none');
    channel.close();
    await runner.stop();
  });
}
