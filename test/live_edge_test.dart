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
///
/// Segments are fetched one at a time, each taking [download] once it is
/// published (zero: the moment it is published). A slow link refills the
/// buffer slowly after an outage, which is when the readings that used to
/// become the baseline are taken.
class _Live {
  _Live({
    required this.segment,
    required this.hold,
    this.download = Duration.zero,
  }) {
    buffered = _edgeAt(t);
    playhead = buffered - hold;
  }

  final Duration segment;
  final Duration hold;
  final Duration download;

  /// Wall clock, starting a minute into the broadcast.
  Duration t = const Duration(minutes: 1);
  late Duration playhead;
  late Duration buffered;
  Duration? _fetching;
  Duration forward = Duration.zero;
  final List<(Duration, Duration)> outages = [];
  bool _stalled = false;
  int stalls = 0;

  Duration _edgeAt(Duration at) =>
      segment * (at.inMicroseconds ~/ segment.inMicroseconds);

  bool get _down => outages.any((o) => t >= o.$1 && t < o.$2);

  Duration get ahead => buffered - playhead;

  /// How far behind the newest published segment the picture is.
  Duration get latency => _edgeAt(t) - playhead;

  void outage(Duration length) => outages.add((t, t + length));

  void _fetch() {
    if (_down) {
      return;
    }
    if (download == Duration.zero) {
      buffered = _edgeAt(t);
      return;
    }
    final left = _fetching;
    if (left != null) {
      _fetching = left - _step;
      if (_fetching! <= Duration.zero) {
        _fetching = null;
        buffered += segment;
      }
    } else if (_edgeAt(t) > buffered) {
      _fetching = download;
    }
  }

  void advance(Duration by) {
    for (var i = 0; i < by.inMilliseconds ~/ _step.inMilliseconds; i++) {
      t += _step;
      _fetch();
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
}) {
  final skips = <Duration>[];
  for (var at = Duration.zero; at < watch; at += _tick) {
    during[at]?.call();
    live.advance(_tick);
    final skip = edge.tick(
      progress: live.forward.inMilliseconds,
      ahead: live.ahead,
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
        );
      }

      // Warm-up, then the baseline: 8 s.
      for (var i = 0; i < 10; i++) {
        feed(const Duration(seconds: 8));
      }
      expect(edge.baseline, const Duration(seconds: 8));
      Duration? skip;
      for (var i = 0; i < 10 && skip == null; i++) {
        skip = feed(const Duration(seconds: 16));
      }
      expect(skip, const Duration(seconds: 8));
      // It stalled straight after: 8 s was too close for this stream.
      feed(const Duration(seconds: 1), moved: false);
      expect(edge.baseline, const Duration(seconds: 8) + kHlsCatchUpDrift);
    });

    // The buffer drains during an outage BEFORE the picture stalls, and a slow
    // link refills it slowly after one. Readings from either used to become
    // the baseline (0-2.8 s on a 2 s-segment stream), and every later skip then
    // landed that close to the edge: a stall after each one.
    group('an outage while the baseline is measured', () {
      for (final download in const [
        Duration.zero,
        Duration(seconds: 1),
        Duration(milliseconds: 1500),
      ]) {
        for (final phase in const [0, 500, 1000, 1500]) {
          for (final (at, length) in const [
            (0, 8), (2, 8), (4, 8), // in the warm-up
            (8, 12), (10, 12), (12, 12), // while the window fills
          ]) {
            test(
                'download ${download.inMilliseconds} ms, phase $phase ms, '
                '${length}s outage at ${at}s: the baseline keeps the floor',
                () {
              final live = _Live(
                segment: const Duration(seconds: 2),
                hold: const Duration(seconds: 6),
                download: download,
              )..t += Duration(milliseconds: phase);
              final edge = LiveEdgeTracker();
              _run(
                live,
                edge,
                watch: const Duration(minutes: 1),
                during: {
                  Duration(seconds: at): () =>
                      live.outage(Duration(seconds: length)),
                },
              );
              expect(edge.baseline, greaterThanOrEqualTo(kHlsBaselineFloor));
            });
          }
        }
      }

      test('a later skip on a slow link does not stall again and again', () {
        final live = _Live(
          segment: const Duration(seconds: 2),
          hold: const Duration(seconds: 6),
          download: const Duration(milliseconds: 1500),
        )..t += const Duration(milliseconds: 1500);
        final edge = LiveEdgeTracker();
        _run(
          live,
          edge,
          watch: const Duration(seconds: 40),
          during: {
            const Duration(seconds: 2): () =>
                live.outage(const Duration(seconds: 8)),
          },
        );
        final before = live.stalls;
        final skips = _run(
          live,
          edge,
          watch: const Duration(minutes: 5),
          during: {
            Duration.zero: () => live.outage(const Duration(seconds: 12)),
          },
        );
        expect(skips, isNotEmpty);
        expect(live.stalls - before, 1, reason: 'only the outage itself');
      });

      // A long-segment stream: the floor is far below its own hold-back, so
      // only measuring afresh after the stall keeps the baseline honest.
      test('an 8 s-segment stream re-measures after a stall in the warm-up',
          () {
        final live = _Live(
          segment: const Duration(seconds: 8),
          hold: const Duration(seconds: 24),
          download: const Duration(seconds: 3),
        );
        final edge = LiveEdgeTracker();
        _run(
          live,
          edge,
          watch: const Duration(minutes: 1),
          during: {
            const Duration(seconds: 2): () =>
                live.outage(const Duration(seconds: 28)),
          },
        );
        expect(edge.baseline, greaterThanOrEqualTo(live.segment));
        final before = live.stalls;
        final skips = _run(
          live,
          edge,
          watch: const Duration(minutes: 5),
          during: {
            Duration.zero: () => live.outage(const Duration(seconds: 40)),
          },
        );
        expect(skips, isNotEmpty);
        expect(live.stalls - before, 1, reason: 'only the outage itself');
      });
    });

    test('a stall before the baseline is set restarts the warm-up', () {
      final edge = LiveEdgeTracker();
      var progress = 0;
      void feed(int seconds, {bool moved = true}) {
        if (moved) {
          progress += 2000;
        }
        edge.tick(progress: progress, ahead: Duration(seconds: seconds));
      }

      feed(16);
      feed(16);
      feed(16);
      feed(0, moved: false);
      // The refill after it: not where the stream settles.
      for (var i = 0; i < 3; i++) {
        feed(2);
      }
      for (var i = 0; i < 5; i++) {
        feed(16);
      }
      expect(edge.baseline, const Duration(seconds: 16));
    });

    // Android's HLS fallback polls the buffered position about once a second,
    // relative to a window that slides a segment at a time: one stale reading
    // can be a segment low.
    test('one stale low reading does not set the baseline', () {
      final edge = LiveEdgeTracker();
      var progress = 0;
      void feed(Duration ahead) {
        progress += 2000;
        edge.tick(progress: progress, ahead: ahead);
      }

      for (var i = 0; i < 4; i++) {
        feed(const Duration(seconds: 16));
      }
      for (final s in const [16, 14, 8, 16, 14]) {
        feed(Duration(seconds: s));
      }
      expect(edge.baseline, const Duration(seconds: 14));
    });

    group('FLV', () {
      // ExoPlayer reloads a live FLV response from the CDN's newest keyframe,
      // which on a long-GOP stream (OBS, 5-8 s) can be older than the delay
      // it was meant to cut. A reload that did not cut it is not repeated at
      // the usual pace.
      Duration? feed(LiveEdgeTracker edge, Duration ahead, int at) =>
          edge.tick(progress: at * 2000, ahead: ahead, flv: true);

      /// Opens, settles at 1 s, drifts to 4 s and reloads; afterwards the
      /// picture is [after] behind. Returns the tick count.
      int reload(LiveEdgeTracker edge, Duration after) {
        var at = 1;
        for (; at <= 9; at++) {
          feed(edge, const Duration(seconds: 1), at);
        }
        Duration? skip;
        for (; skip == null; at++) {
          skip = feed(edge, const Duration(seconds: 4), at);
        }
        expect(skip, const Duration(seconds: 3));
        edge.reloaded();
        for (var i = 1; i <= 9; i++, at++) {
          feed(edge, after, i);
        }
        return at;
      }

      /// Ticks of a large drift until the next skip, at most [limit].
      int untilNextSkip(LiveEdgeTracker edge, Duration ahead, int from) {
        for (var i = 0; i < 200; i++) {
          if (feed(edge, ahead, 100 + from + i) != null) {
            return i;
          }
        }
        return -1;
      }

      test('a reload that cut the delay keeps the usual cooldown', () {
        final edge = LiveEdgeTracker();
        final at = reload(edge, const Duration(milliseconds: 1500));
        final ticks = untilNextSkip(edge, const Duration(seconds: 8), at);
        expect(ticks, isNot(-1));
        // 9 ticks of the reload's own warm-up already count.
        expect(_tick * (ticks + 9 + 1), lessThan(kCatchUpCooldown * 2));
      });

      test('a reload that did not cut the delay backs off', () {
        final edge = LiveEdgeTracker();
        final at = reload(edge, const Duration(seconds: 6));
        final ticks = untilNextSkip(edge, const Duration(seconds: 12), at);
        expect(
          _tick * (ticks + 9 + 1),
          greaterThanOrEqualTo(kCatchUpCooldown * 2),
        );
      });

      test('the baseline keeps a 1 s floor', () {
        final edge = LiveEdgeTracker();
        for (var at = 1; at <= 9; at++) {
          feed(edge, const Duration(milliseconds: 200), at);
        }
        expect(edge.baseline, kFlvBaselineFloor);
      });
    });

    test('no reading of the buffer (VOD, real-time route) never skips', () {
      final edge = LiveEdgeTracker();
      for (var i = 0; i < 300; i++) {
        expect(
          edge.tick(
            progress: i * 2000,
            ahead: null,
          ),
          isNull,
        );
      }
    });
  });

  group('stall timeout', () {
    test('HLS waits 1.5 target durations, at least 6 s, 10 s when unknown', () {
      expect(stallTimeoutFor(hls: false), kStallRecoveryTimeout);
      expect(stallTimeoutFor(hls: true), const Duration(seconds: 10));
      expect(
        stallTimeoutFor(hls: true, targetDuration: const Duration(seconds: 2)),
        const Duration(seconds: 6),
      );
      expect(
        stallTimeoutFor(hls: true, targetDuration: const Duration(seconds: 8)),
        const Duration(seconds: 12),
      );
    });

    test('the target duration is read from a media playlist', () {
      expect(
        targetDurationOf('#EXTM3U\n#EXT-X-TARGETDURATION:8\n'),
        const Duration(seconds: 8),
      );
      expect(
        targetDurationOf('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nlow.m3u8\n'),
        isNull,
      );
      expect(targetDurationOf(''), isNull);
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

    /// Opens an 8 s-segment stream whose playlist is [body], cuts it off for
    /// good, and returns how many players were opened [frozen] after the
    /// picture stopped.
    int openedAfterFreeze(String body, Duration frozen) {
      final live = _Live(
        segment: const Duration(seconds: 8),
        hold: const Duration(seconds: 24),
      );
      final platform = _Platform(live);
      late int opened;
      fakeAsync((async) {
        VideoPlayerPlatform.instance = platform;
        final player = _player(body: body);
        unawaited(player.play('s1'));
        platform.run(async, const Duration(seconds: 40));
        live.outage(const Duration(minutes: 5));
        while (live.stalls == 0) {
          platform.run(async, const Duration(seconds: 1));
        }
        platform.run(async, frozen);
        opened = platform.opened;
        unawaited(player.dispose());
        async.elapse(const Duration(seconds: 30));
      });
      return opened;
    }

    // An 8 s-segment stream on a slow link can stand still for ~10 s while
    // the route is alive. 6 s reopened it, and the reopen (a new playlist,
    // three segments behind again) stalled the same way: a teardown loop.
    test('an 8 s-target HLS route is reopened after 12 s, not 6 s', () {
      const body = '#EXTM3U\n#EXT-X-TARGETDURATION:8\n#EXTINF:8,\na.ts\n';
      expect(openedAfterFreeze(body, const Duration(seconds: 10)), 1);
      expect(openedAfterFreeze(body, const Duration(seconds: 15)), 2);
    });

    test('an HLS route with no target duration is reopened after 10 s', () {
      expect(openedAfterFreeze('', const Duration(seconds: 7)), 1);
      expect(openedAfterFreeze('', const Duration(seconds: 13)), 2);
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

MebiusPlayer _player({String body = ''}) => MebiusPlayer.internal(
      signaling: GatewaySignaling(
        gateway: 'https://gw.example',
        token: 'tok',
        httpClient: MockClient((_) async => http.Response(body, 200)),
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
    for (var i = 0; i < watch.inMilliseconds ~/ 200; i++) {
      live.advance(const Duration(milliseconds: 200));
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
      async.elapse(const Duration(milliseconds: 200));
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
    unawaited(_events.remove(playerId)?.close());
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
