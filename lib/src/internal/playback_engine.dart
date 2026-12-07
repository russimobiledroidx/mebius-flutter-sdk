// INTERNAL — not part of the public Mebius surface.
//
// Bridges the public player to native pipelines:
//   * low-latency mode -> WebRTC via flutter_webrtc using the WHEP exchange.
//   * scale mode        -> HLS playback via the video_player plugin, fed the
//                          gateway's HLS playlist URL.
// The chosen pipeline is selected automatically from the public `mode` and is
// never surfaced in protocol terms.

// Internal implementation detail; not part of the documented public surface.
// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:math' show Random, min;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mebius/src/internal/broadcast_engine.dart'
    show OpenPeerConnection, peerConfiguration;
import 'package:mebius/src/internal/gateway_signaling.dart';
import 'package:mebius/src/internal/recovery.dart' show stallTimeoutFor;
import 'package:mebius/src/internal/signed_link.dart';
import 'package:mebius/src/mebius_delivery.dart';
import 'package:mebius/src/mebius_error.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart'
    show VideoPlayerPlatform;

/// Internal selector for the playback pipeline.
enum PlaybackPipeline {
  /// WebRTC-based low-latency playback (WHEP).
  lowLatency,

  /// HLS-based scalable playback.
  scale,
}

/// How long one route gets to produce its first frame before the engine moves
/// to the next one.
///
/// Not arbitrary. A route can look healthy and deliver nothing: an edge with no
/// ingest yet answers 200 with an empty stream, and a WebRTC connection reports
/// `connected` while zero frames arrive. 8s survives a slow first segment on
/// mobile data and is short enough that the viewer has not left yet.
///
/// This is the budget for FLV and WebRTC, which show a picture in about half a
/// second when they work. HLS gets [kHlsFirstFrameTimeout].
const Duration kFirstFrameTimeout = Duration(seconds: 8);

/// First-frame budget for an HLS route (`wide`, `local`, origin playlist).
///
/// A cold CDN edge answers the master and media playlists in 5–6 s each on the
/// first request, and AVPlayer then buffers a few 3–4 s segments before it
/// moves the playhead. 8 s abandoned healthy routes on iPhone, and each
/// abandoned route restarts the next one from zero: a "connecting" loop.
const Duration kHlsFirstFrameTimeout = Duration(seconds: 20);

/// How long an HLS route that is still visibly loading may run past
/// [kHlsFirstFrameTimeout] before it is abandoned anyway.
const Duration kHlsFirstFrameHardCap = Duration(seconds: 30);

/// How long after the buffered end last moved an HLS route still counts as
/// loading. A live playlist's buffer grows one 3–4 s segment at a time, so
/// "grew since the last 200 ms poll" is false most of the time even on a
/// route that is loading fine.
const Duration kHlsProgressWindow = Duration(seconds: 5);

/// Upper bound on the platform player's `initialize()` for an HLS route. An
/// AVPlayer item stuck in "unknown" never completes it, and nothing else
/// would move the viewer on.
const Duration kHlsInitializeTimeout = Duration(seconds: 20);

/// Upper bound on `initialize()` for the FLV route, which opens in about half
/// a second when it works.
const Duration kFlvInitializeTimeout = Duration(seconds: 15);

/// Longest duration a live stream reads as. A live stream has none:
/// ExoPlayer's TIME_UNSET and AVPlayer's indefinite time both come through
/// video_player as about 1 ms. Anything longer is a VOD.
const Duration kLiveDurationMax = Duration(seconds: 1);

/// Whether an HLS route that has not shown a frame yet is still loading.
///
/// AVPlayer reports `isBuffering` only on change, so before the first frame
/// it usually stays false; the buffered end is the signal that moves. It is
/// remembered with the time it last grew, so a route counts as loading for
/// [kHlsProgressWindow] after each segment arrives.
class HlsProgress {
  Duration _end = Duration.zero;
  DateTime? _grewAt;

  bool progressing({required bool isBuffering, required Duration bufferedEnd}) {
    final now = clock.now();
    if (bufferedEnd > _end) {
      _end = bufferedEnd;
      _grewAt = now;
    }
    final grewAt = _grewAt;
    return isBuffering ||
        (grewAt != null && now.difference(grewAt) <= kHlsProgressWindow);
  }
}

/// Runs [initialize] with an upper bound of [limit].
///
/// On timeout the walk gets `connectionFailed` at once and moves to the next
/// route, and [dispose] is started without being awaited:
/// `VideoPlayerController.dispose` waits for the native create step itself and
/// is idempotent, so a player whose open never completes is still released
/// rather than left fetching. On any other failure [dispose] runs before the
/// error is rethrown.
Future<void> initializeWithin(
  Future<void> Function() initialize,
  Future<void> Function() dispose,
  Duration limit,
) async {
  final init = initialize();
  try {
    await init.timeout(limit);
  } on TimeoutException catch (e) {
    unawaited(dispose());
    throw MebiusError(
      MebiusErrorCode.connectionFailed,
      'The stream did not start in time.',
      cause: e,
    );
  } on Object {
    await dispose();
    rethrow;
  }
}

/// What one poll of a route that is still opening saw.
enum FrameProbe {
  /// The picture is moving.
  frame,

  /// No picture yet, but media is still arriving.
  progressing,

  /// No picture and no sign of progress.
  waiting,

  /// The player reported an error; this route will not recover by waiting.
  failed,
}

/// Polls [probe] until a first frame, and decides when to give up.
///
/// FLV and WebRTC ([hls] false) keep the plain [kFirstFrameTimeout] and
/// ignore everything but `frame`, exactly as before. HLS gets
/// [kHlsFirstFrameTimeout], is abandoned at once on `failed`, and past that
/// budget keeps going while the probe reports `progressing` — up to
/// [kHlsFirstFrameHardCap]. [current] is the engine's generation check: once
/// it is false the open was retired, and nothing it reads counts.
Future<bool> awaitFirstFrame({
  required Future<FrameProbe> Function() probe,
  required bool Function() current,
  required bool hls,
}) async {
  final start = clock.now();
  final budget = hls ? kHlsFirstFrameTimeout : kFirstFrameTimeout;
  final cap = hls ? kHlsFirstFrameHardCap : kFirstFrameTimeout;
  while (current()) {
    final seen = await probe();
    if (!current()) {
      return false;
    }
    if (seen == FrameProbe.frame) {
      return true;
    }
    if (hls && seen == FrameProbe.failed) {
      return false;
    }
    final elapsed = clock.now().difference(start);
    if (elapsed >= cap ||
        (elapsed >= budget && !(hls && seen == FrameProbe.progressing))) {
      return false;
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  return false;
}

/// One route to attempt, in the order the gateway prefers.
///
/// [path] is null for the WebRTC route, which is signaled rather than fetched
/// and therefore never appears in the gateway's delivery list.
class PlaybackCandidate {
  const PlaybackCandidate(
    this.pipeline, [
    this.path,
    this.qualityId,
    this.rungPath,
  ]) : flv = false;

  /// The `fast` route at [path], played as HTTP-FLV.
  const PlaybackCandidate.flv(this.path, [this.qualityId])
      : pipeline = PlaybackPipeline.scale,
        flv = true,
        rungPath = null;

  final PlaybackPipeline pipeline;
  final String? path;

  /// The rendition this route opens, or null when it is not one fixed rung
  /// (source quality, or a master playlist the platform player adapts over).
  final String? qualityId;

  /// The buffered `fast` route: HTTP-FLV, one long-lived response rather than
  /// a playlist. Played as a progressive stream, never with an HLS hint.
  final bool flv;

  /// For a master playlist the gateway serves itself: one of its rungs. The
  /// master is never redirected, so where that rung lands is where the
  /// platform player's rung requests go (see [platformKeepsRedirect]).
  final String? rungPath;
}

/// Whether this platform's player keeps re-requesting the URL a playlist
/// redirect ended on.
///
/// AVPlayer does (measured in WebKit for web 0.11.3), so on iOS a rung of a
/// laddered master is stuck on the CDN link it was first sent to. ExoPlayer
/// reloads each rung from its own URL in the master — back through the
/// gateway, onto a fresh link every time — so on Android a master never
/// needs refreshing; a route redirected straight to a link still does.
bool get platformKeepsRedirect =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// How far a scale route has got, for the stall detector.
///
/// HLS: [forwardMs], the playhead's cumulative forward movement (see
/// [ForwardProgress]). Never the buffered end as well: the buffer keeps
/// filling for a while after the decoder freezes, so counting it would hide
/// exactly the stall this detector is for.
///
/// HTTP-FLV: the buffered end. The playhead is useless there: video_player
/// clamps `value.position` to `value.duration`, and a live stream's duration
/// (ExoPlayer's TIME_UNSET) overflows to exactly 1 ms in Dart, so the position
/// read as a constant 1 ms while the picture moved — a "reconnecting" loop
/// every ~14 s in 0.5.0. What moves on a live FLV route is the buffered end:
/// media keeps arriving for as long as the route is alive, and stops when it
/// dies, which is exactly the failure the detector exists to catch.
int scaleProgress({
  required bool flv,
  required int forwardMs,
  required Duration bufferedEnd,
}) =>
    flv ? bufferedEnd.inMilliseconds : forwardMs;

/// How far a playhead has moved forward in total, in milliseconds.
///
/// Monotonic where the playhead is not. Android's player reports a live HLS
/// position relative to the live window, so it rises and then drops by a
/// segment on every playlist refresh; a detector that waits for a new high
/// would call that sawtooth a stall and reopen a healthy stream. Forward steps
/// are added up and backward jumps only move the mark, so a moving picture
/// always counts and a frozen one adds nothing. An unreadable sample (null)
/// is skipped.
class ForwardProgress {
  int _total = 0;
  Duration? _last;

  int get totalMs => _total;

  void add(Duration? position) {
    if (position == null) {
      return;
    }
    final last = _last;
    if (last != null && position > last) {
      _total += (position - last).inMilliseconds;
    }
    _last = position;
  }
}

/// How often a playing HLS route's playhead is sampled for [ForwardProgress].
/// Short enough that the step a playlist refresh takes back is never more
/// than this much of real movement.
const Duration kPlayheadSampleInterval = Duration(milliseconds: 250);

/// The platform player's playhead, or null when it cannot be read.
///
/// Not `value.position`: video_player clamps that to `value.duration`, and a
/// live stream has no real duration — ExoPlayer's TIME_UNSET overflows to
/// exactly 1 ms in Dart, and AVPlayer's live duration is as small — so
/// `value.position` stuck at that value while the picture kept moving, which
/// read as a stall and reopened a healthy iOS stream every ~12 s. The
/// platform's own answer is not clamped.
Future<Duration?> livePosition(VideoPlayerController controller) async {
  try {
    return await controller.position;
  } on Object catch (_) {
    // Disposed or mid-teardown: unknown, not zero.
    return null;
  }
}

/// Whether [controller] has rendered: initialized and the platform playhead
/// past zero.
Future<bool> _rendering(VideoPlayerController controller) async =>
    controller.value.isInitialized &&
    ((await livePosition(controller)) ?? Duration.zero) > Duration.zero;

/// Whether this platform's video player can play the buffered `fast` route.
///
/// Android's player (ExoPlayer/media3) ships an FLV extractor and plays a
/// live HTTP-FLV response as a progressive stream — the same route the web
/// SDK plays through flv.js, a few seconds behind live instead of the ten-plus
/// of CDN HLS. iOS has no FLV support at all (AVPlayer), so it keeps `wide`.
bool get platformPlaysFlv =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// Builds the ordered route list for a playback mode.
///
/// The gateway's own ordering is preserved verbatim — it knows which routes are
/// actually serving and what each costs to serve. The origin playlist is
/// appended last, both as a fallback and because every byte of it is billed to
/// us, unlike an edge route — but only when the list offers `local` or is
/// empty. A list without `local` is a CDN-only tenant whose origin the gateway
/// refuses; trying it anyway only replaced the CDN route's error with the
/// origin's 403 (TOKEN_EXPIRED).
///
/// The buffered `fast` route (HTTP-FLV) is included only when [flv] is set —
/// see [platformPlaysFlv]: on a player without an FLV demuxer it is a route
/// that could never play.
///
/// [quality] (a rendition id, null for auto), [maxHeight] and [allowed]
/// choose which rung of a laddered route is opened. Routes without
/// renditions are untouched by all three, and so is low latency.
List<PlaybackCandidate> buildCandidates(
  PlaybackPipeline preferred,
  List<MebiusDelivery> deliveries, {
  bool flv = false,
  String? quality,
  int? maxHeight,
  List<String>? allowed,
}) {
  if (preferred == PlaybackPipeline.lowLatency) {
    // A real-time session has one quality. Its fallbacks ignore the ladder
    // entirely, so their order and URLs stay exactly as they were in 0.5.1.
    return [
      const PlaybackCandidate(PlaybackPipeline.lowLatency),
      ...buildCandidates(
        PlaybackPipeline.scale,
        [for (final d in deliveries) MebiusDelivery(kind: d.kind, path: d.path)],
        flv: flv,
      ),
    ];
  }
  final out = <PlaybackCandidate>[];
  final usable = deliveries.where((d) => d.isResolvable);
  if (quality != null) {
    // A pinned rung opens only as that rung. When no route has it (or none of
    // them opens) the list runs dry and the engine falls back to auto, rather
    // than quietly playing source under a label that says otherwise.
    for (final d in usable) {
      final rung = d.renditions.where((r) => r.id == quality).firstOrNull;
      if (rung == null) {
        continue;
      }
      if (d.kind == 'fast' && flv) {
        out.add(PlaybackCandidate.flv(rung.path, rung.id));
      } else if (d.kind == 'wide') {
        out.add(PlaybackCandidate(PlaybackPipeline.scale, rung.path, rung.id));
      }
    }
    return out;
  }
  // Uncapped auto on a laddered stream plays the `wide` master playlist first,
  // so the platform player's own ABR (ExoPlayer/AVPlayer) picks the rung —
  // within [allowed], which the gateway applies to the master via `q`. FLV has
  // no master, so it moves behind `wide` as a fallback: adapting it would
  // mean our own buffering heuristic stepping rungs. The cost is HLS latency
  // instead of FLV latency in auto; a manual pick or a cap still opens FLV
  // first.
  final nativeAbr = maxHeight == null &&
      usable.any((d) => d.kind == 'wide' && d.renditions.isNotEmpty);
  PlaybackCandidate? deferredFlv;
  for (final d in usable) {
    final rungs = allowedRungs(d.renditions, allowed);
    final restricted =
        maxHeight != null || rungs.length < d.renditions.length;
    // "fast" (HTTP-FLV) only where the platform player can demux FLV; the
    // gateway lists it first, so it is tried first and `wide` stays the
    // fallback. Elsewhere it is a route that could never play.
    if (d.kind == 'fast' && flv) {
      // Highest allowed rung under the cap; source when nothing restricts it.
      final rung = restricted ? pickRendition(rungs, maxHeight) : null;
      final c = PlaybackCandidate.flv(rung?.path ?? d.path, rung?.id);
      if (nativeAbr) {
        deferredFlv = c;
      } else {
        out.add(c);
      }
    } else if (d.kind == 'wide') {
      final rung = maxHeight != null ? pickRendition(rungs, maxHeight) : null;
      out.add(
        PlaybackCandidate(
          PlaybackPipeline.scale,
          rung?.path ??
              (restricted && rungs.isNotEmpty
                  ? _withQuery(d.path, rungs)
                  : d.path),
          rung?.id,
          rung == null ? rungs.firstOrNull?.path : null,
        ),
      );
      if (deferredFlv != null) {
        out.add(deferredFlv);
        deferredFlv = null;
      }
    } else if (d.kind == 'local') {
      out.add(PlaybackCandidate(PlaybackPipeline.scale, d.path));
    }
  }
  // Only reachable if the gateway ever listed `wide` before `fast`.
  if (deferredFlv != null) {
    out.add(deferredFlv);
  }
  // Origin playlist, addressed without a delivery path.
  if (deliveries.isEmpty || deliveries.any((d) => d.kind == 'local')) {
    out.add(const PlaybackCandidate(PlaybackPipeline.scale));
  }
  return out;
}

/// The master playlist [path] limited to [rungs]: the gateway drops every
/// variant not named in `q`. The token is appended after it as usual.
String _withQuery(String path, List<MebiusQuality> rungs) {
  final ids = rungs.map((r) => Uri.encodeQueryComponent(r.id)).join(',');
  return '$path${path.contains('?') ? '&' : '?'}q=$ids';
}

/// The rungs of [ladder] named in [allowed], in ladder order.
///
/// Null or empty [allowed] means every rung, and so does a set that names
/// none of them: a filter that leaves nothing to play is ignored rather than
/// turning a laddered stream into an unplayable one.
List<MebiusQuality> allowedRungs(
  List<MebiusQuality> ladder,
  List<String>? allowed,
) {
  if (allowed == null || allowed.isEmpty) {
    return ladder;
  }
  final kept = ladder.where((r) => allowed.contains(r.id)).toList();
  return kept.isEmpty ? ladder : kept;
}

/// The highest of [rungs] at or under [maxHeight] (no cap when null) — the
/// lowest rung when none fits. Null only for an empty ladder.
///
/// ponytail: a cap pins one fixed rung, so capped auto does not adapt below
/// it. A native cap over a platform channel (ExoPlayer track-selection max
/// video size, AVPlayer `preferredMaximumResolution`) on the master playlist
/// would keep ABR under the cap; add it when a capped viewer needs to adapt.
MebiusQuality? pickRendition(List<MebiusQuality> rungs, int? maxHeight) {
  if (rungs.isEmpty) {
    return null;
  }
  final byHeight = [...rungs]..sort((a, b) => b.height.compareTo(a.height));
  return byHeight.firstWhere(
    (r) => maxHeight == null || r.height <= maxHeight,
    orElse: () => byHeight.last,
  );
}

/// Video frames the decoder has actually produced, from a `getStats()` snapshot.
///
/// This is the honest answer to "is it playing?". The alternatives all lie: a
/// peer connection reports `connected`, and a video track reports `enabled`,
/// from the moment the session is negotiated — both stay true forever on a route
/// that never sends a single frame.
///
/// `framesReceived` is accepted where `framesDecoded` is missing, because not
/// every platform reports the latter and frames arriving is still proof that
/// media is flowing. Note the `??`: present-and-zero is a real answer and does
/// NOT fall back — media arriving with nothing decoded is exactly the stall we
/// must keep waiting through. A report with neither counter counts as zero: not
/// proven must not read as playing.
///
/// ponytail: `framesReceived` counts frames assembled before decode, so
/// `framesReceived > 0 && framesDecoded == 0` is what a stream missing a
/// keyframe or carrying a codec this device cannot decode looks like — the 0.2.1
/// failure mode, one release ago. Every platform this SDK targets does report
/// `framesDecoded`, so the fallback is near-dead code; drop it if a platform
/// without the counter never shows up.
///
/// Every inbound video report is summed rather than trusting the first: report
/// ordering is unspecified (Android builds it from a hash map), so a session
/// with two video entries could otherwise answer 0 while video was flowing and
/// fail over a route that was working.
///
/// Only inbound video is counted. A monitor publishes and plays on one device,
/// so counting the outbound side would report a frame for a route that received
/// none. `mediaType` is accepted alongside `kind` because matching only the spec
/// field would fail silently on a platform that emits just the legacy alias: no
/// report matches, every real-time route fails over, and nothing says why.
int decodedVideoFrames(List<StatsReport> reports) {
  var total = 0;
  for (final r in reports) {
    if (r.type != 'inbound-rtp') continue;
    final values = r.values;
    if ((values['kind'] ?? values['mediaType']) != 'video') continue;
    final decoded = values['framesDecoded'] ?? values['framesReceived'];
    if (decoded is num) {
      total += decoded.toInt();
    }
  }
  return total;
}

/// Drives inbound playback for a single stream.
class PlaybackEngine {
  PlaybackEngine({
    required this.signaling,
    required this.pipeline,
    this.iceServers = const <Map<String, dynamic>>[],
    this.openPeerConnection = createPeerConnection,
  });

  final GatewaySignaling signaling;
  final PlaybackPipeline pipeline;

  /// ICE servers (TURN/STUN) for the real-time route.
  final List<Map<String, dynamic>> iceServers;

  final OpenPeerConnection openPeerConnection;

  /// Routes supplied by the gateway, in the gateway's preferred order.
  List<MebiusDelivery> deliveries = const <MebiusDelivery>[];

  /// Chosen rendition id, or null for auto. Read on every [start].
  String? quality;

  /// Auto-mode height cap, or null for none. Read on every [start].
  int? maxHeight;

  /// Rendition ids auto may use, or null for all. Read on every [start].
  List<String>? allowed;

  /// What the last successful [start] opened: the rung id (null when not one
  /// fixed rung), and whether auto chose it.
  String? openedQualityId;
  bool openedAuto = true;
  String? _openedKey;

  /// Whether the quality choice moved since the last successful [start] —
  /// the open that landed is stale and should be redone (latest wins).
  bool get selectionChanged =>
      _openedKey != _selectionKey(quality, maxHeight, allowed);

  // A manual pick overrides the cap and the allowed set, so they are not part
  // of its key.
  static String _selectionKey(String? q, int? cap, List<String>? allowed) =>
      q != null ? 'q:$q' : 'auto:$cap:${allowed?.join(',')}';

  // Low-latency (WebRTC) state.
  RTCPeerConnection? _pc;
  MediaStream? _remoteStream;
  String? _resourceUrl;

  // Scale (HLS) state.
  VideoPlayerController? _videoController;

  /// The serving scale route is the buffered `fast` route (HTTP-FLV).
  bool _flv = false;

  /// The serving HLS route's `#EXT-X-TARGETDURATION`, when its playlist
  /// (or, for a multivariant one, its first variant) named one.
  Duration? _targetDuration;

  /// [_targetDuration] came from a multivariant playlist's first variant.
  bool _targetFromVariant = false;

  /// Counts scale opens, so a late variant answer is matched to its own.
  int _scaleOpens = 0;

  /// The serving HLS route's target duration, for the live-edge floor: only
  /// when its own (media) playlist named one. A variant's says nothing about
  /// the rung adaptive bitrate actually plays, which may be a short-GOP one.
  Duration? get targetDuration =>
      _flv || _targetFromVariant ? null : _targetDuration;

  /// How long the serving route may stand still before it is reopened.
  Duration get stallTimeout => stallTimeoutFor(
        hls: _videoController != null && !_flv,
        targetDuration: _targetDuration,
      );

  /// Forward movement of the serving HLS route's playhead, and the timer that
  /// samples it. Both belong to one controller and go with it in [_release].
  ForwardProgress _forward = ForwardProgress();
  Timer? _sampler;

  /// The serving route is a path-signed CDN link (see signed_link.dart): how
  /// to open it again, and the timer that does so before the link expires.
  _Signed? _signed;
  Timer? _refresh;
  bool _refreshing = false;

  /// Bumped each time the picture's source changes: a route opened (platform
  /// player ready, or the real-time stream arrived), or a refresh replaced
  /// the serving player. `MebiusView` listens, so the right surface shows
  /// without the app rebuilding anything.
  final ValueNotifier<int> controllerSwaps = ValueNotifier<int>(0);

  /// Jitter for the refresh time. Replaced in tests.
  @visibleForTesting
  double Function() random = Random().nextDouble;

  double _volume = 1;

  /// Builds the platform player for a scale route. Replaced in tests.
  @visibleForTesting
  VideoPlayerController Function(Uri url, VideoFormat? formatHint)
      createController = (url, formatHint) =>
          VideoPlayerController.networkUrl(url, formatHint: formatHint);

  /// Bumped by [stop]. An open captures it when it begins and publishes into
  /// the fields above only while it is unchanged, so an open that outlives a
  /// [stop] — a quality reopen still in flight when the viewer switched
  /// streams — releases what it made instead of replacing the newer session.
  int _gen = 0;

  @visibleForTesting
  int get generation => _gen;

  static const MebiusError _stopped = MebiusError(
    MebiusErrorCode.connectionFailed,
    'Playback was stopped before the stream opened.',
  );

  bool get isPlaying => _pc != null || _videoController != null;

  /// Remote media stream for low-latency mode (null in scale mode).
  MediaStream? get remoteStream => _remoteStream;

  /// Controller backing scale-mode playback (null in low-latency mode).
  VideoPlayerController? get videoController => _videoController;

  /// Begins playback of [streamId], walking the route list until one delivers.
  ///
  /// A route that opens successfully is not yet a route that plays, so each one
  /// is given [kFirstFrameTimeout] to produce a frame before the next is tried.
  /// Without this, a route that connects and sends nothing leaves the viewer on
  /// a black frame indefinitely — there is no error to react to.
  Future<void> start(String streamId) async {
    if (isPlaying) {
      return;
    }
    final gen = _gen;
    final pinned = quality;
    if (pinned != null) {
      try {
        await _walk(streamId, pinned, gen);
        return;
      } on Object catch (_) {
        if (gen != _gen) {
          rethrow;
        }
        // A pinned rung that will not open — the vendor may skip a rung larger
        // than the source — falls back to auto rather than failing. Unless the
        // viewer already picked something else meanwhile.
        if (quality == pinned) {
          quality = null;
        }
      }
    }
    await _walk(streamId, null, gen);
  }

  Future<void> _walk(String streamId, String? pinned, int gen) async {
    final cap = maxHeight;
    final allow = allowed;
    Object? lastError;
    for (final candidate in buildCandidates(
      pipeline,
      deliveries,
      flv: platformPlaysFlv,
      quality: pinned,
      maxHeight: cap,
      allowed: allow,
    )) {
      // Stopped mid-walk: whatever runs now belongs to a newer session.
      if (gen != _gen) {
        throw _stopped;
      }
      try {
        final ok = await openCandidate(streamId, candidate, gen);
        if (gen != _gen) {
          // stop() already released what this open published.
          throw _stopped;
        }
        if (ok) {
          openedQualityId = candidate.qualityId;
          openedAuto = pinned == null;
          _openedKey = _selectionKey(pinned, cap, allow);
          return;
        }
        lastError = const MebiusError(
          MebiusErrorCode.connectionFailed,
          'A Mebius route delivered no video.',
        );
      } on Object catch (e) {
        if (gen != _gen) {
          throw _stopped;
        }
        lastError = e;
      }
      // Release the dead route before opening the next one; leaving a peer
      // connection or a platform player attached leaks it for the whole session.
      await _release();
    }
    throw MebiusError.from(
      lastError ??
          const MebiusError(
            MebiusErrorCode.connectionFailed,
            'No Mebius route could play this stream.',
          ),
    );
  }

  /// Opens one route and resolves whether it produced a first frame. The seam
  /// tests replace to drive route outcomes without a platform player.
  ///
  /// Publishes into the engine's state only while [gen] is current; once it is
  /// not, disposes what it made itself and stops.
  @visibleForTesting
  Future<bool> openCandidate(
    String streamId,
    PlaybackCandidate candidate,
    int gen,
  ) async {
    switch (candidate.pipeline) {
      case PlaybackPipeline.lowLatency:
        await _startLowLatency(streamId, gen);
      case PlaybackPipeline.scale:
        await _startScale(
          streamId,
          candidate.path,
          gen,
          flv: candidate.flv,
          rungPath: candidate.rungPath,
        );
    }
    final progress = HlsProgress();
    return awaitFirstFrame(
      // Never reads a newer session's frame as this open's.
      current: () => gen == _gen,
      hls: candidate.pipeline == PlaybackPipeline.scale && !candidate.flv,
      probe: () async {
        final controller = _videoController;
        if (controller == null) {
          return await _hasFrame() ? FrameProbe.frame : FrameProbe.waiting;
        }
        final v = controller.value;
        if (v.hasError) {
          return FrameProbe.failed;
        }
        if (await _rendering(controller)) {
          return FrameProbe.frame;
        }
        // Progress is buffering or the buffered end moving recently, not
        // "initialized": every route that reaches this wait is initialized,
        // stuck ones included.
        return progress.progressing(
          isBuffering: v.isBuffering,
          bufferedEnd:
              v.buffered.isEmpty ? Duration.zero : v.buffered.last.end,
        )
            ? FrameProbe.progressing
            : FrameProbe.waiting;
      },
    );
  }

  /// Whether the stream is actually rendering.
  ///
  /// Progress of the picture is the signal, not "initialized" or "connected" —
  /// both of those are true on a route that is sending nothing.
  Future<bool> _hasFrame() async {
    final controller = _videoController;
    if (controller != null) {
      return _rendering(controller);
    }
    // For the WebRTC route, ask the decoder. A track object is not evidence: it
    // exists from the moment the session is negotiated, so reading it as "a
    // frame arrived" defused the very watchdog that was meant to catch a route
    // which connects and then sends nothing.
    final pc = _pc;
    if (pc == null) {
      return false;
    }
    try {
      return decodedVideoFrames(await pc.getStats()) > 0;
    } on Object catch (_) {
      // flutter_webrtc throws a bare String from native getStats, and iOS throws
      // when the connection has left the plugin registry — which is reachable
      // because stop() is public and can land mid-poll. Left uncaught it becomes
      // the caller's error: MebiusError.from maps a non-MebiusError to
      // MebiusErrorCode.unknown with toString() as the user-facing message, so a
      // stats hiccup leaked an internal libwebrtc string and reported UNKNOWN
      // where CONNECTION_FAILED was the truth. Unavailable stats is not playing.
      return false;
    }
  }

  Future<void> _startLowLatency(String streamId, int gen) async {
    final pc = await openPeerConnection(peerConfiguration(iceServers));
    if (gen != _gen) {
      await pc.close();
      await pc.dispose();
      throw _stopped;
    }
    // Published: from here a stop() closes it, and the awaits below throw.
    _pc = pc;

    pc.onTrack = (event) {
      if (_pc == pc && event.streams.isNotEmpty) {
        _remoteStream = event.streams.first;
        controllerSwaps.value += 1;
      }
      // Each new audio track (first open, reopen, recovery) gets the volume
      // set before it arrived.
      if (_pc == pc && event.track.kind == 'audio') {
        unawaited(_applyTrackVolume(event.track));
      }
    };

    await pc.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
    );
    await pc.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
    );

    final offer = await pc.createOffer();
    await pc.setLocalDescription(offer);

    final result = await signaling.playOffer(streamId, offer.sdp ?? '');
    if (gen != _gen) {
      final resource = result.resourceUrl;
      if (resource != null) {
        await signaling.deleteResource(resource);
      }
      throw _stopped;
    }
    _resourceUrl = result.resourceUrl;
    await pc.setRemoteDescription(
      RTCSessionDescription(result.answerSdp, 'answer'),
    );
  }

  Future<void> _startScale(
    String streamId,
    String? deliveryPath,
    int gen, {
    bool flv = false,
    String? rungPath,
  }) async {
    String routeUrl() => deliveryPath == null
        ? signaling.scalePlaylistUrl(streamId)
        : signaling.deliveryUrl(deliveryPath);
    final url = routeUrl();
    _targetDuration = null;
    _targetFromVariant = false;
    final open = ++_scaleOpens;
    final landed = await signaling.ensureScaleReachable(
      streamId,
      url,
      flv
          ? null
          : (target, {required fromVariant}) {
              // A variant answers late (it is not awaited): only for this
              // open, never one since replaced.
              if (gen == _gen && open == _scaleOpens) {
                _targetDuration = target;
                _targetFromVariant = fromVariant;
              }
            },
    );
    if (gen != _gen) {
      throw _stopped;
    }
    // Delivery paths (`/d/wide/{id}`) carry no `.m3u8` extension, and Android's
    // player guesses the container from the URL: without the hint it opens the
    // playlist as a progressive file and fails with UnrecognizedInputFormat.
    // FLV is exactly that progressive case, so it gets no hint and the player
    // sniffs the container.
    final controller =
        createController(Uri.parse(url), flv ? null : VideoFormat.hls);
    // Published: from here a stop() disposes it.
    _videoController = controller;
    _flv = flv;
    try {
      await initializeWithin(
        controller.initialize,
        // Unpublished first, so nothing (MebiusView, readStats, a concurrent
        // stop) reaches a controller that is being disposed.
        () {
          if (_videoController == controller) {
            _videoController = null;
          }
          return controller.dispose();
        },
        flv ? kFlvInitializeTimeout : kHlsInitializeTimeout,
      );
    } catch (e) {
      // initializeWithin has disposed it, or will once a late open settles.
      if (_videoController == controller) {
        _videoController = null;
      }
      if (gen != _gen) {
        throw _stopped;
      }
      throw e is MebiusError
          ? e
          : MebiusError(
              MebiusErrorCode.connectionFailed,
              'Playback could not be started for this stream.',
              cause: e,
            );
    }
    if (gen != _gen) {
      // stop() already disposed it.
      throw _stopped;
    }
    await controller.setVolume(_volume);
    await controller.play();
    if (gen == _gen && _videoController == controller) {
      controllerSwaps.value += 1;
    }
    if (!flv && gen == _gen && _videoController == controller) {
      _sampleForward(controller);
      unawaited(_track(streamId, routeUrl, rungPath, landed, controller, gen));
    }
  }

  /// Arms the refresh when the route that just opened is a path-signed link
  /// (SportStream on Bunny). Anything else — Shortie's CDNetworks links, the
  /// origin playlist, a gateway-served master on Android — gets nothing: no
  /// timer, no request, no second player.
  Future<void> _track(
    String streamId,
    String Function() routeUrl,
    String? rungPath,
    Uri? landed,
    VideoPlayerController controller,
    int gen,
  ) async {
    var probe = routeUrl;
    var expires = signedLinkExpiry(landed);
    if (expires == null && rungPath != null && platformKeepsRedirect) {
      probe = () => signaling.deliveryUrl(rungPath);
      try {
        expires = signedLinkExpiry(
          await signaling.ensureScaleReachable(streamId, probe()),
        );
      } on Object catch (_) {
        // Playback is untouched; this route just is not refreshed.
        return;
      }
    }
    if (expires == null || gen != _gen || _videoController != controller) {
      return;
    }
    _signed = _Signed(streamId, routeUrl, probe, expires);
    _arm(signedLinkRefreshDelay(expires, clock.now(), random()), gen);
  }

  void _arm(Duration delay, int gen) {
    _refresh?.cancel();
    _refresh = Timer(delay, () => unawaited(_swap(gen)));
  }

  /// Replaces the serving player with one opened afresh through the gateway
  /// (current token, so a fresh link). Make-before-break: the old player keeps
  /// playing until the new one shows a frame, so the viewer sees the picture
  /// jump to the new player's live position rather than a black screen.
  ///
  /// Why a second player rather than rewriting requests as web 0.11.3 does:
  /// video_player exposes no hook into the platform player's requests
  /// (ExoPlayer's data source, AVPlayer's resource loader).
  Future<void> _swap(int gen) async {
    final s = _signed;
    final old = _videoController;
    if (s == null || old == null || gen != _gen || _refreshing) {
      return;
    }
    bool live() => gen == _gen && _videoController == old && _signed == s;
    _refreshing = true;
    final fresh = await _openFresh(s, live).whenComplete(() {
      _refreshing = false;
    });
    if (!live()) {
      if (fresh != null) {
        unawaited(fresh.$1.dispose());
      }
      return;
    }
    if (fresh == null) {
      // Try again while the link being replaced still works. Past that a
      // refused reload is the stall detector's, as before.
      if (clock.now().isBefore(s.expires)) {
        _arm(kSignedLinkMinGap, gen);
      }
      return;
    }
    final (next, expires) = fresh;
    _videoController = next;
    s
      ..expires = expires
      ..errorRefreshed = false;
    // Same counter: the stall detector must not read the new player's
    // playhead starting over as a freeze.
    _sampleForward(next, _forward);
    controllerSwaps.value += 1;
    _arm(signedLinkRefreshDelay(expires, clock.now(), random()), gen);
    await next.setVolume(min(_volume, 1));
    await old.dispose();
  }

  /// A new, silent player on [s] that has shown a frame, and when its link
  /// expires. Null when that could not be had.
  Future<(VideoPlayerController, DateTime)?> _openFresh(
    _Signed s,
    bool Function() live,
  ) async {
    VideoPlayerController? made;
    try {
      final expires = signedLinkExpiry(
        await signaling.ensureScaleReachable(s.streamId, s.probe()),
      );
      if (expires == null || !live()) {
        return null;
      }
      final next = made = createController(Uri.parse(s.url()), VideoFormat.hls);
      await initializeWithin(
        next.initialize,
        next.dispose,
        kHlsInitializeTimeout,
      );
      await next.setVolume(0);
      await next.play();
      final shown = await awaitFirstFrame(
        current: live,
        hls: true,
        probe: () async => next.value.hasError
            ? FrameProbe.failed
            : await _rendering(next)
                ? FrameProbe.frame
                : FrameProbe.waiting,
      );
      if (shown) {
        made = null;
        return (next, expires);
      }
    } on Object catch (_) {
      // Refused, unreachable, or the new player failed: no new player.
    } finally {
      if (made != null) {
        unawaited(made.dispose());
      }
    }
    return null;
  }

  /// The serving player failed — on a signed route most likely a reload the
  /// CDN refused (403) because the timer was late (app suspended). Refresh at
  /// once, once per link; if that fails too, recovery takes over.
  void _refreshOnError() {
    final s = _signed;
    if (s == null || s.errorRefreshed) {
      return;
    }
    s.errorRefreshed = true;
    unawaited(_swap(_gen));
  }

  void _sampleForward(
    VideoPlayerController controller, [
    ForwardProgress? keep,
  ]) {
    _sampler?.cancel();
    final forward = _forward = keep ?? ForwardProgress();
    var busy = false;
    _sampler = Timer.periodic(kPlayheadSampleInterval, (_) async {
      // Never asks a controller that is no longer serving; a slow answer is
      // not overlapped by the next tick.
      if (busy || _videoController != controller) {
        return;
      }
      if (_signed != null && controller.value.hasError) {
        _refreshOnError();
        return;
      }
      busy = true;
      final position = await livePosition(controller);
      busy = false;
      if (_videoController == controller) {
        forward.add(position);
      }
    });
  }

  /// Moves the serving CDN route's playhead [by] forward: the delay a stall
  /// added, which the platform player would otherwise keep for the rest of
  /// the session (see `LiveEdgeTracker`).
  ///
  /// Through the platform interface, not `VideoPlayerController.seekTo`: that
  /// clamps the target to `value.duration`, which is ~1 ms on a live stream,
  /// and would send the playhead to the start of the live window.
  ///
  /// HLS seeks inside what is buffered. A live FLV response cannot be seeked:
  /// ExoPlayer treats the seek as one to 0 and reloads the response, which
  /// the CDN starts at its newest keyframe. Same result, the live edge.
  ///
  /// Resolves whether the seek was made: false when there was no serving
  /// player, its playhead could not be read, or the seek failed.
  Future<bool> skipAhead(Duration by) async {
    final controller = _videoController;
    if (controller == null) {
      return false;
    }
    final at = await livePosition(controller);
    if (at == null || _videoController != controller) {
      return false;
    }
    try {
      // `playerId` is marked for tests only, but it is the controller's
      // platform handle and the only way to reach the unclamped seek.
      // ignore: invalid_use_of_visible_for_testing_member
      await VideoPlayerPlatform.instance.seekTo(controller.playerId, at + by);
      return true;
    } on Object catch (_) {
      // Torn down meanwhile: nothing moved.
      return false;
    }
  }

  /// Stops playback and releases resources. Any open still in flight is
  /// retired with it.
  Future<void> stop() async {
    _gen += 1;
    await _release();
  }

  /// Releases the current route. Everything is detached before the first
  /// await, so a route published meanwhile is never the one torn down.
  Future<void> _release() async {
    final resource = _resourceUrl;
    final pc = _pc;
    final controller = _videoController;
    _resourceUrl = null;
    _pc = null;
    _remoteStream = null;
    _videoController = null;
    _sampler?.cancel();
    _sampler = null;
    _refresh?.cancel();
    _refresh = null;
    _signed = null;
    if (resource != null) {
      await signaling.deleteResource(resource);
    }
    // dispose() as well as close(): only dispose removes the connection from the
    // plugin's registry. Pre-existing, but this fix is what makes it reachable —
    // the real-time route used to always report success, so failover never ran
    // and no connection was ever abandoned. Now every viewer on a dead route
    // would leak one for the session.
    await pc?.close();
    await pc?.dispose();
    if (controller != null) {
      await controller.pause();
      await controller.dispose();
    }
  }

  /// Highest gain the real-time route accepts: libwebrtc's remote audio
  /// source takes a gain in 0..10.
  static const double maxVolume = 10;

  /// Sets the playback volume: 0 mutes, 1.0 is unity gain.
  ///
  /// Above 1.0 the real-time route amplifies the decoded audio (up to
  /// [maxVolume]; loud input clips). The scale route's platform player stops
  /// at 1.0.
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, maxVolume);
    await _videoController?.setVolume(min(_volume, 1));
    for (final track
        in _remoteStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      await _applyTrackVolume(track);
    }
  }

  /// Sets the gain of one remote audio track. Replaced in tests.
  @visibleForTesting
  Future<void> Function(double volume, MediaStreamTrack track) setTrackVolume =
      Helper.setVolume;

  Future<void> _applyTrackVolume(MediaStreamTrack track) async {
    track.enabled = _volume > 0;
    try {
      await setTrackVolume(_volume, track);
    } on Object catch (_) {
      // A track already gone from the plugin's registry (route closing): the
      // next track gets the volume when it arrives.
    }
  }

  /// Collects a lightweight stats snapshot from the active session.
  ///
  /// Carries a `progress` entry alongside the reportable numbers: a monotonic
  /// count of how far playback has actually got, which is the only evidence
  /// Flutter has that a route is still alive. Neither pipeline reports its own
  /// death — the platform player holds its last frame and goes on claiming to be
  /// initialized, and a peer connection reports `connected` long after the far
  /// end stopped sending — but both of these counters only move while media is
  /// arriving. It rides along with the stats rather than being read separately,
  /// because on the real-time route that would mean a second native `getStats`
  /// every tick for one integer.
  ///
  /// `progress` is -1 when it could not be read. Not 0: a stats call that throws
  /// says nothing about the stream, and 0 would read as the playhead jumping
  /// backwards to whatever is comparing successive values.
  Future<Map<String, num>> readStats() async {
    final pc = _pc;
    if (pc != null) {
      var bitrate = 0.0;
      var fps = 0.0;
      var progress = -1;
      try {
        final reports = await pc.getStats();
        for (final r in reports) {
          if (r.type == 'inbound-rtp') {
            final values = r.values;
            fps = (values['framesPerSecond'] as num?)?.toDouble() ?? fps;
            final bytes = (values['bytesReceived'] as num?)?.toDouble() ?? 0;
            bitrate = bytes * 8 / 1000;
          }
        }
        progress = decodedVideoFrames(reports);
      } on Object catch (_) {
        // Same reasoning as _hasFrame: flutter_webrtc throws a bare String from
        // native getStats, and stop() is public enough to land mid-poll.
      }
      return {'bitrate': bitrate, 'fps': fps, 'buffered': 0, 'progress': progress};
    }
    final controller = _videoController;
    if (controller != null && controller.value.hasError && _signed != null) {
      // A signed route whose player failed and could not be refreshed: no
      // progress, so the stall detector hands it to recovery. (Other routes
      // keep 0.8.5's behaviour.)
      return const {'progress': -1};
    }
    if (controller != null && controller.value.isInitialized) {
      final flv = _flv;
      final position = await livePosition(controller);
      final v = controller.value;
      final bufferedEnd =
          v.buffered.isEmpty ? Duration.zero : v.buffered.last.end;
      return {
        'bitrate': 0,
        'fps': 0,
        'buffered': v.buffered.isEmpty
            ? 0
            : (bufferedEnd - (position ?? v.position)).inMilliseconds,
        'progress': scaleProgress(
          flv: flv,
          forwardMs: _forward.totalMs,
          bufferedEnd: bufferedEnd,
        ),
        // For the live-edge catch-up: the buffer ahead of the real playhead,
        // on a live route only. A live stream has no duration (ExoPlayer's
        // TIME_UNSET, AVPlayer's indefinite time, both read as ~1 ms here); a
        // VOD has its length and is never moved.
        if (position != null &&
            v.buffered.isNotEmpty &&
            v.duration <= kLiveDurationMax)
          'ahead': (bufferedEnd - position).inMilliseconds,
        if (flv) 'flv': 1,
      };
    }
    return const {};
  }
}

/// A path-signed route being kept fresh.
class _Signed {
  _Signed(this.streamId, this.url, this.probe, this.expires);

  final String streamId;

  /// The route, with the current token: what a refresh opens.
  final String Function() url;

  /// Where to read the next link's expiry: the route itself, or one rung of
  /// a gateway-served master.
  final String Function() probe;

  /// When the serving player's link stops working.
  DateTime expires;

  /// A player failure has already triggered a refresh on this link.
  bool errorRefreshed = false;
}
