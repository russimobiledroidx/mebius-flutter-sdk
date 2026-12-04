import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mebius/mebius.dart';
import 'package:mebius/src/internal/gateway_signaling.dart';
import 'package:mebius/src/internal/playback_engine.dart';

import 'support/redirecting_client.dart';

/// SportStream on Bunny: the gateway lists `wide` only, 302s it to a signed
/// Bunny URL, and refuses the origin playlist (`/live/`) for this tenant.
const _wideOnly = [MebiusDelivery(kind: 'wide', path: '/d/wide/s')];

/// `/d/wide` is redirected to a Bunny edge that refuses with 403 (zone limit,
/// signature); `/live/` is refused by the gateway itself, as it does for a
/// CDN-only tenant.
RedirectingClient _bunnyRefusing() => RedirectingClient(
      (url) => url.path.startsWith('/d/')
          ? (Uri.parse('https://zone.b-cdn.net/o/s/index.m3u8'), 403)
          : (url, 403),
    );

/// The first open plays without a platform player; every later one is the
/// real open (probe first, so it never reaches the platform player).
class _Engine extends PlaybackEngine {
  _Engine(GatewaySignaling signaling)
      : super(signaling: signaling, pipeline: PlaybackPipeline.scale);

  final List<Duration> opens = <Duration>[];
  Duration Function() now = () => Duration.zero;
  bool _playing = false;

  @override
  bool get isPlaying => _playing;

  @override
  Future<bool> openCandidate(
    String streamId,
    PlaybackCandidate candidate,
    int gen,
  ) async {
    opens.add(now());
    if (opens.length == 1) {
      return _playing = true;
    }
    return super.openCandidate(streamId, candidate, gen);
  }

  // A picture that stands still: the stall detector's input.
  @override
  Future<Map<String, num>> readStats() async =>
      _playing ? {'progress': 0} : const {};

  @override
  Future<void> stop() async {
    _playing = false;
    await super.stop();
  }
}

void main() {
  test('a refused route reports CONNECTION_FAILED and never tries origin',
      () async {
    final client = _bunnyRefusing();
    final engine = PlaybackEngine(
      signaling: GatewaySignaling(
        gateway: 'https://engine.example',
        token: 'tok',
        httpClient: client,
      ),
      pipeline: PlaybackPipeline.scale,
    )..deliveries = _wideOnly;
    await expectLater(
      engine.start('s'),
      throwsA(isA<MebiusError>()
          .having((e) => e.code, 'code', MebiusErrorCode.connectionFailed),),
    );
    expect(client.requested.map((u) => u.path), ['/d/wide/s']);
  });

  test('a lost CDN-only route is retried on wide with backoff, then ended',
      () {
    fakeAsync((async) {
      final client = _bunnyRefusing();
      final signaling = GatewaySignaling(
        gateway: 'https://engine.example',
        token: 'tok',
        httpClient: client,
      );
      final engine = _Engine(signaling)
        ..deliveries = _wideOnly
        ..now = () => async.elapsed;
      final player = MebiusPlayer.internal(
        signaling: signaling,
        mode: MebiusPlayerMode.auto,
        deliveries: _wideOnly,
        engine: engine,
      );
      final events = <MebiusPlayerEventType>[];
      player.events.listen((e) => events.add(e.type));

      unawaited(player.play('s'));
      async.elapse(const Duration(minutes: 2));

      // One open that played, then five reopens spaced 2, 4, 8, 16 s apart:
      // the recovery backoff, not a tight loop.
      final reopens = engine.opens.skip(1).toList();
      expect(reopens, hasLength(5));
      expect(
        [for (var i = 1; i < reopens.length; i++) reopens[i] - reopens[i - 1]],
        const [
          Duration(seconds: 2),
          Duration(seconds: 4),
          Duration(seconds: 8),
          Duration(seconds: 16),
        ],
      );
      // Only ever the Bunny route; the origin is never asked.
      expect(client.requested.map((u) => u.path).toSet(), {'/d/wide/s'});
      expect(client.requested, hasLength(5));
      expect(events.last, MebiusPlayerEventType.ended);
      unawaited(player.dispose());
      async.flushMicrotasks();
    });
  });
}
