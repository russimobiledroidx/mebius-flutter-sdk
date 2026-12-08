import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mebius/src/mebius_broadcaster.dart';
import 'package:mebius/src/mebius_player.dart';
import 'package:video_player/video_player.dart';

/// Renders the video surface for a Mebius broadcaster preview or player.
///
/// Provide exactly one of [broadcaster] or [player]. When [broadcaster] is
/// given, the widget shows the local camera preview. When [player] is given,
/// the widget shows the incoming stream.
///
/// ```dart
/// // Broadcaster preview:
/// MebiusView(broadcaster: broadcaster)
///
/// // Player surface:
/// MebiusView(player: player)
/// ```
class MebiusView extends StatefulWidget {
  /// Creates a Mebius video surface bound to a [broadcaster] preview.
  const MebiusView({
    required MebiusBroadcaster this.broadcaster,
    this.fit = BoxFit.contain,
    this.mirror = false,
    super.key,
  }) : player = null;

  /// Creates a Mebius video surface bound to a [player].
  const MebiusView.player({
    required MebiusPlayer this.player,
    this.fit = BoxFit.contain,
    super.key,
  })  : broadcaster = null,
        mirror = false;

  /// The broadcaster whose local preview should be rendered, if any.
  final MebiusBroadcaster? broadcaster;

  /// The player whose stream should be rendered, if any.
  final MebiusPlayer? player;

  /// How the video should be inscribed into the widget's bounds.
  final BoxFit fit;

  /// Whether to mirror the video horizontally. Off by default: the preview
  /// shows the same true image viewers get; pass true for a selfie-style view.
  final bool mirror;

  @override
  State<MebiusView> createState() => _MebiusViewState();
}

/// Wait before trying a renderer that failed to initialize again.
const Duration _kRendererRetry = Duration(seconds: 1);

/// Retries after a failed renderer initialize, before waiting for the next
/// source change or rebuild instead.
const int _kRendererRetries = 3;

class _MebiusViewState extends State<MebiusView> {
  RTCVideoRenderer? _renderer;
  bool _rendererPending = false;
  Timer? _rendererRetry;
  int _rendererFailures = 0;

  /// The player's engine announces when the picture's source changed (a
  /// route opened, a short-lived CDN link refreshed); the view follows on its
  /// own.
  Listenable? _swaps;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  @override
  void didUpdateWidget(MebiusView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.broadcaster != widget.broadcaster ||
        oldWidget.player != widget.player) {
      _detach();
      _attach();
    } else {
      _refreshSources();
    }
  }

  void _attach() {
    _swaps = widget.player?.engine.controllerSwaps
      ?..addListener(_refreshSources);
    _refreshSources();
  }

  /// The WebRTC stream to show: the broadcaster's preview, or the player's
  /// real-time stream while no platform player is serving it.
  ///
  /// Decided by the route that is serving, never by the player's mode: a
  /// real-time player falls back to the CDN on its own (no seat at the
  /// handshake, WHEP refused, no frames), and a WebRTC surface then had no
  /// stream: a black picture with sound (0.8.6 and earlier).
  MediaStream? get _stream {
    final broadcaster = widget.broadcaster;
    if (broadcaster != null) {
      return broadcaster.engine.localStream;
    }
    final engine = widget.player?.engine;
    return engine?.videoController == null ? engine?.remoteStream : null;
  }

  bool get _wantsRenderer => widget.broadcaster != null || _stream != null;

  void _refreshSources() {
    if (_wantsRenderer && _renderer == null) {
      unawaited(_createRenderer());
    }
    _renderer?.srcObject = _stream;
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _createRenderer() async {
    if (_rendererPending) {
      return;
    }
    _rendererPending = true;
    final swaps = _swaps;
    final renderer = RTCVideoRenderer();
    try {
      await renderer.initialize();
    } on Object catch (_) {
      // No texture this time. Tried again shortly, a few times, then on the
      // next source change or rebuild.
      _rendererPending = false;
      unawaited(renderer.dispose().catchError((Object _) {}));
      if (mounted &&
          _swaps == swaps &&
          ++_rendererFailures <= _kRendererRetries) {
        _rendererRetry?.cancel();
        _rendererRetry = Timer(_kRendererRetry, () {
          if (mounted) {
            _refreshSources();
          }
        });
      }
      return;
    }
    _rendererPending = false;
    _rendererFailures = 0;
    // Detached or rebound meanwhile: not this binding's renderer any more.
    if (!mounted || _renderer != null || _swaps != swaps) {
      await renderer.dispose();
      return;
    }
    _renderer = renderer;
    _refreshSources();
  }

  void _detach() {
    _rendererRetry?.cancel();
    _rendererRetry = null;
    _rendererFailures = 0;
    _swaps?.removeListener(_refreshSources);
    _swaps = null;
    _renderer?.srcObject = null;
    final renderer = _renderer;
    if (renderer != null) {
      unawaited(renderer.dispose());
    }
    _renderer = null;
  }

  @override
  void dispose() {
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Read at build time, never cached: recovery and refresh replace it, and
    // the engine owns (and disposes) it.
    final controller = widget.player?.engine.videoController;
    if (controller != null) {
      if (!controller.value.isInitialized) {
        return const ColoredBox(color: Color(0xFF000000));
      }
      return FittedBox(
        fit: widget.fit,
        child: SizedBox(
          width: controller.value.size.width,
          height: controller.value.size.height,
          child: VideoPlayer(controller),
        ),
      );
    }
    final renderer = _renderer;
    if (renderer != null && _wantsRenderer) {
      return RTCVideoView(
        renderer,
        mirror: widget.mirror,
        objectFit: widget.fit == BoxFit.cover
            ? RTCVideoViewObjectFit.RTCVideoViewObjectFitCover
            : RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
      );
    }
    return const ColoredBox(color: Color(0xFF000000));
  }
}
