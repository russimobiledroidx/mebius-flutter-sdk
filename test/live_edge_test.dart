import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:math' show max;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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

  /// The least buffer seen since the first [skip]; null before one.
  Duration? lowAfterSkip;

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
      final low = lowAfterSkip;
      if (low != null && ahead < low) {
        lowAfterSkip = ahead;
      }
    }
  }

  void skip(Duration by) {
    playhead += by;
    forward += by;
    final low = lowAfterSkip;
    if (low == null || ahead < low) {
      lowAfterSkip = ahead;
    }
  }
}

/// A live HTTP-FLV response as ExoPlayer plays it: the CDN starts each
/// response at its newest keyframe (one every [gop]) and then sends in real
/// time, so what arrived is the wall clock; the playhead starts at that
/// keyframe after [freeze] of frozen picture, plays at 1x, and stalls when it
/// catches up with what arrived (resuming with [resume] buffered). During an
/// outage nothing arrives; afterwards the backlog arrives at once.
class _Flv {
  _Flv({required this.gop, required Duration at}) : t = at {
    reload();
    reloads = 0;
  }

  final Duration gop;
  static const freeze = Duration(milliseconds: 1200);
  static const resume = Duration(seconds: 1);
  Duration t;
  late Duration playhead;
  late Duration received;
  late Duration _start;
  Duration _frozen = Duration.zero;
  bool _stalled = false;
  int stalls = 0;
  int reloads = 0;
  final List<(Duration, Duration)> outages = [];

  bool get _down => outages.any((o) => t >= o.$1 && t < o.$2);

  /// What the stall detector and the tracker read as progress: the
  /// response's buffered end.
  int get progress => (received - _start).inMilliseconds;
  Duration get ahead => received - playhead;
  Duration get latency => t - playhead;

  void outage(Duration length) => outages.add((t, t + length));

  /// The age of the keyframe a reload now would start at.
  Duration get keyframeAge =>
      t - gop * (t.inMicroseconds ~/ gop.inMicroseconds);

  void reload() {
    reloads += 1;
    _start = playhead = gop * (t.inMicroseconds ~/ gop.inMicroseconds);
    received = t;
    _frozen = freeze;
    _stalled = false;
  }

  void advance(Duration by) {
    for (var i = 0; i < by.inMilliseconds ~/ _step.inMilliseconds; i++) {
      t += _step;
      if (!_down) {
        received = t;
      }
      if (_frozen > Duration.zero) {
        _frozen -= _step;
        continue;
      }
      if (_stalled && ahead >= resume) {
        _stalled = false;
      }
      if (!_stalled && playhead + _step <= received) {
        playhead += _step;
      } else if (!_stalled) {
        _stalled = true;
        stalls += 1;
      }
    }
  }
}

/// Plays [flv] for [watch] the way the player does: a tick every 2 s, a
/// reload for each skip. Returns the baseline right before each reload and
/// the keyframe age the reload landed on.
List<(Duration?, Duration)> _runFlv(
  _Flv flv,
  LiveEdgeTracker edge, {
  required Duration watch,
  Map<Duration, void Function()> during = const {},
}) {
  final reloads = <(Duration?, Duration)>[];
  for (var at = Duration.zero; at < watch; at += _tick) {
    during[at]?.call();
    flv.advance(_tick);
    final skip = edge.tick(progress: flv.progress, ahead: flv.ahead, flv: true);
    if (skip != null) {
      reloads.add((edge.baseline, flv.keyframeAge));
      flv.reload();
      edge.reloaded();
    }
  }
  return reloads;
}

/// Feeds [live] to a tracker every 2 s for [watch], applying its skips.
/// [during] runs at the given offsets (from the start of the run).
List<Duration> _run(
  _Live live,
  LiveEdgeTracker edge, {
  required Duration watch,
  Map<Duration, void Function()> during = const {},
  Duration? targetDuration,
}) {
  final skips = <Duration>[];
  for (var at = Duration.zero; at < watch; at += _tick) {
    during[at]?.call();
    live.advance(_tick);
    final skip = edge.tick(
      progress: live.forward.inMilliseconds,
      ahead: live.ahead,
      targetDuration: targetDuration,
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
            // Unknown: the 6 s floor. 2 s: the 4 s floor of two segments.
            for (final target in const [null, Duration(seconds: 2)]) {
              test(
                  'download ${download.inMilliseconds} ms, phase $phase ms, '
                  '${length}s outage at ${at}s, target ${target?.inSeconds}: '
                  'a later skip does not stall', () {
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
                  targetDuration: target,
                  during: {
                    Duration(seconds: at): () =>
                        live.outage(Duration(seconds: length)),
                  },
                );
                // The outcome, not the number: a later outage and its skip.
                final before = live.stalls;
                live.lowAfterSkip = null;
                final skips = _run(
                  live,
                  edge,
                  watch: const Duration(minutes: 3),
                  targetDuration: target,
                  during: {
                    Duration.zero: () =>
                        live.outage(const Duration(seconds: 20)),
                  },
                );
                expect(skips, isNotEmpty, reason: 'the drift is taken back');
                expect(
                  live.stalls - before,
                  1,
                  reason: 'only the outage itself, not the skip',
                );
                expect(
                  live.lowAfterSkip,
                  greaterThanOrEqualTo(live.segment),
                  reason: 'a skip leaves at least a segment buffered',
                );
              });
            }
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
        live.lowAfterSkip = null;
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
        expect(live.lowAfterSkip, greaterThanOrEqualTo(live.segment));
      });

      // 4 s segments: a 6 s floor is a segment and a half, and a skip back to
      // it on a slow link ran the buffer dry. Two target durations do not.
      test('a 4 s-segment stream on a slow link keeps a segment buffered', () {
        const target = Duration(seconds: 4);
        final live = _Live(
          segment: target,
          hold: const Duration(seconds: 12),
          download: const Duration(seconds: 2),
        );
        final edge = LiveEdgeTracker();
        _run(
          live,
          edge,
          watch: const Duration(minutes: 1),
          targetDuration: target,
          during: {
            const Duration(seconds: 8): () =>
                live.outage(const Duration(seconds: 16)),
          },
        );
        final before = live.stalls;
        live.lowAfterSkip = null;
        final skips = _run(
          live,
          edge,
          watch: const Duration(minutes: 5),
          targetDuration: target,
          during: {
            Duration.zero: () => live.outage(const Duration(seconds: 24)),
          },
        );
        expect(skips, isNotEmpty);
        expect(live.stalls - before, 1, reason: 'only the outage itself');
        expect(live.lowAfterSkip, greaterThanOrEqualTo(live.segment));
      });

      // A long-segment stream on a slow link (6.5 s per 8 s segment): with
      // its target duration known the floor is two segments, so a skip never
      // leaves less than one whole segment buffered.
      test('an 8 s-segment stream on a slow link keeps a segment buffered', () {
        const target = Duration(seconds: 8);
        final live = _Live(
          segment: target,
          hold: const Duration(seconds: 24),
          download: const Duration(milliseconds: 6500),
        );
        final edge = LiveEdgeTracker();
        _run(
          live,
          edge,
          watch: const Duration(minutes: 1),
          targetDuration: target,
          during: {
            const Duration(seconds: 2): () =>
                live.outage(const Duration(seconds: 20)),
          },
        );
        final before = live.stalls;
        live.lowAfterSkip = null;
        final skips = _run(
          live,
          edge,
          watch: const Duration(minutes: 5),
          targetDuration: target,
          during: {
            Duration.zero: () => live.outage(const Duration(seconds: 40)),
          },
        );
        expect(skips, isNotEmpty);
        expect(live.stalls - before, 1, reason: 'only the outage itself');
        expect(live.lowAfterSkip, greaterThanOrEqualTo(live.segment));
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

      // An 8 s-GOP stream: the reload lands on a keyframe 6 s old, so the
      // picture is further behind afterwards (7.2 s, not 1.2 s). Taking that as
      // the new baseline kept the extra delay for the session.
      test('a reload onto an old keyframe keeps defending the old baseline',
          () {
        final flv = _Flv(
          gop: const Duration(seconds: 8),
          at: const Duration(seconds: 64),
        );
        final edge = LiveEdgeTracker();
        final reloads = _runFlv(
          flv,
          edge,
          watch: const Duration(seconds: 90),
          during: {
            const Duration(seconds: 24): () =>
                flv.outage(const Duration(seconds: 6)),
          },
        );
        expect(reloads, isNotEmpty);
        final (before, age) = reloads.first;
        expect(age, greaterThanOrEqualTo(const Duration(seconds: 4)));
        expect(before, const Duration(milliseconds: 1200));
        // Measured again after the reload, it is still the old value, so a
        // later attempt (after the doubled cooldown) can win the delay back.
        expect(reloads, hasLength(greaterThanOrEqualTo(2)));
        expect(reloads[1].$1, before);
      });

      test('the baseline keeps a 1 s floor', () {
        final edge = LiveEdgeTracker();
        for (var at = 1; at <= 9; at++) {
          feed(edge, const Duration(milliseconds: 200), at);
        }
        expect(edge.baseline, kFlvBaselineFloor);
      });
    });

    // A bad minute used to raise the baseline by 3 s for every stall after a
    // skip, for the rest of the session.
    test('stalls after skips raise the baseline once, and it decays', () {
      final edge = LiveEdgeTracker();
      var progress = 0;
      Duration? feed(int seconds, {bool moved = true}) {
        if (moved) {
          progress += 2000;
        }
        return edge.tick(progress: progress, ahead: Duration(seconds: seconds));
      }

      Duration? skipAt(int seconds) {
        Duration? skip;
        for (var i = 0; i < 20 && skip == null; i++) {
          skip = feed(seconds);
        }
        return skip;
      }

      for (var i = 0; i < 10; i++) {
        feed(8);
      }
      expect(edge.baseline, const Duration(seconds: 8));
      expect(skipAt(16), isNotNull);
      feed(0, moved: false);
      expect(edge.baseline, const Duration(seconds: 11));
      expect(skipAt(20), isNotNull);
      feed(0, moved: false);
      expect(edge.baseline, const Duration(seconds: 11), reason: 'capped');
      // Three stall-free minutes later it is back where it was measured.
      for (var i = 0; i < 95; i++) {
        feed(11);
      }
      expect(edge.baseline, const Duration(seconds: 8));
    });

    test('the HLS floor is two target durations, 6 s when unknown', () {
      expect(baselineFloorFor(flv: false), kHlsBaselineFloor);
      expect(
        baselineFloorFor(
          flv: false,
          targetDuration: const Duration(seconds: 2),
        ),
        const Duration(seconds: 4),
      );
      expect(
        baselineFloorFor(
          flv: false,
          targetDuration: const Duration(seconds: 3),
        ),
        const Duration(seconds: 6),
      );
      expect(
        baselineFloorFor(
          flv: false,
          targetDuration: const Duration(seconds: 4),
        ),
        const Duration(seconds: 8),
      );
      expect(
        baselineFloorFor(flv: true, targetDuration: const Duration(seconds: 4)),
        kFlvBaselineFloor,
      );
    });

    test('a 2 s-target stream keeps the closer baseline it settled at', () {
      Duration? settle(Duration? target) {
        final edge = LiveEdgeTracker();
        for (var i = 1; i <= 10; i++) {
          edge.tick(
            progress: i * 2000,
            ahead: const Duration(milliseconds: 4500),
            targetDuration: target,
          );
        }
        return edge.baseline;
      }

      // Two segments of buffer is above the 4 s floor: kept, not raised to 6.
      expect(
        settle(const Duration(seconds: 2)),
        const Duration(milliseconds: 4500),
      );
      expect(settle(null), kHlsBaselineFloor, reason: 'unknown: still 6 s');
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

    test('the first variant of a master is resolved against where it landed',
        () async {
      final client = _PlaylistClient({
        'https://gw.example/d/wide/s1?token=tok': (
          'https://cdn.example/live/s1/master.m3u8',
          200,
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\n540p/index.m3u8\n',
        ),
        'https://cdn.example/live/s1/540p/index.m3u8': (
          'https://cdn.example/live/s1/540p/index.m3u8',
          200,
          '#EXTM3U\n#EXT-X-TARGETDURATION:6\n',
        ),
      });
      final signaling = GatewaySignaling(
        gateway: 'https://gw.example',
        token: 'tok',
        httpClient: client,
      );
      final target = Completer<(Duration, bool)>();
      await signaling.ensureScaleReachable(
        's1',
        signaling.deliveryUrl('/d/wide/s1'),
        (t, {required fromVariant}) => target.complete((t, fromVariant)),
      );
      // Reported after the probe returned: the open does not wait for it.
      expect(await target.future, (const Duration(seconds: 6), true));
      expect(client.requested, hasLength(2), reason: 'one extra GET at most');
    });

    test('a variant that does not answer costs at most the read budget', () {
      fakeAsync((async) {
        final client = _PlaylistClient(
          {
            'https://gw.example/d/wide/s1?token=tok': (
              'https://gw.example/d/wide/s1',
              200,
              '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\n540p/index.m3u8\n',
            ),
          },
          hang: true,
        );
        final signaling = GatewaySignaling(
          gateway: 'https://gw.example',
          token: 'tok',
          httpClient: client,
        );
        Duration? target;
        var done = false;
        unawaited(
          signaling
              .ensureScaleReachable(
                's1',
                signaling.deliveryUrl('/d/wide/s1'),
                (t, {required fromVariant}) => target = t,
              )
              .then((_) => done = true),
        );
        async.elapse(kPlaylistReadTimeout + const Duration(milliseconds: 100));
        expect(done, isTrue);
        expect(target, isNull);
        async.elapse(const Duration(seconds: 30));
      });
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
      expect(
        firstVariantOf('#EXTM3U\n#EXT-X-STREAM-INF:BW=1\n\nlow/a.m3u8\nb.m3u8'),
        'low/a.m3u8',
      );
      expect(
        firstVariantOf('#EXTM3U\n#EXT-X-TARGETDURATION:2\na.ts\n'),
        isNull,
      );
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
    int openedAfterFreeze(
      String body,
      Duration frozen, {
      Map<String, (int, String)> paths = const {},
    }) {
      final live = _Live(
        segment: const Duration(seconds: 8),
        hold: const Duration(seconds: 24),
      );
      final platform = _Platform(live);
      late int opened;
      fakeAsync((async) {
        VideoPlayerPlatform.instance = platform;
        final player = _player(body: body, paths: paths);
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

    // A laddered tenant's /d/wide answers with a multivariant playlist, which
    // names no target duration; its first variant does.
    test('a master playlist: the first variant gives the target duration', () {
      const master = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=1500000\n540p/index.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000\n360p/index.m3u8\n';
      const media = '#EXTM3U\n#EXT-X-TARGETDURATION:8\n#EXTINF:8,\na.ts\n';
      final paths = {'/d/wide/540p/index.m3u8': (200, media)};
      expect(
        openedAfterFreeze(master, const Duration(seconds: 10), paths: paths),
        1,
      );
      // The variant refused: unknown, 10 s.
      expect(
        openedAfterFreeze(
          master,
          const Duration(seconds: 13),
          paths: {'/d/wide/540p/index.m3u8': (404, '')},
        ),
        2,
      );
    });

    // The variant GET used to be awaited before the platform player was
    // created: a few hundred ms on every laddered open, 2 s when it failed.
    test('a slow variant fetch does not delay the open', () {
      final live = _Live(
        segment: const Duration(seconds: 2),
        hold: const Duration(seconds: 6),
      );
      final platform = _Platform(live);
      fakeAsync((async) {
        VideoPlayerPlatform.instance = platform;
        final player = MebiusPlayer.internal(
          signaling: GatewaySignaling(
            gateway: 'https://gw.example',
            token: 'tok',
            httpClient: _ScriptedClient((url, _) {
              if (url.path == '/d/wide/s1') {
                return Future.value(_Landed(url, 200, _master));
              }
              // The variant: never answers.
              return Completer<http.StreamedResponse>().future;
            }),
          ),
          mode: MebiusPlayerMode.scale,
          deliveries: const [MebiusDelivery(kind: 'wide', path: '/d/wide/s1')],
        );
        unawaited(player.play('s1'));
        async.elapse(const Duration(milliseconds: 100));
        expect(platform.opened, 1);
        unawaited(player.dispose());
        async.elapse(const Duration(seconds: 30));
      });
    });

    // A variant answer that arrives after the route was closed and opened
    // again belongs to the old open.
    test('a late variant answer for an older open is ignored', () {
      final live = _Live(
        segment: const Duration(seconds: 2),
        hold: const Duration(seconds: 6),
      );
      final platform = _Platform(live);
      fakeAsync((async) {
        VideoPlayerPlatform.instance = platform;
        var variants = 0;
        final player = MebiusPlayer.internal(
          signaling: GatewaySignaling(
            gateway: 'https://gw.example',
            token: 'tok',
            httpClient: _ScriptedClient((url, _) async {
              if (url.path == '/d/wide/s1') {
                return _Landed(url, 200, _master);
              }
              variants += 1;
              if (variants == 1) {
                await Future<void>.delayed(const Duration(milliseconds: 1500));
                return _Landed(url, 200, '#EXTM3U\n#EXT-X-TARGETDURATION:8\n');
              }
              return Completer<http.StreamedResponse>().future;
            }),
          ),
          mode: MebiusPlayerMode.scale,
          deliveries: const [MebiusDelivery(kind: 'wide', path: '/d/wide/s1')],
        );
        unawaited(player.play('s1'));
        async.elapse(const Duration(milliseconds: 500));
        unawaited(player.stop());
        async.elapse(const Duration(milliseconds: 100));
        unawaited(player.play('s1'));
        async.elapse(const Duration(seconds: 3));
        expect(variants, 2);
        expect(player.engine.stallTimeout, kHlsStallTimeoutUnknown);
        unawaited(player.dispose());
        async.elapse(const Duration(seconds: 30));
      });
    });

    // ABR may play a short-GOP rung of a ladder: a variant's target duration
    // sets the stall timeout only, never the floor.
    test("a variant's target duration sets the stall timeout, not the floor",
        () {
      for (final (body, paths, floorTarget) in [
        (_master, {'/d/wide/540p/index.m3u8': (200, _media8)}, null),
        (_media8, const <String, (int, String)>{}, const Duration(seconds: 8)),
      ]) {
        final live = _Live(
          segment: const Duration(seconds: 2),
          hold: const Duration(seconds: 6),
        );
        final platform = _Platform(live);
        fakeAsync((async) {
          VideoPlayerPlatform.instance = platform;
          final player = _player(body: body, paths: paths);
          unawaited(player.play('s1'));
          async.elapse(const Duration(seconds: 1));
          expect(player.engine.stallTimeout, const Duration(seconds: 12));
          expect(player.engine.targetDuration, floorTarget);
          unawaited(player.dispose());
          async.elapse(const Duration(seconds: 30));
        });
      }
    });

    test('an HLS route with no target duration is reopened after 10 s', () {
      expect(openedAfterFreeze('', const Duration(seconds: 7)), 1);
      expect(openedAfterFreeze('', const Duration(seconds: 13)), 2);
    });

    // A skip whose seek was never made reloaded nothing: measuring afresh (and
    // checking a reload that did not happen) threw the baseline away.
    test('an FLV skip whose seek fails keeps the tracker as it was', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final live = _Live(
        segment: const Duration(seconds: 1),
        hold: const Duration(seconds: 2),
      );
      final platform = _Platform(live)..seekFails = true;
      fakeAsync((async) {
        VideoPlayerPlatform.instance = platform;
        final player = _player(
          deliveries: const [MebiusDelivery(kind: 'fast', path: '/d/fast/s1')],
        );
        unawaited(player.play('s1'));
        platform.run(async, const Duration(seconds: 30));
        expect(player.liveEdge.baseline, isNotNull);
        live.outage(const Duration(seconds: 5));
        var lost = false;
        for (var i = 0; i < 40; i++) {
          platform.run(async, const Duration(seconds: 1));
          lost = lost || player.liveEdge.baseline == null;
        }
        expect(platform.seeks, isNotEmpty, reason: 'a skip was tried');
        expect(lost, isFalse);
        expect(platform.opened, 1);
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

MebiusPlayer _player({
  String body = '',
  Map<String, (int, String)> paths = const {},
  List<MebiusDelivery> deliveries = const [
    MebiusDelivery(kind: 'wide', path: '/d/wide/s1'),
  ],
}) =>
    MebiusPlayer.internal(
      signaling: GatewaySignaling(
        gateway: 'https://gw.example',
        token: 'tok',
        httpClient: MockClient((request) async {
          final (status, text) = paths[request.url.path] ?? (200, body);
          return http.Response(text, status);
        }),
      ),
      mode: MebiusPlayerMode.scale,
      deliveries: deliveries,
    );

/// One platform player on [live]: its playhead, its buffered end, and the
/// seeks it was asked for.
class _Platform extends VideoPlayerPlatform {
  _Platform(this.live, {this.duration = const Duration(milliseconds: 1)});

  final _Live live;
  final Duration duration;
  final List<Duration> seeks = [];
  int opened = 0;

  /// Every seek fails, as on a player torn down meanwhile.
  bool seekFails = false;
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
    if (seekFails) {
      throw PlatformException(code: 'gone');
    }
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

/// Answers each URL with where it landed, a status and a body; anything else
/// is a 404, or never answers when [hang].
class _PlaylistClient extends http.BaseClient {
  _PlaylistClient(this.answers, {this.hang = false});

  final Map<String, (String, int, String)> answers;
  final bool hang;
  final List<Uri> requested = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requested.add(request.url);
    final answer = answers[request.url.toString()];
    if (answer == null) {
      return hang
          ? Completer<http.StreamedResponse>().future
          : Future.value(_Landed(request.url, 404, ''));
    }
    final (url, status, body) = answer;
    return Future.value(_Landed(Uri.parse(url), status, body));
  }
}

class _Landed extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  _Landed(this.url, int status, String body)
      : super(Stream.value(utf8.encode(body)), status);

  @override
  final Uri url;
}

const _master = '#EXTM3U\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=1500000\n540p/index.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=800000\n360p/index.m3u8\n';

const _media8 = '#EXTM3U\n#EXT-X-TARGETDURATION:8\n#EXTINF:8,\na.ts\n';

/// Answers each request through [answer], with the request's URL and how many
/// requests came before it.
class _ScriptedClient extends http.BaseClient {
  _ScriptedClient(this.answer);

  final Future<http.StreamedResponse> Function(Uri url, int index) answer;
  int _count = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      answer(request.url, _count++);
}
