// INTERNAL — not part of the public Mebius surface.
//
// Reads a CDN link signed in its PATH (Bunny):
//
//   https://{host}/bcdn_token=HS256-…&token_path=%2Fo%2F{stream}%2F&expires={unix}/o/{stream}/index.m3u8
//
// The gateway answers `/d/wide/…` with a 302 to such a link. The platform
// player keeps re-requesting the playlist it was redirected to, and every
// relative segment inherits the signed prefix, so the whole route is refused
// (403) once `expires` passes. The engine replaces the player before that;
// this file only says when. Links are credentials: nothing here logs them.
//
// Same rules as the web SDK 0.11.3 (`signed-link.ts`).

import 'package:clock/clock.dart';

/// Refresh this long before a link expires (less for a link shorter than 2 min).
const Duration kSignedLinkLead = Duration(seconds: 60);

/// Spread on top of the lead, so a room that joined together does not
/// refresh together.
const Duration kSignedLinkJitter = Duration(seconds: 30);

/// Never refresh sooner than this; also the retry gap after a failed refresh.
const Duration kSignedLinkMinGap = Duration(seconds: 15);

/// For a link that already looks expired on arrival (device clock ahead).
const Duration kSignedLinkSkewedDelay = Duration(seconds: 60);

/// A link claiming a longer life than this is not one the gateway minted.
const Duration _kMaxLinkLife = Duration(hours: 24);

/// When [url] stops working, if it is a path-signed link; null for any other
/// URL (CDNetworks `wsSecret`, query tokens, the gateway itself).
DateTime? signedLinkExpiry(Uri? url) {
  final segments = url?.path.split('/') ?? const <String>[];
  // ['', 'bcdn_token=…&token_path=…&expires=…', 'o', '{stream}', …]
  if (segments.length < 3 || !segments[1].startsWith('bcdn_token=')) {
    return null;
  }
  final Map<String, String> params;
  try {
    params = Uri.splitQueryString(segments[1]);
  } on FormatException {
    return null;
  }
  final expires = int.tryParse(params['expires'] ?? '');
  if ((params['token_path'] ?? '').isEmpty || expires == null || expires <= 0) {
    return null;
  }
  final at = DateTime.fromMillisecondsSinceEpoch(expires * 1000, isUtc: true);
  return at.difference(clock.now()) > _kMaxLinkLife ? null : at;
}

/// How long from [now] to refresh a link expiring at [expires]:
/// [kSignedLinkLead] ahead plus up to [kSignedLinkJitter] ([random] in 0..1),
/// capped to half / a quarter of the time left so a short link is refreshed
/// while still valid, and never sooner than [kSignedLinkMinGap].
Duration signedLinkRefreshDelay(
  DateTime expires,
  DateTime now,
  double random,
) {
  final left = expires.difference(now);
  if (left <= Duration.zero) {
    return kSignedLinkSkewedDelay;
  }
  final lead = _min(kSignedLinkLead, left ~/ 2);
  final jitter = _min(kSignedLinkJitter, left ~/ 4) * random;
  final delay = left - lead - jitter;
  return delay < kSignedLinkMinGap ? kSignedLinkMinGap : delay;
}

Duration _min(Duration a, Duration b) => a < b ? a : b;
