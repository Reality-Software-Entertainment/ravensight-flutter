// The playtest pause hook: the shared vectors (a byte identical copy of the
// platform's docs/playtest/pause-hook-vectors.json) against the core, the
// session's handshake, and a real loopback socket against a small fake runner.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ravensight_core/playtest_io.dart';
import 'package:ravensight_core/ravensight_core.dart' show sdkVersion;
import 'package:test/test.dart';

final Map<String, dynamic> vectors = jsonDecode(File('test/fixtures/pause-hook-vectors.json').readAsStringSync()) as Map<String, dynamic>;

void expectSubset(Map actual, Map expected, String where) {
  expected.forEach((k, v) {
    expect(actual.containsKey(k), isTrue, reason: '$where: missing $k in $actual');
    final a = actual[k];
    if (v is num && a is num) {
      expect((a - v).abs() < 1e-9, isTrue, reason: '$where: $k is $a, expected $v');
    } else {
      expect(a, equals(v), reason: '$where: $k');
    }
  });
}

class Captured {
  final List<Map<String, dynamic>> lines = [];
  void add(String line) => lines.add(jsonDecode(line) as Map<String, dynamic>);
}

void main() {
  group('vectors', () {
    test('limits', () {
      final l = vectors['limits'] as Map;
      expect(l['protocol'], playtestProtocol);
      expect(l['max_line_bytes'], playtestMaxLineBytes);
      expect(l['connect_attempts'], playtestConnectAttempts);
      expect(l['connect_interval_ms'], playtestConnectIntervalMs);
      expect(l['timeout_ms_default'], playtestTimeoutDefault);
      expect(l['timeout_ms_min'], playtestTimeoutMin);
      expect(l['timeout_ms_max'], playtestTimeoutMax);
      expect(l['advance_ms_min'], playtestAdvanceMin);
      expect(l['advance_ms_max'], playtestAdvanceMax);
      expect(l['advance_guard_extra_ms'], playtestGuardExtraMs);
    });

    test('control strings', () {
      final cases = vectors['control_strings'] as List;
      expect(cases, isNotEmpty);
      for (final c in cases) {
        final parsed = parsePlaytestControl(c['value']);
        if (c['valid'] == true) {
          expect(parsed, isNotNull, reason: c['value'] as String);
          expect(parsed!.port, c['port']);
          expect(parsed.nonce, c['nonce']);
        } else {
          expect(parsed, isNull, reason: jsonEncode(c['value']));
        }
      }
    });

    test('activation', () {
      for (final c in vectors['activation'] as List) {
        final env = Map<String, String>.from(c['env'] as Map);
        expect(shouldActivatePlaytestControl(env, platform: c['platform'] as String, switchedOff: c['switched_off'] as bool), c['active'], reason: c['name'] as String);
      }
    });

    test('requests', () {
      final cases = vectors['requests'] as List;
      expect(cases.length, 30);
      for (final c in cases) {
        final name = c['name'] as String;
        final core = PlaytestTimeCore();
        if (c['start'] == 'paused') core.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'pause'});
        final answer = core.handle(c['request']);
        final expected = c['expect'] as Map;
        expect(answer, isNotNull, reason: name);
        if (expected.containsKey('result')) {
          expect(answer!['result'], isA<Map>(), reason: name);
          expectSubset(answer['result'] as Map, expected['result'] as Map, name);
        }
        if (expected.containsKey('error')) {
          expect((answer!['error'] as Map)['code'], expected['error'], reason: name);
        }
        if (expected.containsKey('after')) expectSubset(core.state(), expected['after'] as Map, '$name (after)');
      }
    });

    test('sessions', () {
      final sessions = vectors['sessions'] as List;
      expect(sessions.length, 11);
      expect(sessions.where((s) => s['handler'] == true).length, 3);
      for (final s in sessions) {
        final name = s['name'] as String;
        // "handler": true runs with a recording handler that accepts until a
        // handler_refuses step says otherwise.
        final hooked = s['handler'] == true;
        var refuses = false;
        double? lastHandlerScale;
        final core = PlaytestTimeCore(
            apply: hooked
                ? (scale) {
                    lastHandlerScale = scale;
                    return !refuses;
                  }
                : null);
        for (final step in s['steps'] as List) {
          final st = step as Map;
          if (st.containsKey('frame')) {
            final f = st['frame'] as Map;
            core.frame((f['real_ms'] as num).toDouble(), (f['scaled_ms'] as num?)?.toDouble());
          } else if (st.containsKey('request')) {
            final answer = core.handle(st['request']);
            if (st['expect'] == 'deferred') {
              expect(answer, isNull, reason: name);
            } else {
              final e = st['expect'] as Map;
              if (e.containsKey('result')) expectSubset(answer!['result'] as Map, e['result'] as Map, name);
              if (e.containsKey('error')) expect((answer!['error'] as Map)['code'], e['error'], reason: name);
            }
          } else if (st.containsKey('expect_state')) {
            expectSubset(core.state(), st['expect_state'] as Map, name);
          } else if (st.containsKey('expect_notification')) {
            final want = st['expect_notification'] as Map;
            final got = core.take().where((m) => m['method'] == want['method']).toList();
            expect(got, hasLength(1), reason: name);
            expectSubset(got.single['params'] as Map, want['params'] as Map, name);
          } else if (st.containsKey('expect_no_answer')) {
            expect(core.take(), isEmpty, reason: name);
          } else if (st.containsKey('expect_answer')) {
            final want = st['expect_answer'] as Map;
            final got = core.take().where((m) => m['id'] == want['id']).toList();
            expect(got, hasLength(1), reason: name);
            expectSubset(got.single['result'] as Map, want['result'] as Map, name);
          } else if (st.containsKey('disconnect')) {
            core.disconnectRunner();
          } else if (st.containsKey('expect_engine_scale')) {
            expect(core.engineScale, closeTo((st['expect_engine_scale'] as num).toDouble(), 1e-9), reason: name);
          } else if (st.containsKey('handler_refuses')) {
            expect(hooked, isTrue, reason: '$name: handler_refuses needs a handler session');
            refuses = st['handler_refuses'] as bool;
          } else if (st.containsKey('expect_handler_scale')) {
            expect(hooked, isTrue, reason: '$name: expect_handler_scale needs a handler session');
            expect(lastHandlerScale, isNotNull, reason: name);
            expect(lastHandlerScale!, closeTo((st['expect_handler_scale'] as num).toDouble(), 1e-9), reason: name);
          } else {
            fail('$name: unknown step $st');
          }
        }
      }
    });

    test('hello modes for a code first SDK', () {
      final rows = (vectors['hello_modes']['cases'] as List).where((c) => c['engine_clock'] == false).toList();
      expect(rows, isNotEmpty);
      for (final c in rows) {
        final mode = playtestHelloMode(hasHandler: c['handler'] as bool, unscaledTimeStops: c['unscaled_time_stops'] as bool);
        expect(mode, equals(c['expect']), reason: c['name'] as String);
        final info = playtestHelloInfo(sdk: 'flutter', sdkVersion: '1', engine: 'Flutter', hasHandler: c['handler'] as bool, unscaledTimeStops: c['unscaled_time_stops'] as bool);
        expectSubset(info, c['expect'] as Map, c['name'] as String);
      }
    });

    test('handshake proofs', () {
      final proofs = (vectors['handshake'] as Map)['proofs'] as List;
      expect(proofs, isNotEmpty);
      for (final p in proofs) {
        expect(playtestProof(p['nonce'] as String, p['label'] as String, p['challenge'] as String), p['proof']);
      }
    });

    final game = (vectors['handshake'] as Map)['game'] as Map;

    PlaytestSession session(Captured out, PlaytestTimeCore core) => PlaytestSession(
          nonce: game['nonce'] as String,
          runId: game['run_id'] as String,
          core: core,
          send: out.add,
          gameChallenge: game['game_challenge'] as String,
          helloInfo: () => playtestHelloInfo(sdk: 'flutter', sdkVersion: sdkVersion, engine: 'Flutter', hasHandler: true, unscaledTimeStops: false),
        );

    test('handshake: the game accepts the one good answer and sends the right proof', () {
      final out = Captured();
      final s = session(out, PlaytestTimeCore())..start();
      final hello = out.lines.single;
      expect(hello['method'], 'hello');
      expect(hello['id'], 0);
      final params = hello['params'] as Map;
      expect(params['protocol'], 1);
      expect(params['game_challenge'], game['game_challenge']);
      expect(params['run_id'], game['run_id']);
      expect(jsonEncode(hello).contains(game['nonce'] as String), isFalse);
      final accept = game['accept'] as Map;
      s.receive(utf8.encode('${jsonEncode(accept['answer'])}\n'));
      expect(s.closed, isFalse);
      expect(s.authenticated, isTrue);
      expect(out.lines, hasLength(2));
      expect(out.lines[1], {
        'jsonrpc': '2.0',
        'method': 'hello_proof',
        'params': {'game_proof': accept['game_proof']},
      });
      expect(verifyRunnerAnswer(accept['answer'], game['nonce'] as String, game['game_challenge'] as String), accept['game_proof']);
      // Now requests are obeyed.
      s.receive(utf8.encode('{"jsonrpc":"2.0","id":1,"method":"pause"}\n'));
      expect((out.lines.last['result'] as Map)['paused'], isTrue);
    });

    test('handshake: every refused answer closes and resumes', () {
      final rejects = game['rejects'] as List;
      expect(rejects.length, greaterThanOrEqualTo(20));
      for (final r in rejects) {
        final name = r['name'] as String;
        final out = Captured();
        final core = PlaytestTimeCore();
        // Stand in for a game held paused when the bad line arrives, so the
        // close visibly gives the clock back.
        core.paused = true;
        var closes = 0;
        final s = PlaytestSession(
          nonce: game['nonce'] as String,
          runId: game['run_id'] as String,
          core: core,
          send: out.add,
          gameChallenge: game['game_challenge'] as String,
          onClose: () => closes++,
          helloInfo: () => playtestHelloInfo(sdk: 'flutter', sdkVersion: sdkVersion, engine: 'Flutter', hasHandler: true, unscaledTimeStops: false),
        )..start();
        s.receive(utf8.encode('${r['line']}\n'));
        expect(s.closed, isTrue, reason: name);
        expect(s.authenticated, isFalse, reason: name);
        expect(closes, 1, reason: name);
        expect(out.lines, hasLength(1), reason: '$name: only the hello was sent');
        expect(core.paused, isFalse, reason: name);
        expect(core.engineScale, 1.0, reason: name);
        expect(verifyRunnerAnswer(_tryDecode(r['line'] as String), game['nonce'] as String, game['game_challenge'] as String), isNull, reason: name);
      }
    });
  });

  group('core', () {
    test('a handler is called with the scale and can refuse', () {
      final calls = <double>[];
      var allow = true;
      final core = PlaytestTimeCore(apply: (s) {
        calls.add(s);
        return allow;
      });
      expect((core.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'pause'})!['result'] as Map)['paused'], isTrue);
      core.handle({'jsonrpc': '2.0', 'id': 2, 'method': 'time_scale', 'params': {'scale': 0.5}});
      core.handle({'jsonrpc': '2.0', 'id': 3, 'method': 'resume'});
      expect(calls, [0.0, 0.5]);
      allow = false;
      final refused = core.handle({'jsonrpc': '2.0', 'id': 4, 'method': 'pause'})!;
      expect((refused['error'] as Map)['code'], -32000);
      expect(core.paused, isFalse);
      final thrown = PlaytestTimeCore(apply: (_) => throw StateError('no'));
      expect((thrown.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'pause'})!['error'] as Map)['code'], -32000);
      expect(thrown.paused, isFalse);
    });

    test('the watchdog resumes even when the handler refuses', () {
      var allow = true;
      final core = PlaytestTimeCore(apply: (_) => allow);
      core.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'pause', 'params': {'timeout_ms': 1000}});
      allow = false;
      core.frame(1000);
      expect(core.paused, isFalse);
      expect(core.engineScale, 1.0);
      final note = core.take().single;
      expect(note['method'], 'auto_resumed');
      expect((note['params'] as Map)['handler_refused'], isTrue);
      core.frame(1000);
      expect(core.take(), isEmpty, reason: 'no retry');
    });

    test('the watchdog ends a pause when the handler throws', () {
      final core = PlaytestTimeCore(apply: (s) => s == 0 ? true : throw StateError('no'));
      core.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'pause', 'params': {'timeout_ms': 1000}});
      core.frame(1000);
      expect(core.paused, isFalse);
      expect((core.take().single['params'] as Map)['handler_refused'], isTrue);
    });

    test('the watchdog says handler_refused false with no handler', () {
      final core = PlaytestTimeCore();
      core.handle({'jsonrpc': '2.0', 'id': 1, 'method': 'pause', 'params': {'timeout_ms': 1000}});
      core.frame(1000);
      expect((core.take().single['params'] as Map)['handler_refused'], isFalse);
    });

    test('an integral float is an integer', () {
      final core = PlaytestTimeCore();
      final a = core.handle({'jsonrpc': '2.0', 'id': 1.0, 'method': 'pause', 'params': {'timeout_ms': 1000.0}})!;
      expect(a['id'], 1);
      expect((a['result'] as Map)['paused'], isTrue);
      expect((core.handle({'jsonrpc': '2.0', 'id': 2, 'method': 'advance', 'params': {'ms': 1.5}})!['error'] as Map)['code'], -32602);
    });

    test('hello info: capabilities only with a handler', () {
      final none = playtestHelloInfo(sdk: 'flutter', sdkVersion: '1', engine: 'Flutter', hasHandler: false, unscaledTimeStops: false);
      expect(none['capabilities'], isEmpty);
      expect(none['pause_mode'], 'none');
      expect(none['unscaled_time'], 'unknown');
      final some = playtestHelloInfo(sdk: 'flutter', sdkVersion: '1', engine: 'Flutter', hasHandler: true, unscaledTimeStops: true);
      expect(some['capabilities'], ['pause', 'resume', 'time_scale', 'advance', 'state']);
      expect(some['pause_mode'], 'callback');
      expect(some['unscaled_time'], 'stops');
    });
  });

  group('session lines', () {
    final game = (vectors['handshake'] as Map)['game'] as Map;
    PlaytestSession authed(Captured out, PlaytestTimeCore core) {
      final s = PlaytestSession(
        nonce: game['nonce'] as String,
        runId: game['run_id'] as String,
        core: core,
        send: out.add,
        gameChallenge: game['game_challenge'] as String,
        helloInfo: () => const {},
      )..start();
      s.receive(utf8.encode('${jsonEncode((game['accept'] as Map)['answer'])}\n'));
      expect(s.authenticated, isTrue);
      return s;
    }

    test('a line over the cap closes and resumes', () {
      final core = PlaytestTimeCore();
      final s = authed(Captured(), core);
      s.receive(utf8.encode('{"jsonrpc":"2.0","id":1,"method":"pause"}\n'));
      expect(core.paused, isTrue);
      s.receive(List<int>.filled(playtestMaxLineBytes + 1, 0x20));
      expect(s.closed, isTrue);
      expect(core.paused, isFalse);
    });

    test('a line of exactly the cap is read', () {
      final out = Captured();
      final s = authed(out, PlaytestTimeCore());
      const request = '{"jsonrpc":"2.0","id":7,"method":"state"}';
      s.receive(utf8.encode('${request.padRight(playtestMaxLineBytes)}\n'));
      expect(s.closed, isFalse);
      expect(out.lines.last['id'], 7);
    });

    test('bytes that are not UTF-8 close', () {
      final s = authed(Captured(), PlaytestTimeCore());
      s.receive([0x7b, 0xff, 0xfe, 0x7d, 10]);
      expect(s.closed, isTrue);
    });

    test('a non-object line after the handshake closes', () {
      final s = authed(Captured(), PlaytestTimeCore());
      s.receive(utf8.encode('[1]\n'));
      expect(s.closed, isTrue);
    });

    test('requests wait while an advance runs and are answered in order', () {
      final out = Captured();
      final core = PlaytestTimeCore();
      final s = authed(out, core);
      s.receive(utf8.encode('{"jsonrpc":"2.0","id":1,"method":"advance","params":{"ms":50}}\n{"jsonrpc":"2.0","id":2,"method":"state"}\n'));
      expect(out.lines.where((l) => l.containsKey('id') && l['id'] != 0), isEmpty);
      s.tick(30);
      s.tick(30);
      final answers = out.lines.where((l) => l['id'] == 1 || l['id'] == 2).toList();
      expect(answers.map((a) => a['id']), [1, 2]);
      expect((answers[0]['result'] as Map)['advanced_ms'], 60);
      expect((answers[1]['result'] as Map)['paused'], isTrue);
    });
  });

  group('loopback socket', () {
    test('inert without the runner variables', () {
      expect(PlaytestSocketChannel.start(sdk: 'flutter', sdkVersion: sdkVersion, engine: 'Flutter', environment: const {}), isNull);
      expect(
          PlaytestSocketChannel.start(sdk: 'flutter', sdkVersion: sdkVersion, engine: 'Flutter', switchedOff: true, environment: {
            'RAVENSIGHT_PLAYTEST_CONTROL': 'tcp://127.0.0.1:47123/${'0' * 64}',
            'RAVENSIGHT_PLAYTEST_TOKEN': 'pt_x',
            'RAVENSIGHT_PLAYTEST_RUN_ID': 'run_1',
          }),
          isNull);
    });

    test('handshake, pause, advance, and losing the runner resumes', () async {
      final runner = await FakeRunner.start();
      final scales = <double>[];
      final channel = PlaytestSocketChannel.start(
        sdk: 'flutter',
        sdkVersion: sdkVersion,
        engine: 'Flutter',
        environment: runner.env,
        handler: (s) {
          scales.add(s);
          return true;
        },
        frameInterval: const Duration(milliseconds: 5),
      )!;
      final hello = await runner.next();
      final params = hello['params'] as Map;
      expect(params['capabilities'], contains('advance'));
      expect(params['pause_mode'], 'callback');
      expect(jsonEncode(hello).contains(runner.nonce), isFalse);
      final runnerChallenge = newPlaytestChallenge();
      runner.send({
        'jsonrpc': '2.0',
        'id': 0,
        'result': {'protocol': 1, 'runner_proof': playtestProof(runner.nonce, 'runner', params['game_challenge'] as String), 'runner_challenge': runnerChallenge},
      });
      final proof = await runner.next();
      expect(proof['method'], 'hello_proof');
      expect(sameHex((proof['params'] as Map)['game_proof'], playtestProof(runner.nonce, 'game', runnerChallenge)), isTrue);

      runner.send({'jsonrpc': '2.0', 'id': 1, 'method': 'pause'});
      final paused = await runner.next();
      expect((paused['result'] as Map)['paused'], isTrue);
      expect(channel.engineScale, 0.0);

      runner.send({'jsonrpc': '2.0', 'id': 2, 'method': 'advance', 'params': {'ms': 50}});
      final advanced = await runner.next();
      expect(advanced['id'], 2);
      final result = advanced['result'] as Map;
      expect(result['paused'], isTrue);
      expect(result['advanced_ms'] as num, greaterThanOrEqualTo(50));
      expect(channel.engineScale, 0.0);

      await runner.closeClient();
      await _until(() => channel.closed);
      expect(channel.engineScale, 1.0);
      expect(scales.first, 0.0);
      expect(scales.last, 1.0);
      await runner.stop();
    });

    test('a wrong runner proof closes without obeying', () async {
      final runner = await FakeRunner.start();
      final channel = PlaytestSocketChannel.start(
        sdk: 'flutter',
        sdkVersion: sdkVersion,
        engine: 'Flutter',
        environment: runner.env,
        handler: (_) => true,
        frameInterval: const Duration(milliseconds: 5),
      )!;
      await runner.next();
      runner.send({
        'jsonrpc': '2.0',
        'id': 0,
        'result': {'protocol': 1, 'runner_proof': '0' * 64, 'runner_challenge': newPlaytestChallenge()},
      });
      runner.send({'jsonrpc': '2.0', 'id': 1, 'method': 'pause'});
      await _until(() => channel.closed);
      await runner.clientDone;
      expect(runner.received, hasLength(1), reason: 'only the hello');
      expect(channel.engineScale, 1.0);
      await runner.stop();
    });

    test('no runner listening: gives up after the retry budget and stays inert', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      await server.close();
      final channel = PlaytestSocketChannel.start(sdk: 'flutter', sdkVersion: sdkVersion, engine: 'Flutter', environment: {
        'RAVENSIGHT_PLAYTEST_CONTROL': 'tcp://127.0.0.1:$port/${newPlaytestChallenge()}',
        'RAVENSIGHT_PLAYTEST_TOKEN': 'pt_x',
        'RAVENSIGHT_PLAYTEST_RUN_ID': 'run_1',
      })!;
      final sw = Stopwatch()..start();
      await _until(() => channel.closed, limit: const Duration(seconds: 20));
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(9000));
      expect(channel.engineScale, 1.0);
    }, timeout: const Timeout(Duration(seconds: 30)));
  });
}

Object? _tryDecode(String line) {
  try {
    return jsonDecode(line);
  } catch (_) {
    return null;
  }
}

Future<void> _until(bool Function() done, {Duration limit = const Duration(seconds: 5)}) async {
  final sw = Stopwatch()..start();
  while (!done()) {
    if (sw.elapsed > limit) fail('timed out waiting');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// The runner's end, just enough for the tests: listens on loopback,
/// accepts one game, reads lines.
class FakeRunner {
  FakeRunner._(this.server, this.nonce);
  final ServerSocket server;
  final String nonce;
  Socket? client;
  final List<Map<String, dynamic>> received = [];
  final StreamController<Map<String, dynamic>> _lines = StreamController();
  late final StreamIterator<Map<String, dynamic>> _it = StreamIterator(_lines.stream);
  final Completer<void> _clientDone = Completer();

  Future<void> get clientDone => _clientDone.future;

  static Future<FakeRunner> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final runner = FakeRunner._(server, newPlaytestChallenge());
    server.listen((socket) {
      runner.client = socket;
      var buffer = '';
      socket.cast<List<int>>().transform(utf8.decoder).listen((chunk) {
        buffer += chunk;
        int end;
        while ((end = buffer.indexOf('\n')) != -1) {
          final m = jsonDecode(buffer.substring(0, end)) as Map<String, dynamic>;
          buffer = buffer.substring(end + 1);
          runner.received.add(m);
          runner._lines.add(m);
        }
      }, onDone: () {
        if (!runner._clientDone.isCompleted) runner._clientDone.complete();
      }, onError: (Object _) {
        if (!runner._clientDone.isCompleted) runner._clientDone.complete();
      });
    });
    return runner;
  }

  Map<String, String> get env => {
        'RAVENSIGHT_PLAYTEST_CONTROL': 'tcp://127.0.0.1:${server.port}/$nonce',
        'RAVENSIGHT_PLAYTEST_TOKEN': 'pt_x',
        'RAVENSIGHT_PLAYTEST_RUN_ID': 'run_1',
      };

  Future<Map<String, dynamic>> next() async {
    final ok = await _it.moveNext().timeout(const Duration(seconds: 5));
    if (!ok) fail('runner: no more lines');
    return _it.current;
  }

  void send(Object message) => client!.add(utf8.encode('${jsonEncode(message)}\n'));

  Future<void> closeClient() async {
    await client!.close();
  }

  Future<void> stop() async {
    client?.destroy();
    await server.close();
    await _it.cancel();
  }
}
