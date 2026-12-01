import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'validation.dart';

/// Checks RPC requests and successful responses around either HTTP or a stub.
class ContractTransport extends http.BaseClient {
  ContractTransport(this._contract, this._inner, {String basePath = ''})
    : _rpcPath = _rpcPathFor(basePath);

  final DbContract _contract;
  final http.Client _inner;
  final List<String> _rpcPath;
  final _violations = <FormatException>[];

  /// The declared responses and errors this transport has seen.
  final exercised = <String>{};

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
    if (request is! http.Request ||
        !const {'GET', 'POST'}.contains(request.method) ||
        segments.length != _rpcPath.length + 1 ||
        !Iterable<int>.generate(_rpcPath.length)
            .every((index) => segments[index] == _rpcPath[index]) ||
        segments.last.isEmpty) {
      throw FormatException('Expected a GET or JSON POST to a PostgREST RPC');
    }
    final rpc = segments.last;
    final body = request.method == 'GET'
        ? _contract.queryArguments(rpc, request.url.queryParameters)
        : jsonDecode(utf8.decode(request.bodyBytes));
    _contract.validateRequest(rpc, body);
    final response = await _inner.send(request);
    if (response.statusCode >= 400 && response.statusCode < 600) {
      final bytes = await response.stream.toBytes();
      final error = _contract.validateError(
        rpc,
        body,
        response.statusCode,
        _jsonOrNull(bytes),
      );
      if (error != null) exercised.add(error);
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
    if (declaration != null) exercised.add(declaration);
    return _copy(response, request, bytes);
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
    super.basePath,
  }) : super(contract, MockClient(respond));
}
