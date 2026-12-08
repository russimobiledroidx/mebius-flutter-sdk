## 0.8.8

- Live HLS: after a stall, the catch-up now brings the viewer back to two
  target durations of buffer (4 s on a 2 s-target playlist) instead of never
  less than 6 s, when the player itself had settled that close. The 3 s drift
  threshold, the 20 s cooldown and the "stalled right after a skip: keep more
  buffer next time" step are unchanged, so a skip that lands too close is
  backed off once rather than repeated. Unknown target duration (a
  multivariant playlist): still 6 s.

## 0.8.7

- The delay of a live CDN route no longer grows. AVPlayer and ExoPlayer resume
  a stalled live stream where it froze and play on at 1x, so every stall was
  added to the delay for good; on a shaky network an iPhone viewer (HLS) ended
  up half a minute behind. The player now measures how far the buffered end is
  ahead of the playhead and, once that is more than 3 s (HLS)
  / 2 s (HTTP-FLV) beyond where the route settled after opening
  (the baseline), moves the playhead forward by the difference.
  - Relative to where the platform player settled, not a fixed distance: it
    picks about three segments itself, and a 2 s-GOP app host and an 8 s-GOP
    OBS host differ by 18 s there. Skipping closer would make it stall again.
  - The baseline never goes below 6 s on HLS (or two target durations
    when the route's own media playlist names a longer one; not a
    variant's, since adaptive bitrate may play a short-GOP rung) and 1 s on
    HTTP-FLV. The buffer drains during an outage before the
    picture stalls, and a slow link refills it slowly afterwards; readings
    from either used to become the baseline (0-3 s on a 2 s-segment stream),
    and every later skip then landed that close to the edge and stalled
    again. A stall before the baseline is set restarts the warm-up, and the
    baseline is the second-lowest reading of its window, so one stale poll
    (Android's HLS fallback reads the buffer once a second, against a window
    that slides a segment at a time) cannot pull it a segment low. On 2 s
    segments a viewer can therefore stay up to ~5 s further behind than the
    edge-most point the player opened at (the floor plus the 3 s threshold):
    bounded, and the price of not stalling after a skip.
  - HLS seeks inside what is already buffered (the picture jumps, nothing is
    fetched). A live FLV response cannot be seeked, so ExoPlayer reloads it
    from the CDN's newest keyframe (about 1-1.5 s of frozen picture). On a
    long-GOP stream (OBS, 5-8 s) that keyframe can be older than the drift,
    so each reload is checked: if the delay did not drop by at least
    1 s, the cooldown doubles, up to 5 min, and the baseline stays where it was
    before the reload rather than where the old keyframe put it, so the next
    attempt can win the delay back. A reload that paid resets the cooldown.
    A seek that could not be made (player gone) is not treated as a reload.
  - At most once per 20 s; never before the route has
    settled (~18 s after an open); never on a VOD (a stream with a real
    duration) or the real-time route. A stall right after a catch-up moves the
    baseline back by the threshold, so it cannot loop; once per baseline (it
    does not ratchet), and back to the measured value after
    3 minutes without a stall.
  - Measured afresh whenever the picture's source changes, including a
    short-lived CDN link refresh replacing the platform player.
  - The seek goes through the platform interface: `VideoPlayerController.seekTo`
    clamps to the ~1 ms duration of a live stream and would send the playhead
    to the start of the window. `video_player_platform_interface` (`^6.9.0`)
    is now a direct dependency (it already was a transitive one).
- A route that delivers nothing is reopened sooner. The real-time route and
  HTTP-FLV: 6 s instead of 10 s. Live HLS: 1.5
  target durations, at least 6 s, read from the playlist's
  `#EXT-X-TARGETDURATION`. The open probe reads the start of the playlist
  (64 KiB, 2 s at most); a multivariant playlist (a laddered tenant's
  `/d/wide`) names none, so its first variant is fetched for it (one GET,
  the same budget, in the background: the open does not wait for it). 10 s
  when neither names one.
  6 s flat was shorter than one 5-8 s segment takes on a slow link, and the
  reopen started three segments behind again: a teardown loop. Shorter
  freezes are left to the platform player, and the delay they add is taken
  back as above.
- `MebiusView` shows the route that is actually serving. It chose its surface
  from the player's mode, so a real-time player (`createMonitor`, the PK
  opponent tile) that fell back to the CDN (no seat at the handshake, WHEP
  refused, no frames in 8 s) showed a WebRTC surface with no stream: a black
  picture with sound. The platform player's picture now shows whenever one is
  serving, the WebRTC one only while the real-time stream is. The view also
  follows a route opening, recovery and fallback on its own (the engine's
  `controllerSwaps` now also fires when a route's picture is ready), and never
  renders a released platform player. A WebRTC renderer that fails to
  initialize is tried again after 1 s (three times, then on the next source
  change or rebuild) instead of never.

## 0.8.6

- Short-lived CDN links no longer cut playback. SportStream's Bunny links are
  signed in the path (`/bcdn_token=…&expires=…/o/{stream}/…`), and the platform
  player keeps re-requesting the playlist it was redirected to, so a route
  died with a 403 once `expires` passed. The app TTL had to stay long (2 h)
  for that reason; it can now match web (5 min).
  - When a scale route lands on such a link, a second player is opened through
    the gateway (current token, fresh link) 60 s plus 0-30 s of jitter before
    `expires` (less for a link under 2 min, never sooner than 15 s), silent,
    and takes over once it shows a frame. The old one is then released. No
    `buffering`/`playing` events, no stall, no recovery; the picture jumps to
    the new player's live position. `MebiusView` follows on its own.
  - video_player has no hook into the platform player's requests (ExoPlayer
    data source, AVPlayer resource loader), so the web SDK's in-place request
    rewrite (0.11.3) is not possible here; the player swap is the same on
    Android and iOS.
  - A player that fails on such a link (a reload refused because the refresh
    was late, e.g. app suspended) refreshes at once, once per link. If that
    fails too, the route reads as stalled and the usual recovery reopens it.
  - A failed refresh is retried 15 s later while the old link still works.
  - Laddered master: the gateway serves it and each rung 302s to its own
    link. ExoPlayer reloads each rung through the gateway, so Android needs
    nothing. AVPlayer keeps the redirected rung link, so on iOS one rung is
    probed after open (one extra request) and the master is reopened before
    that link expires.
- Everything else is unchanged: CDNetworks (Shortie, `wsSecret` in the query),
  FLV, the origin playlist and the real-time route get no timer, no extra
  request and no second player. The one exception is a laddered master on
  iOS, which gets the single rung probe above and nothing else.
- `ensureScaleReachable` (internal) returns where the route landed.

## 0.8.5

- A delivery list without `local` no longer gets the origin playlist appended.
  Such a list is a CDN-only tenant (SportStream on Bunny: `wide` only), and
  the gateway refuses the origin for it. The player used to try it last
  anyway, so a failed `wide` was reported as the origin's 403
  (`TOKEN_EXPIRED`) instead of its own error. Lists that include `local`
  (Shortie and every other tenant) and an empty list are unchanged: origin is
  still the last route.
- A 401/403 from the CDN the gateway redirected to (signature refused, zone
  limit reached) is now `CONNECTION_FAILED`, not `TOKEN_EXPIRED`. The gateway
  accepted the token, and a new one would not change the CDN's answer;
  reporting it as expiry pointed apps at renewing tokens against a CDN that
  was down. A lost route is reopened by the player's recovery backoff (1, 2,
  4, 8, 16 s, then `ended`) and no token is requested. A 401/403 from the
  gateway itself is still `TOKEN_EXPIRED`.

## 0.8.4

- Broadcast audio is music-grade. The published Opus stream now asks for
  `maxaveragebitrate=128000;stereo=1;sprop-stereo=1` next to the in-band FEC
  from 0.8.3. libwebrtc's default (~32 kbps mono) is voice-grade: music the
  host played crackled and pumped for the PK opponent and the viewers. Applied
  the same way as FEC: to the offer before `setLocalDescription` and to the
  gateway's answer before `setRemoteDescription` (libwebrtc configures the
  encoder from the answer). Forced values replace any already present; other
  fmtp parameters are kept; DTX stays off. The bitrate is one constant
  (`opusMaxAverageBitrate`).
- `MebiusPlayer.setVolume` takes a gain, not just 0..1. 0 mutes and 1.0 is
  unity, as before; on the real-time route (`createMonitor`) values above 1.0
  amplify the stream's audio, up to `MebiusPlayer.maxVolume` (10.0, libwebrtc's
  limit; loud input clips). The gain now reaches the native audio track
  (`Helper.setVolume`), where it used to only enable or disable it, and it is
  re-applied to every new audio track: a volume set before the track arrived,
  or kept across a quality reopen, recovery or route failover, used to be lost.
  The CDN routes play through the platform player and stop at 1.0.

## 0.8.3

- Broadcast audio survives packet loss. The published Opus stream now carries
  in-band FEC (`useinbandfec=1`): each packet also holds a low-bitrate copy of
  the previous one, so a single lost packet is rebuilt by the receiver instead
  of being heard as a crackle. The media server sends no retransmissions, and
  production publish sessions were losing 1-3 RTP packets every few seconds,
  which the PK opponent and viewers heard. The offer is munged before
  `setLocalDescription`, and the gateway's answer before
  `setRemoteDescription`, because libwebrtc configures the Opus encoder from
  the answer. Other Opus fmtp parameters are kept. DTX (`usedtx`) is removed
  from both: it stops sending on silence, which starves the CDN's AAC
  transcode.

## 0.8.2

- Broadcasts keep their frame rate when bandwidth is low. The video sender
  now uses `degradationPreference: maintainFramerate` (WebRTC's default was
  `balanced`). At go-live the bandwidth estimate starts near 300 kbps, and
  `balanced` answered it by cutting the source to 10 fps for the first ~20 s;
  because the host's own preview is fed by the same source, the host saw the
  stutter too. Now only the resolution drops while the estimate ramps up, and
  the preview stays at the capture frame rate. Applied even when
  `maxBitrateKbps` is null.

## 0.8.1

- `MebiusBroadcaster.setMicEnabled(enabled: false)` no longer stalls web
  viewers. It used to disable the audio track, which makes libwebrtc stop the
  recorder (Android: `MuteStream: ADM:1` → `StopRecording`): the broadcast then
  carried no audio at all, the CDN relay wrote a video-only FLV under an audio
  header, and browser players (MSE buffers audio ∩ video) sat on a spinner
  until the host unmuted. The mic is now muted at the audio device module
  instead: recording keeps running and sends silence. iOS uses the
  `inputMixer` mute mode (no mute sound). Falls back to the old track toggle
  where the ADM mute is unavailable.
- `setMicEnabled` now also works before `start()`: a host muted on go-live sends
  no audio from the first packet, and the mute survives a `stop()`/`start()`
  restart. `stop()` releases the ADM mute, which is process-wide.
- Requires `flutter_webrtc` ^1.6.0 (was ^1.5.0) for the ADM mute API.

## 0.8.0

- A supplied `createBroadcaster(source:)` is now published exactly as given —
  none of the built-in landscape capture constraints are applied — so a
  portrait camera a Flutter host opened itself (with its own beauty/AR
  processing attached) stays portrait.
- Broadcaster connection events. The broadcaster event stream now also emits
  `MebiusBroadcasterEventType.connectionState` (carrying the new state:
  `connected`, `disconnected`, `failed`, …) and
  `MebiusBroadcasterEventType.error` (carrying a
  `MebiusError(MebiusErrorCode.connectionFailed)`) when the peer connection
  reports `failed`, or stays `disconnected` for more than 5 s. The SDK does not
  reconnect — the app decides whether to start a new broadcast.
- `createBroadcaster` takes `disposeSourceOnStop:` (default `true`). When
  `false`, `stop()` still closes the peer connection and releases the gateway
  resource but leaves an app-supplied `source` stream alive for the app to
  reuse or dispose itself. The camera/microphone path is always torn down.
- Broadcaster `stop()` is now fully best-effort: a failure closing the peer
  connection or stopping a track no longer skips the remaining teardown or the
  gateway DELETE (introduced in 0.7.0), so the camera is always released and the
  session always ended. A mid-`start()` failure now releases the camera it had
  already opened instead of leaving it on.
- **Potentially breaking:** `MebiusBroadcasterEventType` gains `connectionState`
  and `error`. An exhaustive `switch` over this enum without a default will no
  longer compile until those cases (or a default) are added.

## 0.7.0

- `createBroadcaster(source:)` publishes a stream the app opened itself (a
  screen capture, say) instead of opening the camera and microphone.
- `createBroadcaster(iceServers:)` and `createPlayer(iceServers:)` take
  RTCIceServer maps for networks that need TURN. The default, none, is the
  same configuration as before.
- Stopping a broadcast releases the camera and the connection before telling
  the gateway, and that last request now gives up after 3 s, so stop never
  hangs on a dead network.

## 0.6.2

- iOS live HLS reconnected every ~12 s because video_player clamps position to
  the live duration. A live stream has no real duration — ExoPlayer's
  TIME_UNSET overflows to exactly 1 ms in Dart, and AVPlayer's reads as small
  — so `VideoPlayerController.value.position` stuck at that value while the
  picture kept playing, and the stall detector, which watched the playhead,
  declared the route dead ten seconds later and reopened it. The first-frame
  check and the stall detector now read the platform's own, unclamped
  playhead (`VideoPlayerController.position`).
- Android live HLS no longer reopens healthy streams either. ExoPlayer reports
  the playhead relative to the live window, so it rises and then drops back a
  segment on every playlist refresh, and a detector waiting for a new high
  read that sawtooth as a stall. HLS routes now sample the platform playhead
  every 250 ms and count only its forward movement, which grows while the
  picture moves and stops when it freezes. HLS stall detection still never
  counts the buffered end, so a frozen decoder behind a filling buffer is
  caught. FLV keeps watching the buffered end, as in 0.5.1.

## 0.6.1

- iPhone viewers no longer get stuck on "connecting" on CDN (HLS) streams.
  Every route had 8 s to show a first frame, but a cold CDN edge takes 5–6 s
  per playlist on the first request and AVPlayer then buffers a few 3–4 s
  segments, so healthy HLS routes were abandoned and the next route started
  again from zero. HLS routes (`wide`, `local`, origin) now get 20 s, and past
  that keep going while media is still arriving, up to 30 s. "Still arriving"
  means the player is buffering or the buffered range grew within the last
  5 s: AVPlayer does not report buffering before the first frame, and a live
  playlist's buffer grows one segment at a time. A player error abandons the
  route at once. FLV and WebRTC keep 8 s, unchanged.
- Nothing on the open path can hang forever any more. Gateway requests —
  the route probe, and the SDP exchange for both watching (WHEP) and
  broadcasting (WHIP, `MebiusBroadcaster.start`) — give up after 15 s and are
  aborted, closing the socket. The HLS player's `initialize()` gives up after
  20 s and the FLV player's after 15 s, and the player is disposed at once,
  even if its open never completes. Each then moves on to the next route. An
  answer that still arrives late is cleaned up: the probe's connection is
  closed and a session the gateway created is deleted. A malformed gateway
  URL now reports `CONNECTION_FAILED` instead of `UNKNOWN`.

## 0.6.0

- Quality selection for streams with a rendition ladder (1080p/720p/540p/480p
  at 60 fps, video 6000/3000/2000/1300 kbps).
  `MebiusPlayer.qualities`, `setQuality("auto" | id)`, `setMaxQuality(height)`,
  `setAllowedQualities(ids)`, and the `qualitiesChanged` / `qualityChanged`
  (`MebiusQualityChange`) streams — the same names as the web, Android and iOS
  SDKs. Deliveries now read an optional `renditions` list
  (`MebiusDelivery.renditions`, `MebiusQuality`).
- Auto on a laddered stream plays the `wide` master playlist, so ExoPlayer and
  AVPlayer adapt between rungs natively; on Android that is HLS first, with
  the `fast` (FLV) route kept behind it as a fallback. `setAllowedQualities`
  limits that adaptation (the master is requested with `q=<ids>`), e.g.
  `['1080p', '720p']` on mobile. `setMaxQuality` makes auto play the highest
  allowed rung at or under the cap.
- A manual pick reopens the player on that rung — FLV first on Android —
  keeping the volume, and overrides the cap. A rung that will not open falls
  back to auto, reported as `auto: true`.
- Choices made while a route is still opening are applied once it lands
  (latest wins) instead of opening a second route beside it, and
  `qualityChanged` reports what was actually opened. An open still in flight
  when `stop()` runs is retired: it disposes what it made and can no longer
  replace the session that follows.
- `qualities` is empty and `setQuality` a no-op in `lowLatency` mode, whose
  fallback routes keep the 0.5.1 order and URLs.
- Streams without `renditions` behave exactly as in 0.5.1: `qualities` is
  empty and route selection is unchanged.

## 0.5.1

- Android no longer reopens a healthy `fast` (HTTP-FLV) route every ~14 s.
  video_player reports a live progressive stream's playhead as a constant
  1 ms while the picture moves (it clamps the position to the live duration,
  which overflows to 1 ms — see 0.6.2), so the stall detector — which watched the playhead
  — declared every FLV session frozen ten seconds in and reopened it, and the
  viewer saw "reconnecting" on a fast connection. On FLV the detector now
  watches the buffered end, which moves while media arrives and stops when the
  route dies. HLS still uses the playhead.

## 0.5.0

- Android plays the buffered `fast` route (HTTP-FLV), the route the web SDK
  plays through flv.js: a few seconds behind live instead of the ten-plus of
  CDN HLS. The gateway lists it first, so it is tried first; `wide`, `local`
  and the origin playlist stay the fallbacks, in that order. Android's player
  (media3) demuxes FLV natively and plays the live response as a progressive
  stream. iOS keeps `wide`: AVPlayer has no FLV support.
- The route probe reads only the status line. It downloaded the whole body,
  which on a live FLV route never ends; it now closes the connection after
  the headers, for every route.
- Android viewers get a picture on the CDN route. Delivery paths such as
  `/d/wide/{id}` have no `.m3u8` extension, and the Android player picks the
  container from the URL, so it opened the HLS playlist as a progressive file
  and failed with `UnrecognizedInputFormatException` on every route. The
  player is now told the stream is HLS. iOS was unaffected (AVPlayer reads the
  response's content type).
- `Mebius.connect(...).createPlayer()` no longer throws `NOT_CONNECTED`. The
  client was marked connected on a microtask, so creating a player in the same
  synchronous block as `connect` — the README's own example — failed. The client
  is connected when `connect` returns, as on Android; the `connected` event is
  still delivered on a microtask so a listener attached right after `connect`
  hears it.

## 0.4.0

- Publishing is capped at 2500 kbps by default, matching the studio's OBS encoder,
  so a broadcast costs the same whichever path it came from. `createBroadcaster`
  takes `maxBitrateKbps` to change it; 0 lifts it entirely.

  The cap is applied to the sender's encoding parameters, which is the only place
  it is real. Capture constraints bound the SOURCE — how many pixels arrive per
  second — while the encoder still chooses how many bits to spend describing them,
  and high-motion content makes it spend near the top of its range.

  It matters far past the device: nothing transcodes anywhere in the path, so every
  viewer is delivered at exactly the bitrate published here. One broadcaster's
  setting is multiplied by the size of its audience.

- Camera capture now has maximums as well as minimums (1280x720 at 30fps). It had
  only minimums, which on a capable phone is a licence to send 1080p60 rather than
  a floor to meet — and this was the one SDK that could drift upward. It now
  captures what the Android and iOS SDKs capture.

## 0.3.0

- A delivery route that stops delivering is now reopened instead of leaving a
  frozen frame. Route selection ran exactly once, when playback started:
  whichever route produced the first frame served the rest of the session, and
  when it later died — a CDN edge restarting, the publisher reconnecting, the
  device changing network — the picture simply stopped. Nothing was reported at
  all, because neither pipeline knows it has stopped receiving.

  On a 90-minute watch that looked like bad luck. On a channel that runs for a
  day it is a certainty, because every one of those causes happens more than
  once a day, and the viewer's word for it is a black screen.

  The player now supervises the route it accepted. A route that reports it
  ended, or whose picture stands still for longer than ten seconds, is treated
  as lost: it is torn down and the full route list is walked again, because the
  usual causes take out one route and not the others. Reopening backs off (1s,
  2s, 4s, 8s, 16s) and gives up after five consecutive attempts — bounded on
  purpose, since every viewer of one broadcast fails at the same instant and an
  unbounded retry from a full room is how a recovery mechanism becomes the
  outage. `MebiusPlayerEventType.buffering` is emitted as soon as reopening
  starts, `playing` when a route is serving again, and `ended` only once the
  budget is spent.

  Refreshed credentials need no handling here: the client renews the token on
  its own schedule whether or not anything is playing, and every route stamps
  the current token as it builds its URL, so a route reopened after a long stall
  connects with today's credential.

- A session can now outlive the token it opened with. `MebiusClient.updateToken`
  replaces the credential in place: publishing and playback are not stopped,
  there is no renegotiation and no track is rebuilt. It throws for an empty
  token, or for one scoped to a different stream — swapping in a credential for
  another stream would not renew the session, it would break it on the next
  request, far from the line that caused it.
- `Mebius.connect` takes an optional `getToken`. Given one, the SDK mints a
  fresh credential shortly *before* `exp` rather than reacting to
  `TOKEN_EXPIRED` afterwards, and retries with backoff for as long as the
  current token is still valid — so `TOKEN_EXPIRED` now means the credential
  genuinely ran out, not that one mint failed. Each renewal emits
  `MebiusClientEventType.tokenRefreshed`.

  This is what a camera publisher needed: a match longer than the token's life
  used to cost a visible reconnect in the middle of it.
  A renewed token is refused — and retried, not fatal — when it is scoped to a
  different stream than the session, or when it does not outlive the token it
  replaces. A provider's late answer is also dropped if `updateToken` replaced
  the credential while it was being fetched, so the app's own swap always wins,
  and `disconnect()` during an in-flight renewal leaves no timer behind.

- Behaviour without `getToken` is unchanged. No renewal is scheduled, no new
  timer is armed, and an expired token still surfaces exactly when and how it
  did in 0.2.2 — proven by a test rather than asserted.

Known limitation: a segmented playback session already running keeps the URL it
was started with, because the platform video player is handed a URL once and
offers no hook to re-stamp its segment requests. Publishing, and every request
made after the swap, use the new token.

## 0.2.2

- A viewer no longer gets stuck on a black frame when the real-time route
  connects but sends nothing. The 8-second first-frame budget existed for
  exactly that case, but the check behind it asked whether a video track was
  present and enabled — true from the moment the session is negotiated, and true
  forever after, whether or not a single frame follows. So the route always
  reported success, playback never moved on to the next route, and there was no
  error to react to. Playback now waits for the decoder to actually produce a
  frame.
- A route that walks away is released properly. Failover never ran before this
  fix, so a peer connection was never abandoned; now that it can be, the
  connection is disposed rather than merely closed.
- A hiccup reading playback statistics no longer surfaces as an `unknown` error
  carrying an internal message. It is treated as "not playing yet", which is
  what it means.

Known limitation, unchanged: a broadcast with no camera — audio only — cannot be
played on the real-time route, on any Mebius SDK. Audio arrives, but the
first-frame budget is waiting for a picture that never comes, so playback falls
through to the buffered routes and then reports a connection failure. Publish
with video if you need the real-time route.

## 0.2.1

- A broadcast published from this SDK now reaches viewers who are not on the
  real-time route. libwebrtc negotiated VP8, which the gateway's segment-based
  deliveries cannot carry — they dropped the video track, so those viewers got
  audio only while the device showed a healthy preview and bitrate the whole
  time. The publishing transceiver now prefers H264, with VP8 kept as the
  fallback for a device that cannot encode H264.

## 0.2.0

- `Mebius.connect` accepts `deliveries`, the route list your backend receives
  with the access token. Pass it through as-is; Mebius orders it and picks from
  it. Without it every viewer is served from Mebius origin instead of the nearest
  edge — on mobile that is a per-viewer bill rather than none.
- New `MebiusPlayerMode.auto`, and `createPlayer()` now defaults to it. The old
  default was `lowLatency`, which opened a per-viewer real-time session for every
  audience member; only a monitor needs one.
- Playback walks an ordered route list with an 8-second first-frame budget per
  route. A route that opens successfully is not yet a route that plays: an edge
  with no ingest answers 200 with an empty stream, and a WebRTC connection reports
  `connected` while zero frames arrive. Previously either case left the viewer on
  a black frame with no error to react to.
- New `client.createMonitor()` for watching the other side of a co-broadcast.
- New `MebiusDelivery` with `listFromJson`, which skips malformed entries instead
  of throwing, and `isResolvable`, which refuses any path that would send the
  access token to a host Mebius did not choose.
- The buffered mid-latency route is deliberately not offered on Flutter: the
  platform player cannot play it, so declaring it would be a mode that can never
  work.

# Changelog

All notable changes to the `mebius` package are documented here. This project
adheres to [Semantic Versioning](https://semver.org). The public API is stable
within a major version.

## 0.1.0

- Initial release.
- Gateway contract aligned with the Mebius stream engine: the access token is
  passed via the `?token=` query parameter (the form the engine enforces) and
  scale playback is served from `/live/{streamId}/index.m3u8`.
- `Mebius.init` / `Mebius.connect` session bootstrap.
- `MebiusClient.createBroadcaster` and `MebiusClient.createPlayer`.
- `MebiusBroadcaster`: `start`, `stop`, `switchCamera`, `setMicEnabled`,
  `setCameraEnabled`, and `started` / `stopped` / `stats` events.
- `MebiusPlayer`: `play`, `stop`, `setVolume`, low-latency and scale modes,
  and `playing` / `buffering` / `ended` / `stats` events.
- `MebiusView` widget for broadcaster preview and player surfaces.
- Stable `MebiusError` codes: `TOKEN_EXPIRED`, `PERMISSION_DENIED`,
  `CONNECTION_FAILED`, `NOT_CONNECTED`, `STREAM_NOT_FOUND`, `UNKNOWN`.
