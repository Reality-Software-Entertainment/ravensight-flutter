// The playtest pause hook's 3D view (PAUSE_HOOK_CONTRACT.md section 9)
// against the view3d section of the shared vectors (a byte identical copy of
// the platform's docs/playtest/pause-hook-vectors.json), plus a real
// loopback socket whose hello offers the view and whose state answers it.
import 'dart:convert';
import 'dart:io';

import 'package:ravensight_core/playtest_io.dart';
import 'package:ravensight_core/ravensight_core.dart' show sdkVersion;
import 'package:test/test.dart';

import 'playtest_control_test.dart' show FakeRunner;

final Map<String, dynamic> view3d =
    (jsonDecode(File('test/fixtures/pause-hook-vectors.json').readAsStringSync()) as Map<String, dynamic>)['view3d'] as Map<String, dynamic>;

/// A vectors view with the "NaN" and infinity strings as numbers.
Object? numbers(Object? value) {
  if (value == 'NaN') return double.nan;
  if (value == 'Infinity') return double.infinity;
  if (value == '-Infinity') return double.negativeInfinity;
  if (value is List) return value.map(numbers).toList();
  if (value is Map) return value.map((k, v) => MapEntry(k as String, numbers(v)));
  return value;
}

Map<String, Object?> viewOf(Object? value) => numbers(value) as Map<String, Object?>;

/// Exact key sets, exact booleans and strings, numbers within 0.001.
void same(Object? actual, Object? expected, String where) {
  if (expected is num) {
    expect(actual, isA<num>(), reason: where);
    expect(((actual as num) - expected).abs() <= 0.001, isTrue, reason: '$where: $actual vs $expected');
    expect(actual is double && actual.isNegative && actual == 0, isFalse, reason: '$where is -0');
  } else if (expected is List) {
    expect(actual, isA<List>(), reason: where);
    expect((actual as List).length, expected.length, reason: '$where length');
    for (var i = 0; i < expected.length; i++) {
      same(actual[i], expected[i], '$where[$i]');
    }
  } else if (expected is Map) {
    expect(actual, isA<Map>(), reason: where);
    final a = actual as Map;
    expect(a.keys.map((k) => k as String).toSet(), expected.keys.map((k) => k as String).toSet(), reason: '$where keys');
    for (final k in expected.keys) {
      same(a[k], expected[k], '$where.$k');
    }
  } else {
    expect(actual, expected, reason: where);
  }
}

Map<String, Object?> baseView() => viewOf((view3d['encode'] as List).first['view']);

void main() {
  test('view3d limits match the vectors', () {
    final l = view3d['limits'] as Map;
    expect(playtestView3dMaxBytes, l['max_bytes']);
    expect(playtestView3dMaxNameChars, l['max_name_chars']);
    expect(playtestView3dMaxAbs, l['max_abs']);
    expect(playtestView3dMinDirectionLength, l['min_direction_length']);
    expect(playtestView3dDecimals, l['decimals']);
    final maxAbs = (l['max_abs'] as num).toDouble();
    final at = baseView();
    (at['player'] as Map)['position'] = [maxAbs, 0, -maxAbs];
    same((encodePlaytestView3d(at)!['player'] as Map)['position'], [maxAbs, 0, -maxAbs], 'at the limit');
    (at['player'] as Map)['position'] = [maxAbs + 0.01, 0, 0];
    expect(encodePlaytestView3d(at), isNull);
    final minLength = (l['min_direction_length'] as num).toDouble();
    final tiny = baseView();
    (tiny['camera'] as Map)['forward'] = [0, 0, -minLength];
    same((encodePlaytestView3d(tiny)!['camera'] as Map)['forward'], [0, 0, -1], 'minimum direction');
    (tiny['camera'] as Map)['forward'] = [0, 0, -minLength / 2];
    expect(encodePlaytestView3d(tiny), isNull);
    // A name is cut at max_name_chars code points, not UTF-16 units.
    final wide = baseView();
    (wide['player'] as Map)['name'] = '\u{1F426}' * ((l['max_name_chars'] as int) + 5);
    expect(((encodePlaytestView3d(wide)!['player'] as Map)['name'] as String).runes.length, l['max_name_chars']);
  });

  test('view3d.encode: every row', () {
    final rows = view3d['encode'] as List;
    expect(rows, isNotEmpty);
    for (final row in rows) {
      final got = encodePlaytestView3d(numbers(row['view']));
      if (row['expect'] == null) {
        expect(got, isNull, reason: row['name'] as String);
      } else {
        same(got, row['expect'], row['name'] as String);
      }
    }
  });

  test('view3d.encode: odd inputs, rounding and booleans', () {
    expect(encodePlaytestView3d(null), isNull);
    expect(encodePlaytestView3d('view'), isNull);
    expect(encodePlaytestView3d(const <Object?>[]), isNull);
    expect(encodePlaytestView3d({'camera': null}), isNull);
    final strings = baseView();
    (strings['camera'] as Map)['position'] = ['0', 1, 2];
    expect(encodePlaytestView3d(strings), isNull, reason: 'a number written as a string is not a number');
    final half = baseView();
    (half['player'] as Map)['velocity'] = [-0.0004, 0.0025, -0.0025];
    final v = (encodePlaytestView3d(half)!['player'] as Map)['velocity'] as List;
    expect((v[0] as double).isNegative, isFalse, reason: 'never -0');
    same(v.sublist(1), [0.003, -0.003], 'half away from zero');
    final truthy = baseView();
    truthy['game_paused'] = 1;
    (truthy['player'] as Map)['grounded'] = 'yes';
    (truthy['camera'] as Map)['obstructed'] = 1;
    (truthy['camera'] as Map)['obstructed_by'] = 'Wall';
    final t = encodePlaytestView3d(truthy)!;
    expect(t['game_paused'], isFalse);
    expect((t['player'] as Map)['grounded'], isFalse);
    expect((t['camera'] as Map)['obstructed'], isFalse);
    expect((t['camera'] as Map).containsKey('obstructed_by'), isFalse);
    // The byte cap is measured as UTF-8; the name caps keep a real view under it.
    final big = baseView();
    (big['player'] as Map)['name'] = '\u{10FFFF}' * 64;
    (big['camera'] as Map)['obstructed'] = true;
    (big['camera'] as Map)['obstructed_by'] = '\u{10FFFF}' * 64;
    final encoded = encodePlaytestView3d(big)!;
    expect(utf8.encode(jsonEncode(encoded)).length, lessThanOrEqualTo(playtestView3dMaxBytes));
  });

  test('view3d.hello: the capability helper on every row, the code first rows through the hello', () {
    final rows = view3d['hello'] as List;
    expect(rows.where((r) => r['engine_clock'] == false), isNotEmpty);
    const engine = {
      'pause_mode': 'engine',
      'capabilities': ['pause', 'resume', 'time_scale', 'advance', 'state'],
    };
    for (final row in rows) {
      final hasHandler = row['handler'] as bool;
      final offered = row['view3d'] as bool;
      final mode = row['engine_clock'] == true ? engine : playtestHelloMode(hasHandler: hasHandler, unscaledTimeStops: false);
      expect(playtestHelloCapabilities(mode, view3d: offered), (row['expect'] as Map)['capabilities'], reason: row['name'] as String);
      if (row['engine_clock'] == false) {
        final info = playtestHelloInfo(sdk: 'flutter', sdkVersion: sdkVersion, engine: 'Flutter', hasHandler: hasHandler, unscaledTimeStops: false, hasView: offered);
        expect(info['capabilities'], (row['expect'] as Map)['capabilities'], reason: '${row['name']} (hello)');
      }
    }
    expect(playtestHelloCapabilities(const {'pause_mode': 'none', 'capabilities': <String>[]}, view3d: true), isEmpty);
  });

  test('view3d.requests: every row', () {
    final rows = view3d['requests'] as List;
    expect(rows, isNotEmpty);
    for (final row in rows) {
      final name = row['name'] as String;
      final view = row['view'] == null ? null : viewOf(row['view']);
      final PlaytestViewProvider? provider = switch (row['provider']) {
        'view' => () => view,
        'no_view' => () => null,
        'throws' => () => throw StateError('no camera yet'),
        'none' => null,
        _ => throw StateError('$name: provider ${row['provider']}'),
      };
      final core = PlaytestTimeCore(view: provider);
      if (row['start'] == 'paused') {
        expect((core.handle({'jsonrpc': '2.0', 'id': 99, 'method': 'pause'})!['result'] as Map)['paused'], isTrue);
      }
      final answer = core.handle(row['request'])!;
      final expected = row['expect'] as Map;
      if (expected.containsKey('error')) {
        expect((answer['error'] as Map)['code'], expected['error'], reason: name);
        expect(answer.containsKey('result'), isFalse, reason: name);
        (expected['after'] as Map).forEach((k, v) => expect(core.state()[k], v, reason: '$name after.$k'));
        continue;
      }
      expect(answer['id'], (row['request'] as Map)['id'], reason: name);
      final result = answer['result'] as Map;
      (expected['result'] as Map).forEach((k, v) => expect(result[k], v, reason: '$name result.$k'));
      if (expected['no_view3d'] == true) {
        expect(result.containsKey('view3d'), isFalse, reason: '$name: no view3d key');
      } else {
        expect(result.containsKey('view3d'), isTrue, reason: '$name: a view3d key');
        if (expected['view3d'] == null) {
          expect(result['view3d'], isNull, reason: name);
        } else {
          same(result['view3d'], expected['view3d'], name);
        }
      }
    }
  });

  test('a provider that throws never fails the request and still re-arms the watchdog', () {
    var calls = 0;
    final core = PlaytestTimeCore(view: () {
      calls += 1;
      throw StateError('boom');
    });
    core.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'pause',
      'params': {'timeout_ms': 1000},
    });
    core.frame(800);
    final answer = core.handle({
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'state',
      'params': {'view3d': true},
    })!;
    expect(calls, 1);
    final result = answer['result'] as Map;
    expect(result.containsKey('view3d'), isTrue);
    expect(result['view3d'], isNull);
    expect(result['paused'], isTrue);
    // Re-armed at 800 ms: 800 more ms is still inside the new 1,000 ms window.
    core.frame(800);
    expect(core.paused, isTrue);
    expect(core.take(), isEmpty);
    core.frame(300);
    expect(core.paused, isFalse);
    expect((core.take().single['params'] as Map)['reason'], 'timeout');
    // Clearing the provider answers the plain state.
    core.view = null;
    expect(
        (core.handle({
          'jsonrpc': '2.0',
          'id': 3,
          'method': 'state',
          'params': {'view3d': true},
        })!['result'] as Map)
            .containsKey('view3d'),
        isFalse);
  });

  test('a view3d that is not a boolean changes nothing, even with a pending watchdog', () {
    final core = PlaytestTimeCore(view: () => null);
    core.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'pause',
      'params': {'timeout_ms': 1000},
    });
    core.frame(800);
    for (final bad in [null, 'yes', 1, <String, Object?>{}, <Object?>[]]) {
      final answer = core.handle({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'state',
        'params': {'view3d': bad},
      })!;
      expect((answer['error'] as Map)['code'], -32602, reason: '$bad');
    }
    core.frame(300);
    expect(core.paused, isFalse, reason: 'the refused requests did not re-arm the watchdog');
  });

  test('loopback: the hello offers the view and a state request answers it', () async {
    final runner = await FakeRunner.start();
    final row = (view3d['encode'] as List).first as Map;
    Map<String, Object?>? current = viewOf(row['view']);
    final channel = PlaytestSocketChannel.start(
      sdk: 'flutter',
      sdkVersion: sdkVersion,
      engine: 'Flutter',
      environment: runner.env,
      handler: (_) => true,
      viewProvider: () => current,
      frameInterval: const Duration(milliseconds: 5),
    )!;
    final hello = await runner.next();
    final params = hello['params'] as Map;
    expect(params['capabilities'], ['pause', 'resume', 'time_scale', 'advance', 'state', 'view3d']);
    final runnerChallenge = newPlaytestChallenge();
    runner.send({
      'jsonrpc': '2.0',
      'id': 0,
      'result': {'protocol': 1, 'runner_proof': playtestProof(runner.nonce, 'runner', params['game_challenge'] as String), 'runner_challenge': runnerChallenge},
    });
    expect((await runner.next())['method'], 'hello_proof');

    runner.send({'jsonrpc': '2.0', 'id': 1, 'method': 'state'});
    expect(((await runner.next())['result'] as Map).containsKey('view3d'), isFalse);
    runner.send({
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'state',
      'params': {'view3d': true},
    });
    same(((await runner.next())['result'] as Map)['view3d'], row['expect'], 'loopback view');
    current = null;
    runner.send({
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'state',
      'params': {'view3d': true},
    });
    final none = (await runner.next())['result'] as Map;
    expect(none.containsKey('view3d'), isTrue);
    expect(none['view3d'], isNull);
    channel.setViewProvider(() => throw StateError('loading'));
    runner.send({
      'jsonrpc': '2.0',
      'id': 4,
      'method': 'state',
      'params': {'view3d': true},
    });
    expect(((await runner.next())['result'] as Map)['view3d'], isNull);
    expect(channel.closed, isFalse);
    channel.close();
    await runner.stop();
  });

  test('loopback: a view provider without a time handler is not offered', () async {
    final runner = await FakeRunner.start();
    final channel = PlaytestSocketChannel.start(
      sdk: 'flutter',
      sdkVersion: sdkVersion,
      engine: 'Flutter',
      environment: runner.env,
      viewProvider: () => null,
      frameInterval: const Duration(milliseconds: 5),
    )!;
    final params = (await runner.next())['params'] as Map;
    expect(params['capabilities'], isEmpty);
    expect(params['pause_mode'], 'none');
    channel.close();
    await runner.stop();
  });
}
