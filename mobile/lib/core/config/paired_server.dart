/// The desktop this phone is paired with: its MagicDNS host and access token.
///
/// [toString] never prints the token. Do not log [token] anywhere.
class PairedServer {
  const PairedServer({
    required this.host,
    required this.token,
    this.port,
    this.scheme = 'https',
  });

  /// MagicDNS name, e.g. `mi-equipo.mi-red.ts.net`, or `127.0.0.1` on desktop.
  final String host;

  /// Explicit port when not the scheme default (e.g. 4777 on desktop).
  final int? port;

  /// `https` for paired mobile devices, `http` for local desktop loopback.
  final String scheme;

  /// Shared dashboard token. Secret.
  final String token;

  Uri get baseUri => Uri(scheme: scheme, host: host, port: port);

  /// Host plus port, as shown to the person.
  String get displayHost => port == null ? host : '$host:$port';

  Map<String, Object?> toJson() => <String, Object?>{
        'host': host,
        'port': port,
        'token': token,
        if (scheme != 'https') 'scheme': scheme,
      };

  static PairedServer? fromJson(Object? json) {
    if (json is! Map) return null;
    final Object? host = json['host'];
    final Object? token = json['token'];
    final Object? port = json['port'];
    final Object? scheme = json['scheme'];
    if (host is! String || host.isEmpty || token is! String || token.isEmpty) {
      return null;
    }
    return PairedServer(
      host: host,
      token: token,
      port: port is int ? port : null,
      scheme: scheme is String && scheme.isNotEmpty ? scheme : 'https',
    );
  }

  @override
  String toString() => 'PairedServer($displayHost, token: ***)';
}
