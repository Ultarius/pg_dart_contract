import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Signs claims for a PostgREST instance configured with a shared HS256 secret.
/// The caller supplies the identity, role, and any expiration claims.
final class PostgrestJwt {
  PostgrestJwt.hs256(String secret) : _mac = Hmac(sha256, utf8.encode(secret));

  final Hmac _mac;

  String sign(Map<String, Object?> claims) {
    final payload =
        '${_encode({'alg': 'HS256', 'typ': 'JWT'})}.${_encode(claims)}';
    return '$payload.${_base64(_mac.convert(ascii.encode(payload)).bytes)}';
  }

  static String _encode(Map<String, Object?> json) =>
      _base64(utf8.encode(jsonEncode(json)));
  static String _base64(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');
}
