import 'package:flutter_test/flutter_test.dart';
import 'package:mebius/src/internal/broadcast_engine.dart';

import 'support/webrtc_fakes.dart';

// Trimmed libwebrtc offers: audio m-section first, then video.
String offer(List<String> audio) => [
      'v=0',
      'o=- 4611731400430051336 2 IN IP4 127.0.0.1',
      's=-',
      't=0 0',
      'a=group:BUNDLE 0 1',
      'm=audio 9 UDP/TLS/RTP/SAVPF 111 63 9 0 8 13 110 126',
      'c=IN IP4 0.0.0.0',
      'a=mid:0',
      'a=sendonly',
      ...audio,
      'a=rtpmap:63 red/48000/2',
      'a=fmtp:63 111/111',
      'a=rtpmap:9 G722/8000',
      'a=rtpmap:126 telephone-event/8000',
      'm=video 9 UDP/TLS/RTP/SAVPF 96 97',
      'a=mid:1',
      'a=rtpmap:96 H264/90000',
      'a=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f',
      'a=rtpmap:97 rtx/90000',
      'a=fmtp:97 apt=96',
      '',
    ].join('\r\n');

// What every Opus fmtp line ends with after munging.
const forced = 'useinbandfec=1;maxaveragebitrate=128000;stereo=1;sprop-stereo=1';

void main() {
  test('forced params are FEC, 128 kbps and stereo', () {
    expect(opusMaxAverageBitrate, 128000);
    expect(opusPublishParams, {
      'useinbandfec': '1',
      'maxaveragebitrate': '128000',
      'stereo': '1',
      'sprop-stereo': '1',
    });
  });

  group('opusPublish', () {
    test('sets FEC, bitrate and stereo and keeps the other opus params', () {
      final out = opusPublish(
        offer([
          'a=rtpmap:111 opus/48000/2',
          'a=rtcp-fb:111 transport-cc',
          'a=fmtp:111 minptime=10;useinbandfec=0;stereo=0;maxaveragebitrate=32000',
        ]),
      );
      expect(out, contains('a=fmtp:111 minptime=10;$forced\r\n'));
      expect(out, isNot(contains('useinbandfec=0')));
      expect(out, isNot(contains('stereo=0')));
      expect(out, isNot(contains('32000')));
    });

    test('drops usedtx', () {
      final out = opusPublish(
        offer([
          'a=rtpmap:111 opus/48000/2',
          'a=fmtp:111 minptime=10;usedtx=1;useinbandfec=1',
        ]),
      );
      expect(out, contains('a=fmtp:111 minptime=10;$forced\r\n'));
      expect(out, isNot(contains('usedtx')));
    });

    test('adds an fmtp line after the rtpmap when opus has none', () {
      final out = opusPublish(offer(['a=rtpmap:111 opus/48000/2']));
      expect(
        out,
        contains('a=rtpmap:111 opus/48000/2\r\na=fmtp:111 $forced\r\n'),
      );
    });

    test('is idempotent and leaves every other line alone', () {
      final input = offer([
        'a=rtpmap:111 opus/48000/2',
        'a=fmtp:111 minptime=10;$forced',
      ]);
      expect(opusPublish(input), input);
      expect(opusPublish(opusPublish(input)), input);
      // RED keeps its own fmtp.
      expect(opusPublish(input), contains('a=fmtp:63 111/111\r\n'));
    });

    test('LF-only SDP keeps LF', () {
      const sdp = 'v=0\nm=audio 9 UDP/TLS/RTP/SAVPF 111\n'
          'a=rtpmap:111 opus/48000/2\na=fmtp:111 minptime=10\n';
      expect(
        opusPublish(sdp),
        'v=0\nm=audio 9 UDP/TLS/RTP/SAVPF 111\n'
        'a=rtpmap:111 opus/48000/2\na=fmtp:111 minptime=10;$forced\n',
      );
    });

    test('SDP without opus is unchanged', () {
      const sdp =
          'v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 H264/90000\r\n';
      expect(opusPublish(sdp), sdp);
      expect(opusPublish(''), '');
    });
  });

  test('start() munges the offer, the POSTed offer and the answer', () async {
    const sdp = 'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n'
        'a=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10;usedtx=1\r\n';
    final pc = FakePeerConnection(offerSdp: sdp);
    final gw = RecordingSignaling(answerSdp: sdp);
    final engine = BroadcastEngine(
      signaling: gw.signaling,
      video: false,
      audio: false,
      source: () async => FakeStream([FakeTrack()]),
      openPeerConnection: (_) async => pc,
    );

    await engine.start('s');

    const fmtp = 'a=fmtp:111 minptime=10;$forced';
    expect(pc.local?.sdp, contains(fmtp));
    expect(gw.offers.single, contains(fmtp));
    expect(pc.remote?.sdp, contains(fmtp));
  });
}
