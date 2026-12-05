import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mebius/src/internal/gateway_signaling.dart';
import 'package:mebius/src/internal/signed_link.dart';

import 'support/redirecting_client.dart';

final _now = DateTime.utc(2026, 12, 5, 12);
int get _unix => _now.millisecondsSinceEpoch ~/ 1000;

/// What the gateway's 302 for `/d/wide/s` lands on (engine pkg/cdntoken).
Uri _bunny(int expires) => Uri.parse(
      'https://zone.b-cdn.net/bcdn_token=HS256-abc_DEF-1&token_path=%2Fo%2Fs%2F'
      '&expires=$expires/o/s/index.m3u8',
    );

void main() {
  group('signedLinkExpiry', () {
    test('reads `expires` from a Bunny path-signed link', () {
      withClock(Clock.fixed(_now), () {
        expect(
          signedLinkExpiry(_bunny(_unix + 300)),
          _now.add(const Duration(seconds: 300)),
        );
      });
    });

    test('anything that is not a path-signed link is null', () {
      withClock(Clock.fixed(_now), () {
        for (final url in [
          null,
          // Shortie / CDNetworks: signed in the query.
          Uri.parse(
            'https://pull.cdnetworks.example/live/s.m3u8?wsSecret=a&wsTime=$_unix',
          ),
          Uri.parse(
            'https://pull.cdnetworks.example/live/s.flv?wsSecret=a&wsTime=$_unix',
          ),
          // The gateway itself, origin playlist and delivery routes.
          Uri.parse('https://engine.example/live/s/index.m3u8?token=tok'),
          Uri.parse('https://engine.example/d/wide/s?token=tok'),
          // bcdn_token not in the first path segment.
          Uri.parse(
            'https://zone.b-cdn.net/o/bcdn_token=x&token_path=%2Fo%2F&expires=${_unix + 300}/i.m3u8',
          ),
          // Some other CDN's token in the first segment.
          Uri.parse(
            'https://cdn.example/xtoken=x&token_path=%2Fo%2Fs%2F&expires=${_unix + 300}/o/s/i.m3u8',
          ),
          // No token_path, or an unreadable expires.
          Uri.parse(
            'https://zone.b-cdn.net/bcdn_token=x&expires=${_unix + 300}/o/s/i.m3u8',
          ),
          Uri.parse(
            'https://zone.b-cdn.net/bcdn_token=x&token_path=%2Fo%2Fs%2F&expires=soon/o/s/i.m3u8',
          ),
          Uri.parse(
            'https://zone.b-cdn.net/bcdn_token=x&token_path=%2Fo%2Fs%2F&expires=0/o/s/i.m3u8',
          ),
          // Longer than any link the gateway mints: not trusted.
          _bunny(_unix + 25 * 3600),
        ]) {
          expect(signedLinkExpiry(url), isNull, reason: '$url');
        }
      });
    });
  });

  group('signedLinkRefreshDelay', () {
    Duration delay(int secondsLeft, double random) => signedLinkRefreshDelay(
          _now.add(Duration(seconds: secondsLeft)),
          _now,
          random,
        );

    test('a 5 min link: 60 s + 0–30 s jitter before expiry', () {
      expect(delay(300, 0), const Duration(seconds: 240));
      expect(delay(300, 0.5), const Duration(seconds: 225));
      expect(delay(300, 1), const Duration(seconds: 210));
    });

    test('a 2 h link (today’s app TTL) is refreshed 60–90 s before expiry', () {
      expect(delay(7200, 0), const Duration(seconds: 7140));
      expect(delay(7200, 1), const Duration(seconds: 7110));
    });

    test('a short link: lead capped at half the time left, jitter at a quarter',
        () {
      expect(delay(60, 0), const Duration(seconds: 30));
      expect(delay(60, 1), const Duration(seconds: 15));
    });

    test('never sooner than 15 s', () {
      expect(delay(20, 1), const Duration(seconds: 15));
    });

    test('a link that already looks expired (clock ahead): once a minute', () {
      expect(delay(0, 0.3), const Duration(seconds: 60));
      expect(delay(-30, 0.3), const Duration(seconds: 60));
    });
  });

  test('ensureScaleReachable reports where the route landed', () async {
    final landed = _bunny(_unix + 300);
    final sig = GatewaySignaling(
      gateway: 'https://engine.example',
      token: 'tok',
      httpClient: RedirectingClient((_) => (landed, 200)),
    );
    expect(
      await sig.ensureScaleReachable(
        's',
        'https://engine.example/d/wide/s?token=tok',
      ),
      landed,
    );
  });
}
