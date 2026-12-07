import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mebius/mebius.dart';
import 'package:mebius/src/internal/gateway_signaling.dart';
import 'package:mebius/src/internal/playback_engine.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'support/redirecting_client.dart';

/// Platform players whose picture moves from the moment they open.
class _Platform extends VideoPlayerPlatform {
  final Map<int, DateTime> openedAt = {};
  final Map<int, StreamController<VideoEvent>> _events = {};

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
  Future<Duration> getPosition(int playerId) async =>
      clock.now().difference(openedAt[playerId]!) +
      const Duration(milliseconds: 1);

  @override
  Future<void> dispose(int playerId) async {}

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

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      Text('player ${options.playerId}', textDirection: TextDirection.ltr);
}

void main() {
  // The real-time route was refused (seat taken at the handshake, WHEP
  // refused, no frames): the player is served by the CDN route instead. The
  // view used to pick its renderer from the player's MODE and showed a WebRTC
  // surface with no stream: a black picture with sound.
  testWidgets('a real-time player that fell back to the CDN shows the CDN',
      (tester) async {
    VideoPlayerPlatform.instance = _Platform();
    final signaling = GatewaySignaling(
      gateway: 'https://engine.example',
      token: 'tok',
      httpClient: RedirectingClient((url) => (url, 200)),
    );
    final player = MebiusPlayer.internal(
      signaling: signaling,
      mode: MebiusPlayerMode.lowLatency,
      engine: PlaybackEngine(
        signaling: signaling,
        pipeline: PlaybackPipeline.lowLatency,
        openPeerConnection: (_) async => throw const MebiusError(
          MebiusErrorCode.connectionFailed,
          'No real-time seat.',
        ),
      )..deliveries = const [MebiusDelivery(kind: 'wide', path: '/d/wide/s')],
    );
    await tester.pumpWidget(MebiusView.player(player: player));
    unawaited(player.play('s'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    expect(player.engine.videoController, isNotNull);
    expect(find.byType(RTCVideoView), findsNothing);
    expect(find.text('player 1'), findsOneWidget);

    await player.dispose();
    await tester.pump(const Duration(seconds: 30));
  });
  // A renderer that failed to initialize left the view waiting for it for
  // good: no picture, and no second attempt.
  /// Mocks the WebRTC plugin: `createVideoRenderer` fails while [fails]
  /// says so. Returns the number of attempts so far.
  int Function() mockRenderers(bool Function(int attempt) fails) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var creates = 0;
    messenger
      ..setMockMethodCallHandler(
        const MethodChannel('FlutterWebRTC.Method'),
        (call) async {
          if (call.method == 'createVideoRenderer') {
            creates += 1;
            if (fails(creates)) {
              throw PlatformException(code: 'busy');
            }
            return {'textureId': 7};
          }
          return null;
        },
      )
      ..setMockMethodCallHandler(
        const MethodChannel('FlutterWebRTC/Texture7'),
        (_) async => null,
      );
    addTearDown(() {
      messenger
        ..setMockMethodCallHandler(
          const MethodChannel('FlutterWebRTC.Method'),
          null,
        )
        ..setMockMethodCallHandler(
          const MethodChannel('FlutterWebRTC/Texture7'),
          null,
        );
    });
    return () => creates;
  }

  MebiusBroadcaster broadcaster() => MebiusBroadcaster.internal(
        signaling: GatewaySignaling(
          gateway: 'https://engine.example',
          token: 'tok',
          httpClient: RedirectingClient((url) => (url, 200)),
        ),
        video: true,
        audio: false,
      );

  // A renderer that failed to initialize left the view waiting for it: no
  // picture until something else rebuilt it.
  testWidgets('a renderer that fails to initialize is tried again shortly',
      (tester) async {
    final creates = mockRenderers((attempt) => attempt == 1);
    await tester.pumpWidget(MebiusView(broadcaster: broadcaster()));
    await tester.pump();
    expect(creates(), 1);
    expect(find.byType(RTCVideoView), findsNothing);

    // No rebuild: the view tries again on its own.
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(creates(), 2);
    expect(find.byType(RTCVideoView), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a renderer that keeps failing is tried a few times, then waits',
      (tester) async {
    final creates = mockRenderers((_) => true);
    final b = broadcaster();
    await tester.pumpWidget(MebiusView(broadcaster: b));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(creates(), 4, reason: 'the first attempt and three retries');
    // A rebuild still tries again.
    await tester.pumpWidget(MebiusView(broadcaster: b, mirror: false));
    await tester.pump();
    expect(creates(), 5);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
