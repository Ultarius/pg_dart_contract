import 'dart:collection';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'validation.dart';

/// Records successful validation across transports. Live server coverage and
/// stub coverage are tracked independently.
final class ContractCoverage {
  final _live = <String>{};
  final _mock = <String>{};

  late final Set<String> exercised = UnmodifiableSetView(_live);
  late final Set<String> mockExercised = UnmodifiableSetView(_mock);

  void _record(String entry, {required bool mock}) =>
      (mock ? _mock : _live).add(entry);
}

/// Checks RPC requests and successful responses around either HTTP or a stub.
class ContractTransport extends http.BaseClient {
  ContractTransport(
    DbContract contract,
    http.Client inner, {
    String basePath = '',
    Uri? origin,
    bool passThroughUnmatched = false,

    /// Require the applicable PostgREST schema profile header on matched RPCs.
    bool requireProfile = false,

    /// Pass through unstructured error bodies only at these HTTP statuses.
    /// PostgREST error objects still go through application error validation.
    Set<int> allowedGatewayStatuses = const {},
    ContractCoverage? coverage,

    /// Set it for a stub that is not a [MockClient] itself, such as a client around one.
    bool mock = false,
  }) : this._(
         contract,
         inner,
         basePath,
         origin,
         passThroughUnmatched,
         requireProfile,
         allowedGatewayStatuses,
         mock ||
             inner is MockClient ||
             inner is ContractTransport && inner._mock,
         coverage,
       );

  ContractTransport._(
    this._contract,
    this._inner,
    String basePath,
    Uri? origin,
    this._passThroughUnmatched,
    this._requireProfile,
    Set<int> allowedGatewayStatuses,
    this._mock,
    this._coverage,
  ) : _rpcPath = _rpcPathFor(basePath),
      _origin = _checkedOrigin(origin),
      _allowedGatewayStatuses = Set.unmodifiable(allowedGatewayStatuses) {
    if (_passThroughUnmatched && _origin == null) {
      throw ArgumentError('An origin is required for passThroughUnmatched');
    }
    if (_allowedGatewayStatuses.any(
      (status) => status < 400 || status >= 600,
    )) {
      throw ArgumentError.value(
        allowedGatewayStatuses,
        'allowedGatewayStatuses',
        'Expected HTTP error statuses (400–599)',
      );
    }
  }

  final DbContract _contract;
  final http.Client _inner;
  final List<String> _rpcPath;
  final String? _origin;
  final bool _passThroughUnmatched;
  final bool _requireProfile;
  final Set<int> _allowedGatewayStatuses;
  final bool _mock;
  final ContractCoverage? _coverage;
  final _violations = <FormatException>[];
  final _exercised = <String>{};
  late final _coverageView = UnmodifiableSetView(_exercised);

  /// Declared responses and errors reached over the live transport.
  Set<String> get exercised => _mock ? const {} : _coverageView;

  /// Declared responses and errors supplied by a stub.
  Set<String> get mockExercised => _mock ? _coverageView : const {};

  /// Every violation so far, including those the client caught.
  List<FormatException> get violations => List.unmodifiable(_violations);

  /// Throws when a call violated the contract. Call it when a test ends, because a
  /// client that catches transport errors may report a violation as being offline.
  void verify() {
    if (_violations.isEmpty) return;
    throw StateError(
      'Contract violations:\n${_violations.map((error) => error.message).join('\n')}',
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    try {
      return await _send(request);
    } on FormatException catch (error) {
      _violations.add(error);
      rethrow;
    }
  }

  Future<http.StreamedResponse> _send(http.BaseRequest request) async {
    final segments = request.url.pathSegments;
    final matchesPath =
        segments.length == _rpcPath.length + 1 &&
        Iterable<int>.generate(_rpcPath.length)
            .every((index) => segments[index] == _rpcPath[index]) &&
        segments.last.isNotEmpty;
    final matchesOrigin =
        _origin == null ||
        (_isHttp(request.url) && request.url.origin == _origin);
    if (!matchesPath || !matchesOrigin) {
      if (_passThroughUnmatched) return _inner.send(request);
      if (!matchesOrigin) {
        throw const FormatException(
          'PostgREST RPC origin does not match the contract transport',
        );
      }
      throw const FormatException(
        'Expected a GET or JSON POST to a PostgREST RPC',
      );
    }
    if (request is! http.Request ||
        !const {'GET', 'POST'}.contains(request.method)) {
      throw FormatException('Expected a GET or JSON POST to a PostgREST RPC');
    }
    final rpc = segments.last;
    final profileHeader = request.method == 'GET'
        ? 'Accept-Profile'
        : 'Content-Profile';
    final profile = request.headers[profileHeader];
    if ((profile != null || _requireProfile) &&
        profile?.trim() != _contract.options.schema) {
      throw FormatException(
        '$rpc $profileHeader must select ${_contract.options.schema}',
      );
    }
    final body = request.method == 'GET'
        ? _contract.queryArguments(rpc, {
            for (final entry in request.url.queryParametersAll.entries)
              entry.key: entry.value.length == 1
                  ? entry.value.single
                  : (throw FormatException(
                      '$rpc repeats GET argument ${entry.key}',
                    )),
          })
        : jsonDecode(utf8.decode(request.bodyBytes));
    _contract.validateRequest(rpc, body);
    final representation = _preferredMediaType(request.headers['Accept']);
    if (const {
      'application/vnd.pgrst.object',
      'application/vnd.pgrst.object+json',
    }.contains(representation)) {
      _contract.validateSingularResponse(rpc, body as Map<String, dynamic>);
    } else if (_contract.returnsJson(rpc) &&
        representation != null &&
        (representation == 'text/csv' ||
            representation.startsWith('application/vnd.pgrst.plan'))) {
      throw FormatException(
        '$rpc expects a JSON response and cannot validate $representation',
      );
    }
    // Redirects would bypass the checks for the original origin and RPC path.
    if (_origin != null) request.followRedirects = false;
    final response = await _inner.send(request);
    if (response.statusCode >= 400 && response.statusCode < 600) {
      final bytes = await response.stream.toBytes();
      final errorBody = _jsonOrNull(bytes);
      if (errorBody case {'code': final String code, 'message': String()}
          when code.trim().isNotEmpty) {
        final error = _contract.validateError(
          rpc,
          body,
          response.statusCode,
          errorBody,
        );
        if (error != null) _record(error);
      } else if (!_allowedGatewayStatuses.contains(response.statusCode)) {
        throw FormatException(
          '$rpc returned HTTP ${response.statusCode} without a PostgREST error body '
          '(expected JSON with string code and message)',
        );
      }
      return _copy(response, request, bytes);
    }
    if (response.statusCode < 200 ||
        response.statusCode >= 300 ||
        !_contract.returnsJson(rpc)) {
      return response;
    }

    final bytes = await response.stream.toBytes();
    final declaration = _contract.validateResponse(
      rpc,
      body as Map<String, dynamic>,
      bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes)),
    );
    if (declaration != null) _record(declaration);
    return _copy(response, request, bytes);
  }

  void _record(String entry) {
    _exercised.add(entry);
    _coverage?._record(entry, mock: _mock);
  }

  /// A proxy may refuse a call with a body that is not JSON.
  static Object? _jsonOrNull(List<int> bytes) {
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  static http.StreamedResponse _copy(
    http.StreamedResponse response,
    http.BaseRequest request,
    List<int> bytes,
  ) => http.StreamedResponse(
    Stream.value(bytes),
    response.statusCode,
    contentLength: response.contentLength,
    headers: response.headers,
    request: response.request,
    isRedirect: response.isRedirect,
    persistentConnection: response.persistentConnection,
    reasonPhrase: response.reasonPhrase,
  );

  @override
  void close() => _inner.close();

  static String? _preferredMediaType(String? accept) {
    String? preferred;
    var bestQuality = 0.0;
    for (final range in (accept ?? '').toLowerCase().split(',')) {
      final [mediaType, ...parameters] = range
          .split(';')
          .map((part) => part.trim())
          .toList();
      if (mediaType.isEmpty) continue;
      final weight = parameters
          .where((parameter) => parameter.startsWith('q='))
          .firstOrNull;
      final quality = weight == null
          ? 1.0
          : double.tryParse(weight.substring(2)) ?? 0;
      if (quality > bestQuality) {
        preferred = mediaType;
        bestQuality = quality;
      }
    }
    return preferred;
  }

  static bool _isHttp(Uri uri) =>
      const {'http', 'https'}.contains(uri.scheme) && uri.host.isNotEmpty;

  static String? _checkedOrigin(Uri? uri) {
    if (uri == null) return null;
    if (!_isHttp(uri) ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw ArgumentError.value(
        uri,
        'origin',
        'Expected an HTTP(S) origin without a path',
      );
    }
    return uri.origin;
  }

  static List<String> _rpcPathFor(String basePath) {
    final uri = Uri.parse(basePath);
    if (uri.hasScheme || uri.hasAuthority || uri.hasQuery || uri.hasFragment) {
      throw ArgumentError.value(basePath, 'basePath', 'Expected a URL path');
    }
    final segments = uri.pathSegments;
    return [
      ...segments.take(
        segments.isNotEmpty && segments.last.isEmpty
            ? segments.length - 1
            : segments.length,
      ),
      'rpc',
    ];
  }
}

/// Uses the same validator as live tests around an in-memory response stub.
class ContractMockTransport extends ContractTransport {
  ContractMockTransport(
    DbContract contract,
    Future<http.Response> Function(http.Request) respond, {
    String basePath = '',
    Uri? origin,
    bool requireProfile = false,
    Set<int> allowedGatewayStatuses = const {},
    ContractCoverage? coverage,
  }) : super._(
         contract,
         MockClient(respond),
         basePath,
         origin,
         false,
         requireProfile,
         allowedGatewayStatuses,
         true,
         coverage,
       );
}
