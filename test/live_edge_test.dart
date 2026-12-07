import 'dart:async';
import 'dart:math' show max;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mebius/mebius.dart';
import 'package:mebius/src/internal/gateway_signaling.dart';
import 'package:mebius/src/internal/recovery.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _step = Duration(milliseconds: 100);
const _tick = Duration(seconds: 2);

/// A live CDN stream as a platform player sees it: a segment is published
/// every [segment], the player opens [hold] behind the newest one (AVPlayer's
/// hold-back), plays at 1x while it has buffer, and resumes once a segment is
/// buffered again. During an outage nothing new is buffered.
class _Live {
  _Live({required this.segment, required this.hold}) {
    playhead = buffered - hold;
  }

  final Duration segment;
  final Duration hold;

  /// Wall clock, starting a minute into the broadcast.
  Duration t = const Duration(minutes: 1);
  late Duration playhead;
  Duration forward = Duration.zero;
  final List<(Duration, Duration)> outages = [];
  bool _stalled = false;
  int stalls = 0;

  Duration _edgeAt(Duration at) =>
      segment * (at.inMicroseconds ~/ segment.inMicroseconds);

  Duration get buffered {
    for (final (from, until) in outages) {
      if (t >= from && t < until) {
        return _edgeAt(from);
      }
    }
    return _edgeAt(t);
  }

  Duration get ahead => buffered - playhead;

  /// How far behind the newest published segment the picture is.
  Duration get latency => _edgeAt(t) - playhead;

  void outage(Duration length) => outages.add((t, t + length));

  void advance(Duration by) {
    for (var i = 0; i < by.inMilliseconds ~/ _step.inMilliseconds; i++) {
      t += _step;
      if (_stalled && ahead >= segment) {
        _stalled = false;
      }
      if (!_stalled && playhead + _step <= buffered) {
        playhead += _step;
        forward += _step;
      } else if (!_stalled) {
        _stalled = true;
        stalls += 1;
      }
    }
  }

  void skip(Duration by) {
    playhead += by;
    forward += by;
  }
}

/// Feeds [live] to a tracker every 2 s for [watch], applying its skips.
/// [during] runs at the given offsets (from the start of the run).
List<Duration> _run(
  _Live live,
  LiveEdgeTracker edge, {
  required Duration watch,
  Map<Duration, void Function()> during = const {},
  Duration threshold = kHlsCatchUpDrift,
}) {
  final skips = <Duration>[];
  for (var at = Duration.zero; at < watch; at += _tick) {
    during[at]?.call();
    live.advance(_tick);
    final skip = edge.tick(
      progress: live.forward.inMilliseconds,
      ahead: live.ahead,
      threshold: threshold,
    );
    if (skip != null) {
      skips.add(skip);
      live.skip(skip);
    }
  }
  return skips;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LiveEdgeTracker', () {
    for (final (segment, hold) in const [
      (Duration(seconds: 2), Duration(seconds: 6)), // app host, 2 s GOP
      (Duration(seconds: 8), Duration(seconds: 24)), // OBS, 8 s GOP
    ]) {
      test('a healthy ${segment.inSeconds} s-segment stream is never touched',
          () {
        final live = _Live(segment: segment, hold: hold);
        final skips = _run(
          live,
          LiveEdgeTracker(),
          watch: const Duration(minutes: 10),
        );
        expect(skips, isEmpty);
        expect(live.stalls, 0);
      });
    }

    test('the delay a stall added is skipped, once, back to where it opened',
        () {
      final live = _Live(
        segment: const Duration(seconds: 2),
        hold: const Duration(seconds: 6),
      );
      final edge = LiveEdgeTracker();
      _run(live, edge, watch: const Duration(seconds: 30));
      final settled = live.latency;
      final skips = _run(
        live,
        edge,
        watch: const Duration(minutes: 3),
        during: {
          // Each outage outlasts the buffer: the picture freezes and every
          // one of them used to add its length to the delay for good.
          Duration.zero: () => live.outage(const Duration(seconds: 10)),
          const Duration(seconds: 60): () =>
              live.outage(const Duration(seconds: 10)),
        },
      );
      expect(skips, hasLength(2));
      expect(live.stalls, 2, reason: 'no stall of its own making');
      expect(
        (live.latency - settled).abs(),
        lessThanOrEqualTo(const Duration(seconds: 2)),
        reason: 'latency ${live.latency} vs $settled when it opened',
      );
    });

    test('a long-segment stream is never skipped closer than it opened', () {
      final live = _Live(
        segment: const Duration(seconds: 8),
        hold: const Duration(seconds: 24),
      );
      final edge = LiveEdgeTracker();
      _run(live, edge, watch: const Duration(seconds: 40));
      final settled = live.latency;
      final skips = _run(
        live,
        edge,
        watch: const Duration(minutes: 3),
        during: {
          Duration.zero: () => live.outage(const Duration(seconds: 40)),
        },
      );
      expect(skips, hasLength(1));
      expect(live.stalls, 1);
      expect(live.latency, greaterThanOrEqualTo(settled - live.segment));
      expect(live.latency, lessThanOrEqualTo(settled + live.segment));
    });

    test('a drift under the threshold is left alone', () {
      final live = _Live(
        segment: const Duration(seconds: 2),
        hold: const Duration(seconds: 6),
      );
      final edge = LiveEdgeTracker();
      _run(live, edge, watch: const Duration(seconds: 30));
      final skips = _run(
        live,
        edge,
        watch: const Duration(minutes: 2),
        // Freezes the picture for ~1-2 s.
        during: {Duration.zero: () => live.outage(const Duration(seconds: 7))},
      );
      expect(live.stalls, 1);
      expect(skips, isEmpty);
    });

    test('skips are at least the cooldown apart', () {
      final live = _Live(
        segment: const Duration(seconds: 2),
        hold: const Duration(seconds: 6),
      );
      final edge = LiveEdgeTracker();
      final at = <Duration>[];
      var now = Duration.zero;
      for (var i = 0; i < 150; i++) {
        // A stall every 30 s: a network that keeps dropping.
        if (i % 15 == 0 && i > 15) {
          live.outage(const Duration(seconds: 10));
        }
        live.advance(_tick);
        now += _tick;
        final skip = edge.tick(
          progress: live.forward.inMilliseconds,
          ahead: live.ahead,
          threshold: kHlsCatchUpDrift,
        );
        if (skip != null) {
          at.add(now);
          live.skip(skip);
        }
      }
      expect(at, isNotEmpty);
      for (var i = 1; i < at.length; i++) {
        expect(at[i] - at[i - 1], greaterThanOrEqualTo(kCatchUpCooldown));
      }
    });

    test('a stall right after a skip keeps more buffer the next time', () {
      final edge = LiveEdgeTracker();
      var progress = 0;
      Duration? feed(Duration ahead, {bool moved = true}) {
        if (moved) {
          progress += 2000;
        }
        return edge.tick(
          progress: progress,
          ahead: ahead,
          threshold: kHlsCatchUpDrift,
        );
      }

      // Warm-up, then the baseline: 4 s.
      for (var i = 0; i < 10; i++) {
        feed(const Duration(seconds: 4));
      }
      expect(edge.baseline, const Duration(seconds: 4));
      Duration? skip;
      for (var i = 0; i < 10 && skip == null; i++) {
        skip = feed(const Duration(seconds: 12));
      }
      expect(skip, const Duration(seconds: 8));
      // It stalled straight after: 4 s was too close for this stream.
      feed(const Duration(seconds: 1), moved: false);
      expect(edge.baseline, const Duration(seconds: 4) + kHlsCatchUpDrift);
    });

    test('no reading of the buffer (VOD, real-time route) never skips', () {
      final edge = LiveEdgeTracker();
      for (var i = 0; i < 300; i++) {
        expect(
          edge.tick(
            progress: i * 2000,
            ahead: null,
            threshold: kHlsCatchUpDrift,
          ),
          isNull,
        );
      }
    });
  });

  group('player', () {
    test('a live HLS route is moved forward past the delay a stall added', () {
      final live = _Live(
        segment: const Duration(seconds: 2),
        hold: const Duration(seconds: 6),
      );
      final platform = _Platform(live);
      late Duration settled;
      fakeAsync((async) {
        VideoPlayerPlatform.instance = platform;
        final player = _player();
        final events = <MebiusPlayerEventType>[];
        player.events.listen((e) => events.add(e.type));
        unawaited(player.play('s1'));
        platform.run(async, const Duration(seconds: 30));
        settled = live.latency;
        live.outage(const Duration(seconds: 10));
        platform.run(async, const Duration(seconds: 60));
        expect(platform.opened, 1, reason: 'no reopen');
        expect(platform.seeks, hasLength(1));
        // Not clamped to the live "duration" (1 ms), which would send the
        // playhead to the start of the window.
        expect(platform.seeks.single, greaterThan(const Duration(minutes: 1)));
        expect(
          (live.latency - settled).abs(),
          lessThanOrEqualTo(const Duration(seconds: 2)),
        );
        expect(events.where((e) => e == MebiusPlayerEventType.ended), isEmpty);
        unawaited(player.dispose());
        async.elapse(const Duration(seconds: 5));
      });
    });

    test('a VOD (real duration) is never moved', () {
      final live = _Live(
        segment: const Duration(seconds: 2),
        hold: const Duration(seconds: 6),
      );
      final platform = _Platform(live, duration: const Duration(hours: 1));
      fakeAsync((async) {
        VideoPlayerPlatform.instance = platform;
        final player = _player();
        unawaited(player.play('s1'));
        platform.run(async, const Duration(seconds: 30));
        live.outage(const Duration(seconds: 10));
        platform.run(async, const Duration(seconds: 60));
        expect(platform.seeks, isEmpty);
        unawaited(player.dispose());
        async.elapse(const Duration(seconds: 5));
      });
    });
  });
}

MebiusPlayer _player() => MebiusPlayer.internal(
      signaling: GatewaySignaling(
        gateway: 'https://gw.example',
        token: 'tok',
        httpClient: MockClient((_) async => http.Response('', 200)),
      ),
      mode: MebiusPlayerMode.scale,
      deliveries: const [MebiusDelivery(kind: 'wide', path: '/d/wide/s1')],
    );

/// One platform player on [live]: its playhead, its buffered end, and the
/// seeks it was asked for.
class _Platform extends VideoPlayerPlatform {
  _Platform(this.live, {this.duration = const Duration(milliseconds: 1)});

  final _Live live;
  final Duration duration;
  final List<Duration> seeks = [];
  int opened = 0;
  final Map<int, StreamController<VideoEvent>> _events = {};

  /// Runs the stream and the fake clock together, reporting the buffer the
  /// way the plugin does.
  void run(FakeAsync async, Duration watch) {
    for (var i = 0; i < watch.inMilliseconds ~/ 250; i++) {
      live.advance(const Duration(milliseconds: 250));
      for (final e in _events.values) {
        if (!e.isClosed) {
          e.add(
            VideoEvent(
              eventType: VideoEventType.bufferingUpdate,
              buffered: [DurationRange(Duration.zero, live.buffered)],
            ),
          );
        }
      }
      async.elapse(const Duration(milliseconds: 250));
    }
  }

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = ++opened;
    _events[id] = StreamController<VideoEvent>(onCancel: Future<void>.value);
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    final events = _events[playerId]!;
    scheduleMicrotask(
      () => events.add(
        VideoEvent(
          eventType: VideoEventType.initialized,
          duration: duration,
          size: const Size(1280, 720),
        ),
      ),
    );
    return events.stream;
  }

  @override
  Future<Duration> getPosition(int playerId) async =>
      Duration(microseconds: max(0, live.playhead.inMicroseconds));

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seeks.add(position);
    live.skip(position - live.playhead);
  }

  @override
  Future<void> dispose(int playerId) async {
    await _events.remove(playerId)?.close();
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
}
