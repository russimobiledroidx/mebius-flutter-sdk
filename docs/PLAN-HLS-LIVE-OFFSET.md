# Plan: HLS live offset on iPhone (AVPlayer) and the Android HLS fallback

Status: plan only. Nothing here is implemented in 0.8.8.

## Why it is not in 0.8.8

The SDK plays HLS through `video_player`. Neither platform implementation lets
a caller reach the native player item:

- iOS, `video_player_avfoundation` 2.12.x: the `AVPlayerItem` is created in
  `FVPDefaultAVFactory -playerItemWithAsset:`
  (`darwin/.../FVPAVFactory.m:142-146`). The factory is chosen inside the
  plugin's own registration, so nothing outside the plugin can swap it. No
  Dart option reaches `configuredTimeOffsetFromLive` or
  `automaticallyWaitsToMinimizeStalling` (the latter already defaults to YES).
- Android, `video_player_android`: the `MediaItem` is built inside the plugin.
  No Dart option reaches `MediaItem.LiveConfiguration.targetOffsetMs`.
- `mebius` is a Dart-only package (no `ios/` or `android/` folder), so it
  cannot patch either side without becoming a plugin.

Each option below therefore needs either a platform override, a fork, or a
server-side playlist change.

## How far behind the player sits today

AVPlayer starts a live HLS stream 3 target durations (TD) from the end of the
playlist. CDNetworks rounds TD up (`ceil`), so the TD depends on the longest
segment:

| Segments | TD | AVPlayer hold-back | Glass-to-glass (estimate) |
|---|---|---|---|
| Mixed 2 s / 4 s (today, measured 2026-12-08) | 4-5 | 12-15 s | ~14-17 s |
| Uniform ~2.2 s (engine PLI fix) | 3 | 9 s | ~10-11 s |
| Uniform ~2.2 s, offset 3 x 2.2 s | 3 | 6.6 s | ~8-9 s |
| Uniform ~1.2 s (CDN 1 s segments, PLI 1.2 s), offset 3 x 1.2 s | 2 | 3.6 s | ~5-6 s |

Glass-to-glass = hold-back + about half a segment (the age of the playlist's
newest segment) + about 1 s (encode, WHIP, relay, CDN segmenter).

Set the offset to 3 measured segment durations (mean `#EXTINF`), not 3 TD.
With TD 3, 3 TD is 9 s, which is what AVPlayer already does. Fewer than 3
segments is not stall-safe. AVPlayer reloads the playlist about once per
segment, so the buffer's low point is about `offset - 2 x segment - download`.

Getting to ~4-6 s on an iPhone takes the last row: shorter segments at the
CDN plus an offset. The offset alone cannot do it.

## Options, cheapest first

### A. `#EXT-X-START:TIME-OFFSET=-<3 x segment>` from the engine gateway (both platforms, no app release)

The engine already rewrites the CDN media playlist it serves on `/d/wide`
(`mebius-stream-engine internal/api/cdn_playlist.go`). Add one tag after
`#EXT-X-TARGETDURATION`. AVPlayer and ExoPlayer both honor `EXT-X-START` for
the start position. The SDK's `LiveEdgeTracker` measures its baseline where
the player settled after opening, so after a stall it brings the viewer back
to this offset.

- Effort: ~0.5 day engine + test. No SDK or app change.
- Risk: RFC 8216 says the offset SHOULD NOT be closer than 3 TD. AVPlayer may
  clamp it. Test this before relying on it. Rollback is one config flag.
- Test without installing anything: open the `/d/wide` URL in Safari on the
  iPhone. Safari uses the same AVFoundation HLS stack.

### B. iOS `configuredTimeOffsetFromLive` (native)

Choose one of these:

1. Fork `video_player_avfoundation` (git dependency). In
   `playerItemWithAsset:`, set
   `item.configuredTimeOffsetFromLive = CMTimeMakeWithSeconds(offset, 600)`
   and keep `automaticallyWaitsToMinimizeStalling = YES`. Read `offset` from a
   URL fragment the SDK appends (`#mebius-live-offset=6.6`). A fragment is
   never sent to the server. Each app then needs a `dependency_overrides`
   entry. Effort: ~1-1.5 days, plus an app release per app, plus re-syncing
   the fork on every `video_player` bump.
2. Make `mebius` a plugin with an iOS part that swizzles
   `+[AVPlayerItem playerItemWithAsset:]` and sets the offset only for URLs
   the SDK registered. No app pubspec changes beyond the SDK bump. Effort:
   ~1 day. Risk: a global swizzle touches every AVPlayerItem in the host app,
   so it must be keyed tightly by URL.

`configuredTimeOffsetFromLive` is iOS 13+. Pair it with
`automaticallyPreservesTimeOffsetFromLive = YES` so AVPlayer returns to the
offset after a stall instead of resuming where it froze. That would also cover
what `LiveEdgeTracker` does today on iOS.

### C. Android ExoPlayer `LiveConfiguration.targetOffsetMs`

Use the same fork approach on `video_player_android`, building the item with
`MediaItem.Builder().setLiveConfiguration(new LiveConfiguration.Builder()
.setTargetOffsetMs(...).build())`. Effort: ~1 day. Low value: Android viewers
play HTTP-FLV, so HLS on Android is the fallback route only. Option A covers
it for free, because ExoPlayer also honors `EXT-X-START` and
`EXT-X-SERVER-CONTROL:HOLD-BACK`.

## Recommended order

1. Deploy the engine PLI fix (uniform ~2.2 s segments, TD 3). This cuts the
   AVPlayer hold-back from 12-15 s to 9 s with no client change.
2. Option A behind a flag. Verify in iPhone Safari, then in the app.
3. Ask CDNetworks whether `pull.sdk.mebius.io` HLS can cut 1 s segments. If
   it can, rebuild MediaMTX with `PLI_INTERVAL_MS=1200`. This is the step that
   gets glass-to-glass to ~5-6 s.
4. Option B only if Option A is clamped by AVPlayer.

## What to test on a real iPhone

- Glass-to-glass: film a clock on the host phone next to the iPhone viewer,
  for 10 minutes. Check before and after each step.
- Stalls: count rebuffers over 10 minutes on Wi-Fi and on throttled LTE
  (Network Link Conditioner, "3G" and "Edge").
- After a forced stall (airplane mode for 10 s), check that playback returns
  to the offset within 20-30 s (the cooldown) and does not loop seeks.
- Long session (30+ min): check that the delay does not creep.
