// INTERNAL — not part of the public Mebius surface.
//
// Bridges the public broadcaster to native WebRTC via flutter_webrtc and
// publishes the local media using the WHIP exchange against the gateway.

// Internal implementation detail; not part of the documented public surface.
// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mebius/src/internal/gateway_signaling.dart';
import 'package:mebius/src/mebius_error.dart';

/// Ceiling on what a publisher's video encoder may send, in kbps.
///
/// 2500 matches what the studio's OBS encoder is configured to send, so a
/// broadcast costs the same whichever path it came from — a host on a phone and a
/// host in the studio bill identically.
///
/// It is a ceiling, not a target: WebRTC still spends less on still scenes. What
/// it removes is the open end, where a capable device answered high-motion content
/// with whatever it could encode.
///
/// Every Mebius SDK carries this same number. Changing it in one place without the
/// others makes the cost of a broadcast depend on which phone made it.
const int kDefaultMaxBitrateKbps = 2500;

/// Opens a peer connection; flutter_webrtc's unless a test supplies one.
typedef OpenPeerConnection = Future<RTCPeerConnection> Function(
  Map<String, dynamic> configuration,
);

/// The peer connection configuration both engines open with. [iceServers] is
/// RTCIceServer-shaped (`urls`, `username`, `credential`); empty keeps the
/// host/srflx-only behaviour every release before it had.
Map<String, dynamic> peerConfiguration(List<Map<String, dynamic>> iceServers) =>
    {'iceServers': iceServers, 'sdpSemantics': 'unified-plan'};

/// Reduces a flutter_webrtc `RTCPeerConnectionState`/`RTCIceConnectionState`
/// enum name to the short lower-case token the SDK reports (`failed`,
/// `disconnected`, `connected`, `completed`, `connecting`, `checking`,
/// `closed`, `new`).
///
/// Collapsing both enums to one vocabulary lets a single handler decide failure
/// regardless of which transport reported it. Order matters: `disconnected`
/// contains `connected` as a substring, so it is tested first.
String normalizeConnectionState(String enumName) {
  final n = enumName.toLowerCase();
  if (n.contains('completed')) return 'completed';
  if (n.contains('failed')) return 'failed';
  if (n.contains('closed')) return 'closed';
  if (n.contains('disconnected')) return 'disconnected';
  if (n.contains('connecting')) return 'connecting';
  if (n.contains('connected')) return 'connected';
  if (n.contains('checking')) return 'checking';
  return 'new';
}

/// Drives camera/mic capture and the WHIP publish session.
class BroadcastEngine {
  BroadcastEngine({
    required this.signaling,
    required this.video,
    required this.audio,
    this.maxBitrateKbps = kDefaultMaxBitrateKbps,
    this.source,
    this.iceServers = const <Map<String, dynamic>>[],
    this.disposeSourceOnStop = true,
    this.openPeerConnection = createPeerConnection,
    this.muteMicrophone = admMuteMicrophone,
  });

  /// Mutes the microphone at the audio device module (process-wide). Injected
  /// for tests; see [setMicEnabled] for why the mute is not a track toggle.
  final Future<void> Function({required bool muted}) muteMicrophone;

  final GatewaySignaling signaling;
  final bool video;
  final bool audio;

  /// Ceiling on what the encoder may send, in kbps. Zero or null lifts it and
  /// leaves the choice to WebRTC.
  final int? maxBitrateKbps;

  /// Supplies the media to publish instead of the camera/microphone, e.g. a
  /// screen capture. See [disposeSourceOnStop] for whether [stop] disposes it.
  final Future<MediaStream> Function()? source;

  /// ICE servers (TURN/STUN) for the publish connection.
  final List<Map<String, dynamic>> iceServers;

  /// Whether [stop] stops the tracks of and disposes a stream from [source].
  ///
  /// True (the default) keeps the long-standing behaviour: the engine owns the
  /// media and tears it down on stop, whether it came from the camera or a
  /// caller [source]. False applies only to a caller [source] — the engine
  /// still closes the peer connection and releases the gateway resource, but
  /// leaves the stream alive for the app to reuse or dispose itself. A
  /// camera/microphone stream the engine opened is always disposed.
  final bool disposeSourceOnStop;

  final OpenPeerConnection openPeerConnection;

  /// Called with the normalised connection state each time the peer
  /// connection or its ICE transport changes state. Set by the owning
  /// broadcaster; never invoked before [start].
  void Function(String state)? onConnectionState;

  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  bool _micEnabled = true;
  String? _resourceUrl;
  bool _usingFrontCamera = true;

  /// The renderer-facing local stream, available after [start].
  MediaStream? get localStream => _localStream;

  bool get isRunning => _pc != null;

  /// Captures local media and publishes [streamId] to the gateway.
  Future<void> start(String streamId) async {
    if (_pc != null) {
      return;
    }
    try {
      final source = this.source;
      _localStream = source != null
          ? await source()
          : await navigator.mediaDevices.getUserMedia({
        'audio': audio,
        'video': video
            ? {
                'facingMode': 'user',
                // Minimums AND maximums. With only the minimums these were, a
                // capable phone was free to hand back 1080p60 — which is a
                // licence to spend, not a floor to meet, and it is delivery
                // bandwidth that pays for it. 720p30 matches what the Android
                // and iOS SDKs capture, so the same broadcast costs the same
                // whichever device it came from.
                'mandatory': {
                  'minWidth': '640',
                  'minHeight': '360',
                  'minFrameRate': '24',
                  'maxWidth': '1280',
                  'maxHeight': '720',
                  'maxFrameRate': '30',
                },
              }
            : false,
      });
    } catch (e) {
      throw MebiusError(
        MebiusErrorCode.permissionDenied,
        source != null
            ? 'The media source could not be opened.'
            : 'Camera and/or microphone access was denied.',
        cause: e,
      );
    }

    // Media is captured; from here any failure must release it (and the camera)
    // rather than leave a half-open broadcast behind. stop() does exactly that,
    // honouring disposeSourceOnStop, and DELETEs the resource if publish got
    // that far.
    try {
      // A mute set before start (or kept across a restart) is in place
      // before the first packet.
      if (!_micEnabled) {
        await _applyMic();
      }
      final pc = await openPeerConnection(peerConfiguration(iceServers));
      _pc = pc;

      // Surface connection health. Both the peer-connection and the ICE
      // transport report `failed`/`disconnected`; the owning broadcaster
      // decides what counts as a failure. No reconnection happens here.
      pc
        ..onConnectionState =
            ((s) => onConnectionState?.call(normalizeConnectionState(s.name)))
        ..onIceConnectionState =
            ((s) => onConnectionState?.call(normalizeConnectionState(s.name)));

      for (final track in _localStream!.getTracks()) {
        await pc.addTrack(track, _localStream!);
      }

      await preferH264(pc);
      await _applyBitrateCap(pc);

      final created = await pc.createOffer();
      final offer = RTCSessionDescription(
        opusPublish(created.sdp ?? ''),
        created.type,
      );
      await pc.setLocalDescription(offer);

      final result = await signaling.publishOffer(streamId, offer.sdp ?? '');
      _resourceUrl = result.resourceUrl;
      // The answer too: libwebrtc configures the Opus ENCODER from the remote
      // description's fmtp, so FEC, bitrate and stereo only take effect if the
      // answer asks for them.
      await pc.setRemoteDescription(
        RTCSessionDescription(opusPublish(result.answerSdp), 'answer'),
      );
    } on Object {
      await stop();
      rethrow;
    }
  }

  /// Caps what the video encoder may send.
  ///
  /// Capture constraints alone do not do this. They bound the SOURCE — how many
  /// pixels arrive per second — while the encoder still chooses how many bits to
  /// spend describing them, and high-motion content (sport, above all) makes it
  /// spend near the top of its range. The only place the ceiling is real is the
  /// sender's own encoding parameters.
  ///
  /// Why it matters beyond the device: there is no transcoding anywhere in the
  /// path, so every viewer is delivered at exactly the bitrate published here.
  /// One publisher's setting is multiplied by the size of its audience.
  ///
  /// Best-effort by design. A platform that does not implement setParameters
  /// leaves the stream uncapped rather than failing to go live — an unbudgeted
  /// broadcast beats no broadcast, and the caller learns from the stats either
  /// way.
  ///
  /// It also keeps the frame rate: WebRTC's default ("balanced") answered the
  /// low start-up bandwidth estimate (~300 kbps) by cutting the SOURCE to
  /// 10 fps for the first ~20 s of every live, and the host's own preview — fed
  /// by the same source — stuttered with it. Maintain-framerate lowers only the
  /// resolution while bandwidth ramps up.
  Future<void> _applyBitrateCap(RTCPeerConnection pc) async {
    final kbps = maxBitrateKbps;
    final cap = kbps != null && kbps > 0;
    try {
      final senders = await pc.getSenders();
      for (final sender in senders) {
        if (sender.track?.kind != 'video') {
          continue;
        }
        final params = sender.parameters
          ..degradationPreference = RTCDegradationPreference.MAINTAIN_FRAMERATE;
        if (cap) {
          final encodings = params.encodings;
          if (encodings == null || encodings.isEmpty) {
            params.encodings = [RTCRtpEncoding(maxBitrate: kbps * 1000)];
          } else {
            for (final e in encodings) {
              e.maxBitrate = kbps * 1000;
            }
          }
        }
        await sender.setParameters(params);
      }
    } on Object catch (_) {
      // See the note above: an uncapped publish is worse than a capped one, and
      // better than a failed one.
    }
  }

  /// Stops publishing and releases capture resources.
  ///
  /// Every step is best-effort and independent: a throw from closing the peer
  /// connection or stopping a track must not strand the others or skip the
  /// gateway DELETE. Leaving the camera on, or the server session live, is
  /// worse than any error this could surface, so none is surfaced. Ownership is
  /// taken synchronously up front, so a second or concurrent `stop()` is a
  /// no-op rather than a double close.
  Future<void> stop() async {
    // Capture and connection first, the goodbye to the gateway last: on a
    // dead network the DELETE is the step that can stall, and the camera (or
    // screen) must be off by then regardless.
    final resource = _resourceUrl;
    _resourceUrl = null;
    final pc = _pc;
    _pc = null;
    final stream = _localStream;
    _localStream = null;

    // Detach the state handlers first: a peer connection closing below still
    // fires `closed` (and can fire a last `disconnected`/`failed`), and those
    // must not reach the broadcaster after it has stopped.
    pc
      ?..onConnectionState = null
      ..onIceConnectionState = null;
    try {
      await pc?.close();
    } on Object catch (_) {}
    try {
      await pc?.dispose();
    } on Object catch (_) {}

    // A camera/mic stream the engine opened is always torn down. A caller
    // `source` is only torn down when `disposeSourceOnStop` is true (the
    // default) — otherwise the app keeps ownership of its own stream.
    if (stream != null && (source == null || disposeSourceOnStop)) {
      for (final track in stream.getTracks()) {
        try {
          await track.stop();
        } on Object catch (_) {}
      }
      try {
        await stream.dispose();
      } on Object catch (_) {}
    }

    // The ADM mute is process-wide: leave the microphone usable for whatever
    // comes next. [_micEnabled] is kept, so a restart publishes muted again.
    if (!_micEnabled) {
      try {
        await muteMicrophone(muted: false);
      } on Object catch (_) {}
    }

    // Last, and unconditional: the gateway reaps an abandoned session on its
    // own, but a clean DELETE frees it now. Already best-effort and bounded by
    // kDeleteTimeout inside the signaling client.
    if (resource != null) {
      await signaling.deleteResource(resource);
    }
  }

  /// Flips between the front- and rear-facing cameras.
  Future<void> switchCamera() async {
    final stream = _localStream;
    if (stream == null) {
      return;
    }
    final videoTracks = stream.getVideoTracks();
    if (videoTracks.isEmpty) {
      return;
    }
    await Helper.switchCamera(videoTracks.first);
    _usingFrontCamera = !_usingFrontCamera;
  }

  /// Mutes or unmutes the outgoing microphone. Works before [start] too.
  ///
  /// Muted at the audio device module, never `track.enabled = false`: a
  /// disabled audio track makes libwebrtc stop recording (`MuteStream: ADM:1`
  /// → `StopRecording` on Android), so the publish carries no audio packets at
  /// all. The CDN relay then writes a video-only FLV under an audio header and
  /// web viewers' MSE buffers (audio ∩ video) stall until unmute. An ADM mute
  /// keeps recording and feeds zeros, so a silent audio track keeps flowing.
  void setMicEnabled({required bool enabled}) {
    _micEnabled = enabled;
    unawaited(_applyMic());
  }

  /// Falls back to the track toggle only where the ADM mute is unavailable.
  Future<void> _applyMic() async {
    final enabled = _micEnabled;
    try {
      await muteMicrophone(muted: !enabled);
    } on Object catch (_) {
      for (final track in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
        track.enabled = enabled;
      }
    }
  }

  /// Enables or disables the outgoing camera track.
  void setCameraEnabled({required bool enabled}) {
    for (final track in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
  }

  /// Collects a lightweight stats snapshot from the active session.
  Future<Map<String, num>> readStats() async {
    final pc = _pc;
    if (pc == null) {
      return const {};
    }
    var bitrate = 0.0;
    var fps = 0.0;
    var packets = 0;
    final reports = await pc.getStats();
    for (final r in reports) {
      if (r.type == 'outbound-rtp') {
        final values = r.values;
        fps = (values['framesPerSecond'] as num?)?.toDouble() ?? fps;
        packets = (values['packetsSent'] as num?)?.toInt() ?? packets;
        final bytes = (values['bytesSent'] as num?)?.toDouble() ?? 0;
        bitrate = bytes * 8 / 1000;
      }
    }
    return {'bitrate': bitrate, 'fps': fps, 'packets': packets};
  }
}

/// Offers H264 ahead of VP8 for the outgoing video track.
///
/// libwebrtc negotiates VP8 by default, and VP8 is a dead end for every viewer
/// who is not on the real-time route: the gateway's segment-based deliveries
/// cannot carry it, so they drop the video track and the broadcast arrives as
/// audio only. The device shows a healthy preview and bitrate throughout, which
/// is what makes this worth doing here rather than diagnosing it per report.
///
/// VP8 stays in the list as the fallback — a device with no H264 encoder must
/// still be able to broadcast.
///
/// Best-effort: any failure leaves negotiation exactly as it was before.
Future<void> preferH264(RTCPeerConnection pc) async {
  try {
    final transceivers = await pc.getTransceivers();
    for (final t in transceivers) {
      if (t.sender.track?.kind != 'video') continue;
      await t.setCodecPreferences(h264FirstCodecs);
    }
  } on Object catch (_) {
    // Older plugin versions and platforms without the method call: the
    // broadcast still goes out, just with the previous codec order.
  }
}

/// Codec preference list applied to the publishing video transceiver.
final List<RTCRtpCodecCapability> h264FirstCodecs = <RTCRtpCodecCapability>[
  RTCRtpCodecCapability(mimeType: 'video/H264', clockRate: 90000),
  RTCRtpCodecCapability(mimeType: 'video/VP8', clockRate: 90000),
];

/// Target average bitrate of the published Opus stream, in bits/s.
///
/// libwebrtc's default (~32 kbps mono) is voice-grade: music the host plays
/// came out crackly and pumping. 128 kbps stereo is transparent for music.
/// Tune after a device test; Opus accepts 6000-510000.
const int opusMaxAverageBitrate = 128000;

/// Opus fmtp parameters forced on the published stream, in this order.
///
/// - `useinbandfec=1`: the media server sends no retransmissions, so every
///   lost Opus packet was a crackle for the opponent and the viewers. With
///   FEC each packet carries a low-bitrate copy of the previous one, and the
///   receiver rebuilds a single lost packet from the next.
/// - `maxaveragebitrate`: see [opusMaxAverageBitrate].
/// - `stereo=1`, `sprop-stereo=1`: encode and declare two channels, so music
///   is not folded to mono.
const Map<String, String> opusPublishParams = <String, String>{
  'useinbandfec': '1',
  'maxaveragebitrate': '$opusMaxAverageBitrate',
  'stereo': '1',
  'sprop-stereo': '1',
};

/// Sets [opusPublishParams] on every Opus payload type in [sdp] and drops
/// DTX (`usedtx`): DTX stops sending on silence, which starves the CDN's AAC
/// transcode.
///
/// Applied to the publish offer and to the gateway's answer: libwebrtc
/// configures the Opus ENCODER (FEC, bitrate, channels) from the remote
/// description's fmtp. Every other fmtp parameter is kept; a forced one
/// already present is replaced. An Opus payload type with no fmtp line gets
/// one, right after its rtpmap. SDP without Opus is returned unchanged.
String opusPublish(String sdp) {
  final eol = sdp.contains('\r\n') ? '\r\n' : '\n';
  final lines = sdp.split(eol);
  final opus = RegExp(r'^a=rtpmap:(\d+) opus/', caseSensitive: false);
  final pts = lines
      .map((l) => opus.firstMatch(l)?.group(1))
      .whereType<String>()
      .toSet();
  final forced = [
    for (final e in opusPublishParams.entries) '${e.key}=${e.value}',
  ];
  final out = <String>[];
  for (final line in lines) {
    final fmtp = RegExp(r'^a=fmtp:(\d+) (.*)$').firstMatch(line);
    if (fmtp != null && pts.contains(fmtp.group(1))) {
      final params = fmtp.group(2)!.split(';').where((p) {
        final key = p.split('=').first.trim().toLowerCase();
        return p.trim().isNotEmpty &&
            key != 'usedtx' &&
            !opusPublishParams.containsKey(key);
      });
      out.add('a=fmtp:${fmtp.group(1)} ${[...params, ...forced].join(';')}');
      pts.remove(fmtp.group(1));
      continue;
    }
    out.add(line);
  }
  // Opus payload types that had no fmtp line: add one after the rtpmap.
  for (final pt in pts) {
    final i = out.indexWhere((l) => l.startsWith('a=rtpmap:$pt '));
    out.insert(i + 1, 'a=fmtp:$pt ${forced.join(';')}');
  }
  return out.join(eol);
}

/// The default [BroadcastEngine.muteMicrophone]: mute at the audio device
/// module. iOS uses `inputMixer`, which keeps the audio engine running (so
/// silence keeps flowing) and plays no mute sound; a no-op elsewhere.
Future<void> admMuteMicrophone({required bool muted}) async {
  await Helper.setMicrophoneMuteMode(MicrophoneMuteMode.inputMixer);
  await Helper.setMicrophoneMuted(muted);
}
