import 'dart:async';

import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mebius/mebius.dart';
import 'package:mebius/src/internal/gateway_signaling.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'support/redirecting_client.dart';

/// Platform players whose picture moves from the moment they open, until the
/// test makes one fail ([fail]) the way a 403 on a reload does.
class _Platform extends VideoPlayerPlatform {
  final Map<int, DateTime> openedAt = {};
  final Map<int, DateTime> disposedAt = {};
  final Map<int, List<double>> volume = {};
  final Set<int> failed = {};
  final Map<int, StreamController<VideoEvent>> _events = {};
  int get opened => openedAt.length;

  int get alive => opened - disposedAt.length;

  /// What a native player reports when a playlist reload is refused.
  void fail(int id) {
    failed.add(id);
    _events[id]!.addError(
      PlatformException(code: 'VideoError', message: 'Response code: 403'),
    );
  }

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = openedAt.length + 1;
    openedAt[id] = clock.now();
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
          duration: const Duration(milliseconds: 1),
          size: const Size(1280, 720),
        ),
      ),
    );
    return events.stream;
  }

  @override
  Future<Duration> getPosition(int playerId) async {
    if (failed.contains(playerId)) {
      return const Duration(seconds: 1);
    }
    return clock.now().difference(openedAt[playerId]!);
  }

  @override
  Future<void> dispose(int playerId) async =>
      disposedAt[playerId] = clock.now();

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async =>
      (this.volume[playerId] ??= []).add(volume);

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      Text('player ${options.playerId}', textDirection: TextDirection.ltr);
}

const _ttl = Duration(seconds: 300);

/// The gateway's 302 for a SportStream route: a Bunny link signed for the
/// stream directory, valid [_ttl] from the moment it is minted.
Uri _bunny(String dir) {
  final expires = clock.now().add(_ttl).millisecondsSinceEpoch ~/ 1000;
  return Uri.parse(
    'https://zone.b-cdn.net/bcdn_token=HS256-x&token_path=%2Fo%2F$dir%2F'
    '&expires=$expires/o/$dir/index.m3u8',
  );
}

/// The same route on Shortie: CDNetworks, signed in the query.
Uri _cdnetworks(String file) => Uri.parse(
      'https://pull.cdnetworks.example/live/$file'
      '?wsSecret=abc&wsTime=${clock.now().millisecondsSinceEpoch ~/ 1000}',
    );

class _Run {
  _Run(this.platform, this.client, this.events, this.player);
  final _Platform platform;
  final RedirectingClient client;
  final List<MebiusPlayerEventType> events;
  final MebiusPlayer player;

  int count(MebiusPlayerEventType t) => events.where((e) => e == t).length;
}

/// Plays [deliveries] for [watch] of fake time and hands back what happened.
/// [during] runs at the given offsets, to inject failures.
void _play(
  List<MebiusDelivery> deliveries,
  (Uri, int) Function(Uri request) gateway, {
  required Duration watch,
  required void Function(_Run run, FakeAsync async) expectations,
  Map<Duration, void Function(_Run run)> during = const {},
  double volume = 0.8,
}) {
  fakeAsync((async) {
    final platform = _Platform();
    VideoPlayerPlatform.instance = platform;
    final client = RedirectingClient(gateway);
    final player = MebiusPlayer.internal(
      signaling: GatewaySignaling(
        gateway: 'https://engine.example',
        token: 'tok',
        httpClient: client,
      ),
      mode: MebiusPlayerMode.scale,
      deliveries: deliveries,
    );
    player.engine.random = () => 0.5;
    final events = <MebiusPlayerEventType>[];
    player.events.listen((e) {
      if (e.type != MebiusPlayerEventType.stats) {
        events.add(e.type);
      }
    });
    final run = _Run(platform, client, events, player);
    unawaited(player.play('s'));
    unawaited(player.setVolume(volume));
    var at = Duration.zero;
    for (final step in (during.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key)))) {
      async.elapse(step.key - at);
      at = step.key;
      step.value(run);
    }
    async.elapse(watch - at);
    expectations(run, async);
    unawaited(player.dispose());
    async.elapse(const Duration(seconds: 30));
    expect(async.pendingTimers, isEmpty, reason: 'nothing left armed');
  });
}

const _wide = [MebiusDelivery(kind: 'wide', path: '/d/wide/s')];

const _ladder = [
  MebiusDelivery(
    kind: 'wide',
    path: '/d/wide/s',
    renditions: [
      MebiusQuality(
        id: '540p',
        height: 540,
        bitrateKbps: 1500,
        path: '/d/wide/s/540p',
      ),
      MebiusQuality(
        id: '360p',
        height: 360,
        bitrateKbps: 800,
        path: '/d/wide/s/360p',
      ),
    ],
  ),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
      'Bunny: the player is replaced 60–90 s before each link expires, '
      'with no break in playback', () {
    _play(
      _wide,
      (url) => (_bunny('s'), 200),
      watch: const Duration(minutes: 20),
      expectations: (r, _) {
        final p = r.platform;
        // 1200 s / 225 s (60 s lead + 15 s jitter at random 0.5).
        expect(p.opened, 6);
        for (var id = 1; id < p.opened; id++) {
          final served = p.disposedAt[id]!.difference(p.openedAt[id]!);
          // Opened right after its link was minted; gone before it expires.
          expect(served, greaterThanOrEqualTo(const Duration(seconds: 210)));
          expect(served, lessThan(_ttl - const Duration(seconds: 59)));
        }
        expect(p.disposedAt.containsKey(p.opened), isFalse);
        expect(r.player.engine.videoController?.playerId, p.opened);
        // Never more than the serving player and the one warming up.
        expect(p.alive, 1);
        // One `buffering` → `playing` for the first open, nothing after it:
        // no stall, no recovery, no visible reconnect.
        expect(r.events, [
          MebiusPlayerEventType.buffering,
          MebiusPlayerEventType.playing,
        ]);
        // The warming player is silent; each one that takes over gets the
        // viewer's volume.
        for (var id = 2; id <= p.opened; id++) {
          // (1.0 is video_player's own default, applied by initialize()
          // before the player is started.)
          expect(p.volume[id], [1.0, 0, 0.8]);
        }
        // Every refresh asked the gateway again (current token), never Bunny
        // directly.
        expect(r.client.requested, hasLength(6));
        expect(
          r.client.requested.map((u) => u.host).toSet(),
          {'engine.example'},
        );
      },
    );
  });

  test('Bunny: the view is told when the player is replaced', () {
    _play(
      _wide,
      (url) => (_bunny('s'), 200),
      watch: const Duration(minutes: 4),
      expectations: (r, _) {
        expect(r.platform.opened, 2);
        // The open, then the refresh.
        expect(r.player.engine.controllerSwaps.value, 2);
      },
    );
  });

  // The tracker's baseline is where the OLD player settled; the new one opens
  // at its own distance from the edge. Kept, a swap read as drift (a jump)
  // or hid a real one.
  test('Bunny: a refresh starts the live-edge measurement over', () {
    _play(
      _wide,
      (url) => (_bunny('s'), 200),
      watch: const Duration(minutes: 4),
      during: {
        const Duration(seconds: 100): (r) {
          final edge = r.player.liveEdge;
          for (var i = 1; i <= 10; i++) {
            edge.tick(progress: 1 << 40 + i, ahead: const Duration(seconds: 8));
          }
          expect(edge.baseline, isNotNull);
        },
      },
      expectations: (r, _) {
        expect(r.platform.opened, 2);
        expect(r.player.liveEdge.baseline, isNull);
      },
    );
  });

  test('Bunny: a player that fails (a refused reload) refreshes at once, once',
      () {
    _play(
      _wide,
      (url) => (_bunny('s'), 200),
      watch: const Duration(seconds: 33),
      during: {
        const Duration(seconds: 30): (r) => r.platform.fail(1),
      },
      expectations: (r, _) {
        expect(r.platform.opened, 2, reason: 'one immediate refresh');
        expect(r.platform.disposedAt.containsKey(1), isTrue);
        expect(
          r.events,
          [
            MebiusPlayerEventType.buffering,
            MebiusPlayerEventType.playing,
          ],
          reason: 'replaced before the stall detector noticed',
        );
      },
    );
  });

  test(
      'Bunny: when the refresh after a failure is refused too, it is not '
      'retried in a loop; recovery takes over as before', () {
    var refuse = false;
    _play(
      _wide,
      (url) => (_bunny('s'), refuse ? 403 : 200),
      watch: const Duration(seconds: 34),
      during: {
        const Duration(seconds: 30): (r) {
          refuse = true;
          r.platform.fail(1);
        },
      },
      expectations: (r, async) {
        expect(
          r.client.requested,
          hasLength(2),
          reason: 'one refresh, no more',
        );
        expect(r.platform.opened, 1);
        expect(r.count(MebiusPlayerEventType.buffering), 1);
        // No progress from the failed player: the stall detector reopens
        // the route ~6 s after the failure, as for any dead route.
        async.elapse(const Duration(seconds: 10));
        expect(r.count(MebiusPlayerEventType.buffering), 2);
      },
    );
  });

  test(
      'Bunny: a refresh that fails while the link still works is retried '
      '15 s later', () {
    var refuse = false;
    _play(
      _wide,
      (url) => (_bunny('s'), refuse ? 503 : 200),
      watch: const Duration(seconds: 226),
      during: {
        const Duration(seconds: 1): (_) => refuse = true,
      },
      expectations: (r, async) {
        expect(r.client.requested, hasLength(2));
        refuse = false;
        async.elapse(const Duration(seconds: 15));
        expect(r.client.requested, hasLength(3));
        expect(r.platform.opened, 2);
        expect(r.events, [
          MebiusPlayerEventType.buffering,
          MebiusPlayerEventType.playing,
        ]);
      },
    );
  });

  group('Shortie (CDNetworks) is untouched', () {
    for (final (name, deliveries) in [
      (
        'wide + local',
        const [
          MebiusDelivery(kind: 'wide', path: '/d/wide/s'),
          MebiusDelivery(kind: 'local', path: '/live/s/index.m3u8'),
        ]
      ),
      ('laddered wide', _ladder),
    ]) {
      for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
        test('$name on ${platform.name}: one probe, one player, no timer', () {
          debugDefaultTargetPlatformOverride = platform;
          addTearDown(() => debugDefaultTargetPlatformOverride = null);
          _play(
            deliveries,
            (url) => (_cdnetworks('s.m3u8'), 200),
            watch: const Duration(minutes: 20),
            expectations: (r, _) {
              expect(r.platform.opened, 1);
              // The laddered master on iOS asks where one rung lands (one
              // request); nothing is ever armed from the answer.
              expect(
                r.client.requested,
                hasLength(
                  deliveries == _ladder && platform == TargetPlatform.iOS
                      ? 2
                      : 1,
                ),
              );
              // The open only: never a refresh.
              expect(r.player.engine.controllerSwaps.value, 1);
              expect(r.events, [
                MebiusPlayerEventType.buffering,
                MebiusPlayerEventType.playing,
              ]);
            },
          );
        });
      }
    }

    test('origin playlist (no redirect): untouched', () {
      _play(
        const [MebiusDelivery(kind: 'local', path: '/live/s/index.m3u8')],
        (url) => (url, 200),
        watch: const Duration(minutes: 20),
        expectations: (r, _) {
          expect(r.platform.opened, 1);
          expect(r.client.requested, hasLength(1));
        },
      );
    });
  });

  group('laddered master (gateway serves it, rungs 302 to Bunny)', () {
    (Uri, int) gateway(Uri url) => url.path == '/d/wide/s'
        ? (url, 200)
        : (_bunny('s_${url.pathSegments.last}'), 200);

    test(
        'Android: ExoPlayer reloads each rung through the gateway, so '
        'nothing is armed', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      _play(
        _ladder,
        gateway,
        watch: const Duration(minutes: 20),
        expectations: (r, _) {
          expect(r.platform.opened, 1);
          expect(r.client.requested, hasLength(1));
        },
      );
    });

    test(
        'iOS: AVPlayer keeps the redirected rung link, so the master is '
        'reopened before the rung link expires', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      _play(
        _ladder,
        gateway,
        watch: const Duration(minutes: 20),
        expectations: (r, _) {
          expect(r.platform.opened, 6);
          expect(r.events, [
            MebiusPlayerEventType.buffering,
            MebiusPlayerEventType.playing,
          ]);
          // Each refresh: the master again, and one rung to read the expiry.
          expect(
            r.client.requested.map((u) => u.path).toSet(),
            {'/d/wide/s', '/d/wide/s/540p'},
          );
        },
      );
    });
  });

  testWidgets('MebiusView shows the new player without the app rebuilding',
      (tester) async {
    final platform = _Platform();
    VideoPlayerPlatform.instance = platform;
    final player = MebiusPlayer.internal(
      signaling: GatewaySignaling(
        gateway: 'https://engine.example',
        token: 'tok',
        httpClient: RedirectingClient((_) => (_bunny('s'), 200)),
      ),
      mode: MebiusPlayerMode.scale,
      deliveries: _wide,
    );
    player.engine.random = () => 0.5;
    await tester.pumpWidget(MebiusView.player(player: player));
    unawaited(player.play('s'));
    await tester.pump(const Duration(seconds: 2));
    // The app's one rebuild, on `playing`. Nothing rebuilds the view after.
    await tester.pumpWidget(MebiusView.player(player: player));
    expect(find.text('player 1'), findsOneWidget);
    await tester.pump(const Duration(seconds: 225));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(platform.opened, 2);
    expect(find.text('player 2'), findsOneWidget);
    expect(find.text('player 1'), findsNothing);
    await player.dispose();
    await tester.pump(const Duration(seconds: 30));
  });
}
