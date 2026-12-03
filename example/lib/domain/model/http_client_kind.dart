/// The pinned HTTP clients the sample can send its test request with. Both
/// send through the platform's HTTP client, pinned by TrustPin in the TLS
/// handshake of every connection.
enum HttpClientKind {
  /// `package:http` through `TrustPinHttpClient`.
  http('http', 'TrustPinHttpClient'),

  /// Dio with `TrustPinDioAdapter` as its `httpClientAdapter`.
  dio('Dio', 'TrustPinDioAdapter');

  /// Short label for the selector.
  final String label;

  /// The TrustPin class that carries the request.
  final String className;

  const HttpClientKind(this.label, this.className);
}
