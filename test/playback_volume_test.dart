// Playback gain on the real-time route: set before or after the audio track
// arrives, kept across reopens, clamped to libwebrtc's 0..10.

// flutter_webrtc declares onTrack as an untyped `Function?`.
// ignore_for_file: inference_failure_on_function_return_type

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mebius/mebius.dart';
import 'package:mebius/src/internal/gateway_signaling.dart';
import 'package:mebius/src/internal/playback_engine.dart';

class _Track extends Fake implements MediaStreamTrack {
  _Track(this.kind, this.id);

  @override
  final String kind;

  @override
  final String id;

  @override
  bool enabled = true;
}

class _Stream extends Fake implements MediaStream {
  _Stream(this.tracks);

  final List<MediaStreamTrack> tracks;

  @override
  List<MediaStreamTrack> getAudioTracks() =>
      tracks.where((t) => t.kind == 'audio').toList();
}

/// A real-time peer connection whose tracks arrive during negotiation and
/// whose answer never lands, so the route stays open for the test.
class _Pc extends Fake implements RTCPeerConnection {
  _Pc(this.stream);

  final _Stream stream;

  @override
  Function(RTCTrackEvent event)? onTrack;

  @override
  Future<RTCRtpTransceiver> addTransceiver({
    MediaStreamTrack? track,
    RTCRtpMediaType? kind,
    RTCRtpTransceiverInit? init,
  }) async {
    final want =
        kind == RTCRtpMediaType.RTCRtpMediaTypeAudio ? 'audio' : 'video';
    for (final t in stream.tracks.where((t) => t.kind == want)) {
      onTrack?.call(RTCTrackEvent(streams: [stream], track: t));
    }
    return _Transceiver();
  }

  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async =>
      RTCSessionDescription('v=0', 'offer');

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) =>
      Completer<void>().future;

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}
}

class _Transceiver extends Fake implements RTCRtpTransceiver {}

void main() {
  late List<(double, String)> applied;
  late PlaybackEngine engine;
  late _Track audio;
  late _Track video;

  PlaybackEngine build(_Pc Function() pc) => PlaybackEngine(
        signaling: GatewaySignaling(
          gateway: 'https://gw.example',
          token: 't',
          httpClient: MockClient(
            (_) async => http.Response('v=0', 201, headers: {'location': '/r'}),
          ),
        ),
        pipeline: PlaybackPipeline.lowLatency,
        openPeerConnection: (_) async => pc(),
      )..setTrackVolume = (v, t) async => applied.add((v, t.id!));

  // Starts the route and lets negotiation run up to the hanging answer.
  Future<void> open() async {
    unawaited(engine.start('s').catchError((_) {}));
    await pumpEventQueue();
  }

  setUp(() {
    applied = [];
    audio = _Track('audio', 'a1');
    video = _Track('video', 'v1');
    engine = build(() => _Pc(_Stream([video, audio])));
  });

  test('a gain set before the track arrives is applied to it, audio only',
      () async {
    await engine.setVolume(2);
    await open();
    expect(applied, [(2.0, 'a1')]);
    expect(audio.enabled, isTrue);
    await engine.stop();
  });

  test('unity by default', () async {
    await open();
    expect(applied, [(1.0, 'a1')]);
    await engine.stop();
  });

  test('a gain set while playing reaches the current track; 0 mutes', () async {
    await open();
    applied.clear();
    await engine.setVolume(3);
    await engine.setVolume(0);
    expect(applied, [(3.0, 'a1'), (0.0, 'a1')]);
    expect(audio.enabled, isFalse);
    await engine.setVolume(1);
    expect(audio.enabled, isTrue);
    await engine.stop();
  });

  test('clamped to 0..maxVolume', () async {
    await open();
    applied.clear();
    await engine.setVolume(25);
    await engine.setVolume(-1);
    expect(applied, [(10.0, 'a1'), (0.0, 'a1')]);
    expect(MebiusPlayer.maxVolume, 10);
    await engine.stop();
  });

  test('a reopened route gets the gain again on its new track', () async {
    var n = 0;
    engine = build(() => _Pc(_Stream([_Track('audio', 'a${++n}')])))
      ..setTrackVolume = (v, t) async => applied.add((v, t.id!));
    await engine.setVolume(2);
    await open();
    await engine.stop();
    await open();
    expect(applied, [(2.0, 'a1'), (2.0, 'a2')]);
    await engine.stop();
  });

  test('a native failure does not break playback or the next track', () async {
    engine.setTrackVolume = (_, __) async => throw StateError('gone');
    await open();
    await expectLater(engine.setVolume(2), completes);
    await engine.stop();
  });
}
