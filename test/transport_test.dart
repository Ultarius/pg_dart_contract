import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

const _nodes = ContractOptions(
  schema: 'example',
  callerRole: 'visitor',
  nestedNodes: NestedNodesOptions(
    declaredIn: 'nodes',
    response: 'screen',
    list: 'body',
    rejectUnknown: true,
    recurse: {
      'panel': ['children'],
      'columns': ['columns[].children'],
      'card': ['search', 'items[].actions'],
    },
  ),
);

Map<String, dynamic> _rpc(
  String name, {
  String volatility = 's',
  String returns = 'jsonb',
  String? mediaType,
  List<Object> parameters = const [],
}) => {
  'name': name,
  'effectiveExecute': {'visitor': true},
  'kind': 'f',
  'returns': returns,
  'volatility': volatility,
  'mediaType': ?mediaType,
  'parameters': parameters,
};

Map<String, Object> _argument(String name, String type) => {
  'name': name,
  'type': type,
  'required': true,
};

Map<String, dynamic> _snapshot({Map<String, Object>? responses}) => jsonDecode(
  jsonEncode({
    'version': 1,
    'rpcs': {
      'image': _rpc(
        'image',
        returns: 'example."*/*"',
        mediaType: '*/*',
        parameters: [
          _argument('p_id', 'integer'),
          _argument('p_digest', 'text'),
        ],
      ),
      'search': _rpc(
        'search',
        parameters: [
          _argument('p_text', 'text'),
          _argument('p_open', 'boolean'),
          _argument('p_min', 'numeric'),
        ],
      ),
      'save': _rpc('save', volatility: 'v'),
      'screen': _rpc('screen'),
    },
    'responses': responses ?? {'screen': 'Screen'},
    'nodes': {'text': 'TextNode'},
    'schemas': {
      'Screen': {
        'type': 'object',
        'required': ['body'],
        'properties': {
          'body': {
            'type': 'array',
            'items': {'type': 'object'},
          },
        },
      },
      'TextNode': {
        'type': 'object',
        'required': ['type', 'text'],
        'properties': {
          'type': {'type': 'string', 'const': 'text'},
          'text': {'type': 'string'},
        },
      },
    },
  }),
) as Map<String, dynamic>;

final _refused = throwsA(isA<FormatException>());

void main() {
  final contract = DbContract.fromJson(encodeSnapshot(_snapshot()), _nodes);

  group('a media type function', () {
    test('needs no JSON declaration, and may not have one', () {
      expect(
        generateDartContract(_snapshot(), _nodes),
        contains('static RpcCall image({'),
      );
      expect(
        () => generateDartContract(
          _snapshot(responses: {'screen': 'Screen', 'image': 'TextNode'}),
          _nodes,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'RPC image returns */*, not JSON',
          ),
        ),
      );
    });

    test('keeps its bytes over GET and POST', () async {
      const bytes = [137, 80, 78, 71, 255, 0];
      final methods = <String>[];
      final client = ContractMockTransport(contract, (request) async {
        methods.add(request.method);
        return http.Response.bytes(bytes, 200);
      });
      addTearDown(client.close);
      final uri = Uri.parse('http://example/rpc/image');
      final get = await client.get(
        uri.replace(queryParameters: {'p_id': '7', 'p_digest': '12'}),
      );
      final post = await client.post(
        uri,
        body: jsonEncode({'p_id': 7, 'p_digest': '12'}),
      );
      expect(get.bodyBytes, bytes);
      expect(post.bodyBytes, bytes);
      expect(methods, ['GET', 'POST']);
    });
  });

  group('a GET', () {
    test('reads its arguments by their SQL types', () {
      expect(
        contract.queryArguments('search', {
          'p_text': '12',
          'p_open': 'true',
          'p_min': '1.5',
        }),
        {'p_text': '12', 'p_open': true, 'p_min': 1.5},
      );
    });

    test('is refused when it does not match the function', () async {
      final client = ContractMockTransport(
        contract,
        (_) async => fail('The request was sent'),
      );
      addTearDown(client.close);
      for (final path in [
        'image?p_id=abc&p_digest=x',
        'image?p_id=1',
        'image?p_id=1&p_digest=x&other=1',
        'search?p_text=a&p_open=maybe&p_min=1',
        'save',
        'missing',
      ]) {
        await expectLater(
          client.get(Uri.parse('http://example/rpc/$path')),
          _refused,
          reason: path,
        );
      }
      await expectLater(
        client.put(Uri.parse('http://example/rpc/save'), body: '{}'),
        _refused,
      );
    });

    test('has its JSON response checked', () async {
      final client = ContractMockTransport(
        contract,
        (_) async => http.Response('{"body": 1}', 200),
      );
      addTearDown(client.close);
      await expectLater(
        client.get(Uri.parse('http://example/rpc/screen')),
        _refused,
      );
    });
  });

  group('strict nested nodes', () {
    const text = {'type': 'text', 'text': 'a'};
    const bad = {'type': 'text'};
    const unknown = {'type': 'other'};
    Map<String, Object?> screen(Object? node) => {
      'body': [node],
    };
    Map<String, Object?> panel(Object? node) => {
      'type': 'panel',
      'children': [node],
    };
    Map<String, Object?> columns(Object? node) => {
      'type': 'columns',
      'columns': [
        {
          'children': [text],
        },
        {
          'children': [node],
        },
      ],
    };
    Map<String, Object?> card({Object? search, Object? action}) => {
      'type': 'card',
      'search': search,
      'items': [
        <String, Object?>{},
        {
          'actions': [action ?? text],
        },
      ],
    };

    test('accept declared nodes everywhere', () {
      for (final node in [
        text,
        panel(columns(text)),
        card(search: text),
        card(),
      ]) {
        contract.validateResponse('screen', {}, screen(node));
      }
    });

    for (final (path, node) in [
      ('body[0]', (Object? node) => node),
      ('body[0].children[0]', panel),
      ('body[0].columns[1].children[0]', columns),
      ('body[0].search', (Object? node) => card(search: node)),
      ('body[0].items[1].actions[0]', (Object? node) => card(action: node)),
    ]) {
      test('refuse a wrong or unknown node at $path', () {
        for (final (wrong, message) in [
          (bad, 'screen.$path (text) violates'),
          (unknown, 'screen.$path has the undeclared node type other'),
        ]) {
          expect(
            () => contract.validateResponse('screen', {}, screen(node(wrong))),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                startsWith(message),
              ),
            ),
          );
        }
      });
    }

    test('stay lenient by default', () {
      final lenient = ContractOptions.fromJson({
        'schema': 'example',
        'callerRole': 'visitor',
        'nestedNodes': {
          'declaredIn': 'nodes',
          'response': 'screen',
          'list': 'body',
          'recurse': {
            'panel': 'children',
            'columns': ['columns[].children'],
          },
        },
      });
      final validator = DbContract.fromJson(
        encodeSnapshot(_snapshot()),
        lenient,
      );
      validator.validateResponse('screen', {}, screen(unknown));
      expect(
        () => validator.validateResponse('screen', {}, screen(panel(bad))),
        _refused,
      );
    });
  });
}
