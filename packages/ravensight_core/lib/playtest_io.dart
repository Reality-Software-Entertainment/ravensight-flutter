/// The playtest pause hook's socket, for dart:io platforms only (the web
/// build never imports this library). See `src/playtest_control.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'src/playtest_control.dart';

export 'src/playtest_control.dart';

/// Whether this process may open the channel: the runner's three variables,
/// a desktop platform, and the game's switch on.
bool playtestControlActive({Map<String, String>? environment, bool switchedOff = false}) {
  final desktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  return shouldActivatePlaytestControl(environment ?? Platform.environment, platform: desktop ? 'desktop' : 'mobile', switchedOff: switchedOff);
}

/// The game's end of the channel over a loopback socket. Connects to the
/// runner with retries (every 250 ms, at most 40 attempts), runs the mutual
/// handshake and answers requests. It never blocks: everything runs on
/// socket events and a light timer. Any error, close or bad line resumes
/// the game and ends the channel for good.
class PlaytestSocketChannel implements RsPlaytestChannel {
  PlaytestSocketChannel._(this._control, this._runId, this._sdk, this._sdkVersion, this._engine, {Duration frameInterval = const Duration(milliseconds: 16)})
      : _frameInterval = frameInterval {
    core = PlaytestTimeCore();
  }

  /// Starts the channel when [playtestControlActive] holds, else returns
  /// null and does nothing at all.
  static PlaytestSocketChannel? start({
    required String sdk,
    required String sdkVersion,
    required String engine,
    Map<String, String>? environment,
    bool switchedOff = false,
    bool Function(double scale)? handler,
    bool unscaledTimeStops = false,
    PlaytestViewProvider? viewProvider,
    PlaytestFrameProvider? frameProvider,
    Duration frameInterval = const Duration(milliseconds: 16),
  }) {
    final env = environment ?? Platform.environment;
    if (!playtestControlActive(environment: env, switchedOff: switchedOff)) return null;
    final control = parsePlaytestControl(env['RAVENSIGHT_PLAYTEST_CONTROL'])!;
    final channel = PlaytestSocketChannel._(control, env['RAVENSIGHT_PLAYTEST_RUN_ID']!, sdk, sdkVersion, engine, frameInterval: frameInterval);
    channel.setHandler(handler, unscaledTimeStops: unscaledTimeStops);
    channel.setViewProvider(viewProvider);
    channel.setFrameProvider(frameProvider);
    channel._run();
    return channel;
  }

  final PlaytestControlString _control;
  final String _runId;
  final String _sdk;
  final String _sdkVersion;
  final String _engine;
  final Duration _frameInterval;
  late final PlaytestTimeCore core;
  PlaytestSession? session;
  Socket? _socket;
  Timer? _timer;
  bool _closed = false;
  bool _unscaledTimeStops = false;
  final Stopwatch _clock = Stopwatch()..start();
  int _lastFrameUs = 0;
  int _lastEngineFrameUs = -1000000000;

  bool get closed => _closed;

  @override
  double get engineScale => core.engineScale;

  @override
  void setHandler(bool Function(double scale)? handler, {bool unscaledTimeStops = false}) {
    core.apply = handler;
    _unscaledTimeStops = unscaledTimeStops;
  }

  @override
  void setViewProvider(PlaytestViewProvider? provider) {
    core.view = provider;
  }

  @override
  void setFrameProvider(PlaytestFrameProvider? provider) {
    core.frameProvider = provider;
  }

  Map<String, Object?> _helloInfo() => playtestHelloInfo(
        sdk: _sdk,
        sdkVersion: _sdkVersion,
        engine: _engine,
        hasHandler: core.apply != null,
        unscaledTimeStops: _unscaledTimeStops,
        hasView: core.view != null,
        hasFrame: core.frameProvider != null,
      );

  void _frame() {
    if (_closed) return;
    final now = _clock.elapsedMicroseconds;
    final realMs = (now - _lastFrameUs) / 1000.0;
    _lastFrameUs = now;
    final s = session;
    if (s != null) {
      s.tick(realMs);
    } else {
      core.frame(realMs);
    }
  }

  @override
  void engineFrame() {
    _lastEngineFrameUs = _clock.elapsedMicroseconds;
    _frame();
  }

  Future<void> _run() async {
    // A paused game may draw no frames at all, so a timer keeps the clock,
    // the watchdog and advance moving when the engine is quiet.
    _timer = Timer.periodic(_frameInterval, (_) {
      if (_clock.elapsedMicroseconds - _lastEngineFrameUs > 100000) _frame();
    });
    Socket? socket;
    for (var attempt = 0; attempt < playtestConnectAttempts && !_closed; attempt++) {
      final started = _clock.elapsedMilliseconds;
      try {
        socket = await Socket.connect(InternetAddress.loopbackIPv4, _control.port, timeout: const Duration(milliseconds: playtestConnectIntervalMs));
        break;
      } catch (_) {
        final wait = playtestConnectIntervalMs - (_clock.elapsedMilliseconds - started);
        if (wait > 0) await Future<void>.delayed(Duration(milliseconds: wait));
      }
    }
    if (socket == null || _closed) {
      socket?.destroy();
      close();
      return;
    }
    _socket = socket;
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    final s = PlaytestSession(
      nonce: _control.nonce,
      runId: _runId,
      core: core,
      helloInfo: _helloInfo,
      send: (line) => socket!.add(utf8.encode('$line\n')),
      onClose: close,
    );
    session = s;
    socket.done.then((_) => close(), onError: (Object _) => close());
    socket.listen(s.receive, onError: (Object _) => close(), onDone: close, cancelOnError: true);
    s.start();
  }

  /// Ends the channel for good and gives the game its own clock back.
  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    final s = session;
    if (s != null) {
      s.close();
    } else {
      core.disconnectRunner();
    }
    _socket?.destroy();
    _socket = null;
  }
}
