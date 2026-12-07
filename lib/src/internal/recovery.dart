// INTERNAL — not part of the public Mebius surface.
//
// The two decisions behind reopening a route that stopped delivering, kept as
// plain objects with no timers and no I/O so they can be tested directly. The
// player owns the clock; these own the arithmetic.

// Internal implementation detail; not part of the documented public surface.
// ignore_for_file: public_member_api_docs

import 'dart:math' show max;

/// How long the picture may stand still before its route is reopened.
///
/// 10 s until 0.8.7. A platform player that rebuffers resumes where it froze,
/// so every stall it sat out was added to the viewer's delay for good, and
/// one that lasted 10 s was a frozen picture that long. 6 s is three stats
/// ticks: a route that delivers nothing for that long is reopened (at the
/// live edge); a shorter freeze is left to the player, and the delay it adds
/// is taken back by [LiveEdgeTracker].
///
/// That is the real-time route and HTTP-FLV. A live HLS route waits longer
/// (see [stallTimeoutFor]).
const Duration kStallRecoveryTimeout = Duration(seconds: 6);

/// The HLS stall timeout when the playlist's target duration is unknown (a
/// multivariant playlist names none).
const Duration kHlsStallTimeoutUnknown = Duration(seconds: 10);

/// How long a route may stand still before it is reopened.
///
/// HLS: 1.5 target durations, at least [kStallRecoveryTimeout]. On a slow
/// link one 5-8 s segment (an OBS stream) can take longer than 6 s to
/// arrive while the route is alive, and reopening it starts three segments
/// behind again: a teardown loop. Everything else: [kStallRecoveryTimeout].
Duration stallTimeoutFor({required bool hls, Duration? targetDuration}) {
  if (!hls) {
    return kStallRecoveryTimeout;
  }
  if (targetDuration == null) {
    return kHlsStallTimeoutUnknown;
  }
  final scaled = targetDuration * 1.5;
  return scaled > kStallRecoveryTimeout ? scaled : kStallRecoveryTimeout;
}

final RegExp _targetDuration = RegExp(r'#EXT-X-TARGETDURATION:\s*(\d+)');

/// The `#EXT-X-TARGETDURATION` of a media playlist; null for anything else.
Duration? targetDurationOf(String playlist) {
  final seconds = int.tryParse(
    _targetDuration.firstMatch(playlist)?.group(1) ?? '',
  );
  return seconds == null || seconds <= 0 ? null : Duration(seconds: seconds);
}

/// How many times a lost route is reopened before the session is declared over.
///
/// The SDK cannot tell "the broadcast ended" from "the edge dropped us" — both
/// look like a route that stopped producing frames. So it assumes the
/// recoverable case, which is the common one on a long broadcast, and spends a
/// bounded amount of time proving itself wrong.
const int kMaxRecoveryAttempts = 5;

const Duration _kRecoveryBase = Duration(seconds: 1);

/// Ceiling on the reopen delay. Bounded because every viewer of one broadcast
/// fails at the same instant — an edge restart is not an individual event — and
/// an unbounded retry storm from a full room is how a recovery mechanism becomes
/// the outage.
const Duration _kRecoveryMax = Duration(seconds: 30);

/// Counts reopen attempts and spaces them out.
class RecoveryPolicy {
  int _attempts = 0;

  /// Attempts spent since the last [reset].
  int get attempts => _attempts;

  /// Whether the budget is used up and the session should be declared over.
  bool get exhausted => _attempts >= kMaxRecoveryAttempts;

  /// Delay before the next attempt, consuming one attempt from the budget.
  ///
  /// Doubles per attempt: 1s, 2s, 4s, 8s, 16s.
  Duration nextDelay() {
    final ms = _kRecoveryBase.inMilliseconds * (1 << _attempts);
    _attempts += 1;
    return Duration(
      milliseconds:
          ms > _kRecoveryMax.inMilliseconds ? _kRecoveryMax.inMilliseconds : ms,
    );
  }

  /// Forgets the attempts spent. Called when playback is proven healthy again.
  void reset() {
    _attempts = 0;
  }
}

/// Decides when a route has stopped delivering, from a monotonic progress count.
///
/// Flutter has no event for "this route died": the platform player and the peer
/// connection both sit there reporting a healthy session while nothing arrives.
/// The only trustworthy signal is whether the picture is still moving, so that is
/// what is measured — decoded frames on the real-time route, playhead position on
/// the segmented one. Both only ever go up while media is flowing.
class StallDetector {
  StallDetector({this.threshold = kStallRecoveryTimeout});

  /// How long without progress counts as a stall. Set per route by the
  /// player ([stallTimeoutFor]).
  Duration threshold;

  int _last = -1;
  Duration _still = Duration.zero;

  /// Feeds one observation taken [interval] after the previous one.
  ///
  /// Returns true exactly once per stall, when the picture has stood still for
  /// longer than [threshold]. A negative [progress] means the source could not be
  /// read this time — a stats call that threw, a controller mid-teardown — and is
  /// neither progress nor evidence of a stall, so the clock keeps running but the
  /// mark is left alone.
  bool tick(int progress, Duration interval) {
    if (progress < 0) {
      _still += interval;
    } else if (progress > _last) {
      _last = progress;
      _still = Duration.zero;
      return false;
    } else {
      _still += interval;
    }
    if (_still >= threshold) {
      // Consumed, so one stall raises one recovery rather than one per tick for
      // as long as the freeze lasts.
      _still = Duration.zero;
      return true;
    }
    return false;
  }

  /// Forgets everything observed so far. Called whenever a route is (re)opened.
  void reset() {
    _last = -1;
    _still = Duration.zero;
  }
}

/// Delay a live HLS route may gain over where it settled after opening before
/// the playhead is moved forward. A seek inside what is already buffered:
/// the picture jumps, nothing is fetched.
const Duration kHlsCatchUpDrift = Duration(seconds: 3);

/// The same for HTTP-FLV. ExoPlayer cannot seek a live FLV response, so the
/// "seek" reloads it: one request, the CDN's newest keyframe, about 1-1.5 s
/// of frozen picture. Worth it from 2 s on a short-GOP stream: FLV is the
/// low-delay route. On a long-GOP one the newest keyframe can be older than
/// the drift, so a reload is checked afterwards (see [LiveEdgeTracker]).
const Duration kFlvCatchUpDrift = Duration(seconds: 2);

/// Least buffer the tracker settles for on HLS. The buffer drains during an
/// outage before the picture stalls, and a slow link refills it slowly
/// afterwards: readings from either can be near zero, and a skip back to
/// them stalls again at once. About three 2 s segments, AVPlayer's own
/// hold-back for them.
const Duration kHlsBaselineFloor = Duration(seconds: 6);

/// The same for HTTP-FLV, which plays a second or two behind what arrived.
const Duration kFlvBaselineFloor = Duration(seconds: 1);

/// Least time between two catch-ups, so a network that keeps dropping is not
/// answered with a jump every few seconds.
const Duration kCatchUpCooldown = Duration(seconds: 20);

/// Ceiling on the FLV cooldown, which doubles after each reload that did not
/// cut the delay (a long-GOP stream).
const Duration kCatchUpCooldownMax = Duration(minutes: 5);

/// What an FLV reload must take off the delay to count as worth it.
const Duration kFlvReloadGain = Duration(seconds: 1);

/// Time after a (re)open before the buffer is measured: the platform player
/// is still filling it up to its own hold-back.
const Duration kCatchUpWarmUp = Duration(seconds: 8);

/// Readings per window. At the 2 s stats tick that is 10 s, longer than one
/// segment of an OBS stream (5-8 s GOP), so its low reading is a trough.
const int kCatchUpWindow = 5;

/// Decides when a live CDN route has fallen behind, and by how much.
///
/// Why: AVPlayer and ExoPlayer resume a stalled live stream where it froze
/// and play on at 1x, so each stall adds its length to the delay for good.
/// After a few on a shaky network an iPhone viewer was half a minute behind.
///
/// What it measures: how far the buffered end is ahead of the playhead.
/// Once a stalled player has fetched what it missed, that is the delay it
/// gained. It is compared with where the player settled after opening (the
/// [baseline]), not with a constant: the platform player picks its own
/// distance from the edge (about three segments), and a 2 s-GOP app host and
/// an 8 s-GOP OBS host differ by 18 s there. Skipping closer than the player
/// chose would make it stall again, which is the thing being fixed.
///
/// Lows over a window, never single readings: the buffer is a sawtooth that
/// rises by one segment each time one arrives. A stall restarts the window
/// (the low then is the buffer running dry, not the stream), and before the
/// baseline is set it restarts the warm-up too. The baseline is the
/// second-lowest reading of its window (one stale poll, a segment low, is
/// ignored) and never below [kHlsBaselineFloor] / [kFlvBaselineFloor]. A
/// stall soon after a skip means the skip went too close: the baseline
/// moves back by the threshold.
///
/// FLV: a skip is a reload from the CDN's newest keyframe, which on a
/// long-GOP stream can be older than the drift. The player calls
/// [reloaded]; if the new baseline is not at least [kFlvReloadGain] below
/// where the drift was, the reload did not pay and the cooldown doubles (up
/// to [kCatchUpCooldownMax]). A reload that paid resets it.
///
/// ponytail: no playback-rate catch-up. video_player's speed setter works on
/// both platforms, but a rate above 1 on AVPlayer live HLS is not reliable
/// across iOS versions; a seek inside the buffer is. Add a rate step for
/// small drifts if the jump itself draws complaints.
class LiveEdgeTracker {
  LiveEdgeTracker({this.interval = const Duration(seconds: 2)});

  /// Time between two [tick]s.
  final Duration interval;

  int _last = -1;
  Duration _age = Duration.zero;
  Duration _sinceSkip = kCatchUpCooldown;
  bool _skipped = false;
  Duration? _baseline;
  final List<Duration> _window = <Duration>[];
  Duration _cooldown = kCatchUpCooldown;
  Duration _skipFrom = Duration.zero;
  Duration? _verify;

  /// Buffer ahead of the playhead once the player settled; null until then.
  Duration? get baseline => _baseline;

  /// Feeds one reading: the route's [progress] counter (as the stall detector
  /// gets it) and the buffer [ahead] of the playhead, null when there is none
  /// to read (VOD, the real-time route, an unreadable playhead). [flv] when
  /// the route is HTTP-FLV.
  ///
  /// Returns how far to move the playhead forward, or null.
  Duration? tick({
    required int progress,
    required Duration? ahead,
    bool flv = false,
  }) {
    final threshold = flv ? kFlvCatchUpDrift : kHlsCatchUpDrift;
    _age += interval;
    _sinceSkip += interval;
    final moved = progress > _last;
    _last = max(_last, progress);
    final baseline = _baseline;
    if (!moved) {
      _window.clear();
      if (baseline == null) {
        // Still settling: what follows is a refill, not where it settles.
        _age = Duration.zero;
      }
      if (_skipped && baseline != null && _sinceSkip <= kCatchUpCooldown) {
        _baseline = baseline + threshold;
      }
      _skipped = false;
      return null;
    }
    if (ahead == null || _age < kCatchUpWarmUp) {
      return null;
    }
    _window.add(ahead);
    if (_window.length < kCatchUpWindow) {
      return null;
    }
    final sorted = [..._window]..sort();
    final low = sorted.first;
    _window.removeAt(0);
    if (baseline == null) {
      final floor = flv ? kFlvBaselineFloor : kHlsBaselineFloor;
      final settled = _baseline = sorted[1] > floor ? sorted[1] : floor;
      final from = _verify;
      if (from != null) {
        _verify = null;
        final doubled = _cooldown * 2;
        _cooldown = from - settled >= kFlvReloadGain
            ? kCatchUpCooldown
            : doubled < kCatchUpCooldownMax
                ? doubled
                : kCatchUpCooldownMax;
      }
      return null;
    }
    final skip = low - baseline;
    if (skip <= threshold || _sinceSkip < _cooldown) {
      return null;
    }
    _window.clear();
    _sinceSkip = Duration.zero;
    _skipped = true;
    _skipFrom = low;
    return skip;
  }

  /// The FLV response was reloaded for a skip: its playhead and buffered end
  /// start over, so measure afresh, and check the reload cut the delay.
  void reloaded() {
    _last = -1;
    _age = Duration.zero;
    _skipped = false;
    _baseline = null;
    _window.clear();
    _verify = _skipFrom;
  }

  /// Forgets everything. Called whenever a route is (re)opened.
  void reset() {
    _last = -1;
    _age = Duration.zero;
    _sinceSkip = kCatchUpCooldown;
    _skipped = false;
    _baseline = null;
    _window.clear();
    _cooldown = kCatchUpCooldown;
    _verify = null;
  }
}
