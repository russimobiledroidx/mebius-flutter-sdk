import 'package:http/http.dart' as http;

/// Answers each request with what [answer] returns: the status, and the URL
/// the response came from. A URL other than the request's is a response that
/// followed the gateway's 302 to the CDN, as `IOClient` reports it.
/// `MockClient` cannot do this: it drops the final URL.
class RedirectingClient extends http.BaseClient {
  RedirectingClient(this.answer);

  /// Every request: a CDN at [url] refusing with [status].
  RedirectingClient.cdn(Uri url, int status) : this((_) => (url, status));

  final (Uri, int) Function(Uri request) answer;
  final List<Uri> requested = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requested.add(request.url);
    final (url, status) = answer(request.url);
    return _Response(url, status);
  }
}

class _Response extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  _Response(this.url, int status) : super(const Stream.empty(), status);

  @override
  final Uri url;
}
