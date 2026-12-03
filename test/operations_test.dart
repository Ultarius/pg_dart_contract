import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

Map<String, dynamic> _read(String path) =>
    jsonDecode(File('test/fixtures/desk/$path').readAsStringSync())
        as Map<String, dynamic>;

final _options = ContractOptions.fromJson(_read('options.json'));

/// The snapshot tool/check_live.dart compares with a real database, plus responses.
Map<String, dynamic> _desk([Map<String, dynamic> responses = const {}]) =>
    mergeSnapshot([
      for (final section in _read('snapshot.json').entries)
        if (section.key != 'version') {section.key: section.value},
      {
        ..._read('responses.json'),
        'responses': {
          ..._read('responses.json')['responses'] as Map<String, dynamic>,
          ...responses,
        },
      },
    ]);

void main() {
  test('every action of every dispatcher is an operation beside the RPCs', () {
    expect(readOperations(_desk(), _options).map((item) => item.id), [
      'act.book_room',
      'act.close_desk',
      'act.free_text',
      'act.paint_room',
      'act.pay',
      'act.rate_room',
      'act.undescribed',
      'ask.close_desk',
      'ask.free_rooms',
      'opening_day',
      'raw',
    ]);
  });

  test(
    'inputs are typed, checked by the same contract, and pass the lints',
    () async {
      final contract = _desk();
      final generated = generateDartContract(contract, _options);
      await analyzeDart(generated);
      final output = await runDart('''
import 'dart:convert';
$generated
void main() {
  const full = BookRoomInput(
    room: '6f1c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f',
    guests: 2,
    mood: DeskActionMood.inProgress,
    note: RpcArgument<String>(null),
    action2: 'greet',
    agreed: true,
    contact: BookRoomInputContact(name: 'Ada'),
    tags: ['a'],
  );
  const least = BookRoomInput(room: 'r', guests: 1, mood: DeskActionMood.calm);
  final actions = <DeskAction>[full, least, const CloseDeskInput(), const FreeTextInput(text: r"\$'")];
  // The inputs of one dispatcher are exhaustive.
  String describe(DeskAction action) => switch (action) {
    BookRoomInput(:final guests) => 'book \$guests',
    CloseDeskInput() => 'close',
    RateRoomInput() || PaintRoomInput() => 'room',
    FreeTextInput(:final text) => text,
  };
  print(jsonEncode([for (final action in actions) describe(action)]));
  const questions = <DeskQuestion>[AskFreeRoomsInput(day: '2026-01-01'), AskCloseDeskInput()];
  print(jsonEncode([for (final item in [...actions.map((a) => a.call), ...questions.map((q) => q.call)]) [item.name, item.body]]));
}
''');
      final lines = const LineSplitter().convert(output.trim());
      expect(jsonDecode(lines[0]), ['book 2', 'book 1', 'close', r"$'"]);
      final calls = jsonDecode(lines[1]) as List;
      expect(calls.first, [
        'act',
        {
          'p_do': 'book_room',
          'p_with': {
            'version': 'v1',
            'room': '6f1c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f',
            'guests': 2,
            'mood': 'in-progress',
            'note': null,
            'action': 'greet',
            'agreed': true,
            'contact': {'name': 'Ada'},
            'tags': ['a'],
          },
        },
      ]);
      // Optional fields that are not given are not sent.
      expect((calls[1][1]['p_with'] as Map).keys.toSet(), {
        'version',
        'room',
        'guests',
        'mood',
      });
      expect(calls[2][1], {
        'p_do': 'close_desk',
        'p_with': <String, dynamic>{},
      });
      expect(calls[4], [
        'ask',
        {
          'question': 'free_rooms',
          'details': {'day': '2026-01-01'},
        },
      ]);
      final validator = DbContract.fromJson(encodeSnapshot(contract), _options);
      for (final call in [calls.first, ...calls.skip(2)]) {
        validator.validateRequest(call[0] as String, call[1]);
      }
      // The name closes the desk in both dispatchers, with the schema of each.
      expect(
        () => validator.validateRequest('ask', {
          'question': 'book_room',
          'details': <String, dynamic>{},
        }),
        throwsFormatException,
      );
    },
  );

  test('a configuration without inputClass generates no inputs', () {
    final plain = ContractOptions.fromJson({
      ..._read('options.json'),
      'dispatchers': [
        {'rpc': 'act', 'key': 'p_do', 'input': 'p_with'},
        {
          'rpc': 'ask',
          'key': 'question',
          'input': 'details',
          'section': 'questions',
        },
      ],
    });
    expect(
      generateDartContract(_desk(), plain),
      isNot(contains('BookRoomInput')),
    );
  });

  test('inputs share an enum that means the same in all of them', () {
    final generated = generateDartContract(_desk(), _options);
    expect('enum DeskActionMood {'.allMatches(generated), hasLength(1));
    // Two actions allow different colors, so neither owns the short name.
    expect(generated, isNot(contains('DeskActionColor')));
    expect(generated, contains('enum RateRoomInputColor {'));
    expect(generated, contains('enum PaintRoomInputColor {'));
  });

  group('inputs share an enum', () {
    Map<String, dynamic> desk(
      String section,
      String action,
      Map<String, List<String>> enums, [
      Map<String, dynamic>? desk,
    ]) {
      final contract = desk ?? _desk();
      contract[section][action]['schema'] = {
        'type': 'object',
        'additionalProperties': false,
        'properties': {
          for (final entry in enums.entries)
            entry.key: {'type': 'string', 'enum': entry.value},
        },
      };
      return contract;
    }

    test('only when names that look alike have the same values', () {
      String generate(String second) => generateDartContract(
        desk(
          'actions',
          'paint_room',
          {
            'delivery_mode': [second],
          },
          desk('actions', 'rate_room', {
            'delivery-mode': ['fast'],
          }),
        ),
        _options,
      );
      final other = generate('slow');
      expect(other, isNot(contains('DeskActionDeliveryMode')));
      expect(other, contains('enum RateRoomInputDeliveryMode {\n  fast;'));
      expect(other, contains('enum PaintRoomInputDeliveryMode {\n  slow;'));
      expect(
        'enum DeskActionDeliveryMode {'.allMatches(generate('fast')),
        hasLength(1),
      );
    });

    test('only with the same values when two prefixes look alike', () {
      final json = _read('options.json');
      final options = ContractOptions.fromJson({
        ...json,
        'dispatchers': [
          <String, dynamic>{...json['dispatchers'][0], 'inputClass': 'Desk'},
          <String, dynamic>{
            ...json['dispatchers'][1],
            'inputClass': 'DeskAction',
          },
        ],
      });
      final generated = generateDartContract(
        desk(
          'questions',
          'free_rooms',
          {
            'mode': ['slow'],
          },
          desk('actions', 'rate_room', {
            'action_mode': ['fast'],
          }),
        ),
        options,
      );
      expect(generated, isNot(contains('enum DeskActionMode {')));
      expect(generated, contains('enum RateRoomInputActionMode {\n  fast;'));
      expect(generated, contains('enum AskFreeRoomsInputMode {\n  slow;'));
    });
  });

  test(
    'a structured constant is filled in, unless it records consent',
    () async {
      final contract = _desk();
      contract['actions']['rate_room']['schema'] = {
        'type': 'object',
        'additionalProperties': false,
        'required': ['source', 'steps', 'terms'],
        'properties': {
          'source': {
            'type': 'object',
            'const': {
              'channel': r"mobile $'",
              'levels': [1, 2.5, null],
              'empty': <String, dynamic>{},
            },
          },
          'steps': {
            'type': 'array',
            'items': {'type': 'string'},
            'const': ['a', 'b'],
          },
          'terms': {
            'type': 'object',
            'const': {
              'read': [true],
            },
          },
        },
      };
      final generated = generateDartContract(contract, _options);
      await analyzeDart(generated);
      final output = await runDart('''
import 'dart:convert';
$generated
void main() => print(jsonEncode(const RateRoomInput(terms: {'read': [true]}).call.body));
''');
      final body = jsonDecode(output);
      expect(body['p_with'], {
        'source': {
          'channel': r"mobile $'",
          'levels': [1, 2.5, null],
          'empty': <String, dynamic>{},
        },
        'steps': ['a', 'b'],
        'terms': {
          'read': [true],
        },
      });
      DbContract.fromJson(
        encodeSnapshot(contract),
        _options,
      ).validateRequest('act', body);
    },
  );

  group('a raw dispatcher call', () {
    Map<String, dynamic> declared() {
      final contract = _desk({'act': 'Receipt'});
      contract['schemas']['Receipt'] = {
        'type': 'object',
        'required': ['done'],
        'properties': {
          'done': {'type': 'boolean'},
        },
      };
      return contract;
    }

    test('decodes the response of its action', () async {
      final generated = generateDartContract(declared(), _options);
      await analyzeDart(generated);
      final output = await runDart('''
$generated
Object? answer(String action, Object? json) =>
    DeskRpc.act(doValue: action, withValue: const {}).decode(json);
void main() {
  final RpcCall<Object> call = DeskRpc.act(doValue: 'book_room', withValue: const {});
  print(call.body['p_do']);
  print(answer('book_room', {'reference': 'B1', 'guests': 2}) is Booking);
  print(answer('rate_room', {'done': true}) is Receipt);
  print(answer('added_later', {'done': true}) is Receipt);
  try {
    answer('book_room', {'done': true});
  } on FormatException catch (error) {
    print(error.message);
  }
}
''');
      expect(const LineSplitter().convert(output.trim()), [
        'book_room',
        'true',
        'true',
        'true',
        'Expected Booking.guests to be a representable integer',
      ]);
    });

    test('keeps its type when every action answers alike', () {
      final contract = declared();
      (contract['responses'] as Map).remove('act.book_room');
      (contract['schemas'] as Map).remove('Booking');
      expect(
        generateDartContract(contract, _options),
        contains('static RpcCall<Receipt> act({'),
      );
    });

    test('finds its action behind an argument of any kind', () async {
      final contract = declared();
      final rpc = (contract['rpcs'] as Map).values.firstWhere(
        (rpc) => rpc['name'] == 'act',
      );
      for (final (parameter, argument) in [
        ({'name': 'json', 'type': 'text', 'required': true}, "'book_room'"),
        (
          {'name': 'json', 'type': 'text', 'required': false},
          "const RpcArgument('book_room')",
        ),
        (
          {
            'name': 'json',
            'type': 'desk_api.kind',
            'required': true,
            'enum': {
              'schema': 'desk_api',
              'name': 'kind',
              'values': ['book_room', 'rate_room'],
            },
          },
          'Kind.bookRoom',
        ),
      ]) {
        rpc['parameters'] = [parameter, rpc['parameters'][1]];
        final json = _read('options.json');
        final generated = generateDartContract(
          contract,
          ContractOptions.fromJson({
            ...json,
            'dispatchers': [
              {'rpc': 'act', 'key': 'json', 'input': 'p_with'},
              json['dispatchers'][1],
            ],
          }),
        );
        await analyzeDart(generated);
        final output = await runDart('''
$generated
void main() => print(DeskRpc.act(json: $argument, withValue: const {})
    .decode({'reference': 'B1', 'guests': 2}) is Booking);
''');
        expect(output.trim(), 'true');
      }
    });
  });

  test('a response that is only validated stays as it was received', () async {
    final generated = generateDartContract(
      _desk({'act.rate_room': 'OpeningDay'}),
      ContractOptions.fromJson({
        ..._read('options.json'),
        'objectForUndeclaredResponse': true,
        'validateOnly': ['OpeningDay'],
      }),
    );
    await analyzeDart(generated);
    final output = await runDart('''
$generated
void main() {
  final RpcCall<Object?> day = DeskRpc.openingDay();
  print(day.decode('2026-01-01'));
  print(const RateRoomInput(mood: DeskActionMood.calm).call.decode('2026-01-02'));
  print(DeskRpc.act(doValue: 'rate_room', withValue: const {}).decode('2026-01-03'));
  for (final call in [DeskRpc.raw(filter: const {}), const CloseDeskInput().call, DeskRpc.act(doValue: 'close_desk', withValue: const {})]) {
    try {
      call.decode('text');
    } on FormatException {
      print('an object');
    }
  }
}
''');
    expect(const LineSplitter().convert(output.trim()), [
      '2026-01-01',
      '2026-01-02',
      '2026-01-03',
      'an object',
      'an object',
      'an object',
    ]);
  });

  group('an enforced response', () {
    const closed = {'type': 'object', 'title': 'closed'};
    const asked = {'type': 'object', 'title': 'asked'};
    void generate(
      Map<String, Map<String, Object?>> enforced, {
      Map<String, Object?> other = asked,
      List<String> declare = const ['act', 'ask'],
    }) {
      const none = {'properties': <String, dynamic>{}};
      final json = _read('options.json');
      final dispatchers = json['dispatchers'] as List;
      final outcomes = <String>{};
      for (final order in [dispatchers, dispatchers.reversed.toList()]) {
        final contract = _desk({
          for (final rpc in declare) '$rpc.close_desk': 'Close$rpc',
        });
        final schemas = {'act': closed, 'ask': other};
        for (final rpc in declare) {
          contract['schemas']['Close$rpc'] = {...schemas[rpc]!, ...none};
        }
        contract['enforcedResponses'] = {
          for (final entry in enforced.entries)
            entry.key: {...entry.value, ...none},
        };
        try {
          generateDartContract(
            contract,
            ContractOptions.fromJson({...json, 'dispatchers': order}),
          );
          outcomes.add('accepted');
        } on FormatException catch (error) {
          outcomes.add(error.message);
        }
      }
      // The order of the dispatchers makes no difference.
      expect(outcomes, hasLength(1));
      if (outcomes.single != 'accepted') throw FormatException(outcomes.single);
    }

    Matcher refuses(String message) => throwsA(
      isA<FormatException>().having(
        (error) => error.message,
        'message',
        contains(message),
      ),
    );

    test('is the one that its operation declares', () {
      generate({'close_desk': closed}, declare: ['act']);
      generate({'close_desk': asked}, declare: ['ask']);
      generate({'act.close_desk': closed, 'ask.close_desk': asked});
      generate({'close_desk': closed}, other: closed);
      for (final (key, enforced, declare) in [
        ('ask.close_desk', closed, ['act', 'ask']),
        ('act.close_desk', closed, ['ask']),
        ('close_desk', asked, ['act']),
        ('free_rooms', closed, <String>[]),
      ]) {
        expect(
          () => generate({key: enforced}, declare: declare),
          refuses('for $key'),
        );
      }
    });

    test('names its RPC when two declare another one', () {
      for (final enforced in [closed, asked]) {
        expect(
          () => generate({'close_desk': enforced}),
          refuses('act.close_desk, ask.close_desk'),
        );
      }
    });
  });

  test(
    'a call has the type of its response, and knows every node and error',
    () async {
      final generated = generateDartContract(_desk(), _options);
      final output = await runDart('''
$generated
T answer<T>(RpcCall<T> call, Object? json) => call.decode(json);
void main() {
  const input = BookRoomInput(room: 'r', guests: 1, mood: DeskActionMood.calm);
  final Booking booking = answer(input.call, {'reference': 'B1', 'guests': 2});
  final String day = answer(DeskRpc.openingDay(), '2026-01-01');
  final Object? untyped = answer(const CloseDeskInput().call, {'any': 1});
  print([booking.reference, booking.guests, day, untyped]);
  final Rooms rooms = answer(const AskFreeRoomsInput(day: 'd').call, {'cards': []});
  print(rooms.cards);
  String describe(Card card) => switch (card) {
    RoomCard(:final name, :final seats) => '\$name \$seats',
    NoticeCard(:final text) => text,
    CardUnknown(:final json, :final error) => '\${json['type']} \${error == null ? 'new' : 'broken'}',
  };
  print(decodeCards({'cards': [
    {'type': 'group', 'children': [{'type': 'room', 'name': 'Oak', 'seats': 4}]},
    {'type': 'tabs', 'tabs': [{'cards': [{'type': 'notice', 'text': 'Closed'}]}]},
    {'type': 'room', 'name': 'Elm'},
  ]}).map(describe).join('; '));
  print([DeskError.fromBody({'hint': 'room_taken'}), DeskError.roomTaken.status, DeskError.fromBody({'hint': 'later'}), DeskError.fromBody(null)]);
  try {
    answer(input.call, {'reference': 'B1'});
  } on FormatException catch (error) {
    print(error.message);
  }
}
''');
      expect(const LineSplitter().convert(output.trim()), [
        '[B1, 2, 2026-01-01, {any: 1}]',
        '[]',
        'group new; Oak 4; tabs new; Closed; room broken',
        '[DeskError.roomTaken, 409, null, null]',
        'Expected Booking.guests to be a representable integer',
      ]);
    },
  );

  group('a refused call', () {
    const booking = {
      'p_do': 'book_room',
      'p_with': {
        'version': 'v1',
        'room': '6f1c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f',
        'guests': 1,
        'mood': 'calm',
      },
    };
    Future<ContractTransport> refuse(
      int status,
      Map<String, Object?> body, {
      Map<String, dynamic> request = booking,
      Map<String, dynamic>? contract,
    }) async {
      final transport = ContractMockTransport(
        DbContract.fromJson(encodeSnapshot(contract ?? _desk()), _options),
        (_) async => http.Response(jsonEncode(body), status),
      );
      try {
        final response = await transport.post(
          Uri.parse('http://desk.test/rpc/act'),
          body: jsonEncode(request),
        );
        expect(response.statusCode, status);
        expect(jsonDecode(response.body), body);
      } on FormatException {
        // Kept by the transport.
      }
      return transport;
    }

    Map<String, Object?> error(String? hint) => {
      'code': 'PT409',
      'message': 'Text for people',
      'hint': hint,
    };

    test(
      'may only be a common one when every operation must declare its own',
      () {
        DbContract strict({Map<String, dynamic>? infrastructure}) =>
            DbContract.fromJson(
              encodeSnapshot(_desk()),
              ContractOptions.fromJson({
                ..._read('options.json'),
                'errors': {
                  'enumName': 'DeskError',
                  'requireDeclared': true,
                  'infrastructure': ?infrastructure,
                },
              }),
            );
        String? answer(
          DbContract contract,
          int status,
          Map<String, dynamic> body,
        ) => contract.validateError(
          'opening_day',
          <String, dynamic>{},
          status,
          body,
        );
        answer(strict(), 401, error('sign_in'));
        for (final body in [
          error('room_taken'),
          {'code': 'PT409', 'message': 'No code', 'hint': null},
          {'code': '42501', 'message': 'Denied', 'hint': null},
        ]) {
          expect(() => answer(strict(), 409, body), throwsFormatException);
        }
        answer(
          strict(
            infrastructure: {
              '42501': [403],
            },
          ),
          403,
          {'code': '42501', 'message': 'Denied', 'hint': null},
        );
      },
    );

    test('may answer with a declared or a common error', () async {
      final declared = await refuse(409, error('room_taken'));
      declared.verify();
      expect(declared.mockExercised, {'act.book_room!room_taken'});
      expect(declared.exercised, isEmpty);
      (await refuse(401, error('sign_in'))).verify();
    });

    for (final (name, status, hint, message) in [
      ('another error', 404, 'closed_day', 'undeclared error closed_day'),
      (
        'an error nobody declared',
        409,
        'surprise',
        'undeclared error surprise',
      ),
      ('no error', 409, null, 'undeclared error null'),
      ('another status', 422, 'room_taken', 'instead of 409'),
    ]) {
      test('may not answer with $name', () async {
        final transport = await refuse(status, error(hint));
        expect(transport.violations.single.message, contains(message));
      });
    }

    test('is checked for a failure of the server too', () async {
      final contract = _desk();
      contract['errors']['busy'] = {'status': 503};
      contract['actions']['book_room']['errors'] = [
        'busy',
        'room_taken',
        'too_many_guests',
      ];
      Future<ContractTransport> answer(int status, String? hint) =>
          refuse(status, error(hint), contract: contract);
      final declared = await answer(503, 'busy');
      declared.verify();
      expect(declared.mockExercised, {'act.book_room!busy'});
      for (final (status, hint, message) in [
        (503, 'surprise', 'undeclared error surprise'),
        (500, null, 'undeclared error null'),
        (503, 'room_taken', 'instead of 409'),
        (599, 'busy', 'instead of 503'),
      ]) {
        final transport = await answer(status, hint);
        expect(transport.violations.single.message, contains(message));
      }
    });

    test('that declares nothing is only checked for its status', () async {
      const request = {
        'p_do': 'rate_room',
        'p_with': {'mood': 'calm'},
      };
      (await refuse(409, error('surprise'), request: request)).verify();
      expect(
        (await refuse(400, error('room_taken'), request: request)).violations,
        hasLength(1),
      );
    });

    test(
      'requires an opt-in to forward non-PostgREST gateway errors',
      () async {
        final contract = DbContract.fromJson(encodeSnapshot(_desk()), _options);
        final uri = Uri.parse('http://desk.test/rpc/act');
        Future<void> check(
          int status,
          String body, {
          bool allowed = false,
          String? violation,
        }) async {
          final transport = ContractMockTransport(
            contract,
            (_) async => http.Response(body, status),
            allowedGatewayStatuses: allowed ? {status} : {},
          );
          addTearDown(transport.close);
          final outcome = transport.post(uri, body: jsonEncode(booking));
          if (violation == null) {
            final response = await outcome;
            expect(response.statusCode, status);
            expect(response.body, body);
            transport.verify();
          } else {
            await expectLater(outcome, throwsFormatException);
            expect(transport.violations.single.message, contains(violation));
            expect(transport.verify, throwsStateError);
          }
          expect(transport.mockExercised, isEmpty);
        }

        for (final (status, body) in [
          (502, 'Bad Gateway'),
          (404, '{"code": 404, "message": "Wrong route"}'),
          (429, '{"error": "Slow down"}'),
          (503, ''),
        ]) {
          await check(
            status,
            body,
            violation: 'HTTP $status without a PostgREST error body',
          );
          await check(status, body, allowed: true);
        }
        await check(
          502,
          jsonEncode(error('undeclared')),
          allowed: true,
          violation: 'undeclared error',
        );
      },
    );

    test('lists what a live test has to exercise', () {
      expect(
        DbContract.fromJson(encodeSnapshot(_desk()), _options).declaredErrors,
        {
          '*!sign_in',
          'act.book_room!room_taken',
          'act.book_room!too_many_guests',
          'ask.free_rooms!closed_day',
        },
      );
    });
  });

  group('error declarations are refused:', () {
    for (final (name, change, message) in [
      (
        'an unknown error',
        (Map<String, dynamic> desk) =>
            desk['operationErrors']['opening_day'] = ['missing'],
        'Unknown error missing',
      ),
      (
        'an unused error',
        (Map<String, dynamic> desk) =>
            desk['errors']['spare'] = {'status': 409},
        'Unused error spare',
      ),
      (
        'a status that is no failure',
        (Map<String, dynamic> desk) =>
            desk['errors']['sign_in'] = {'status': 200},
        'sign_in needs an HTTP status',
      ),
      (
        'an unknown operation',
        (Map<String, dynamic> desk) =>
            desk['operationErrors']['act.fly'] = ['sign_in'],
        'unknown operation act.fly',
      ),
      (
        'two declarations',
        (Map<String, dynamic> desk) =>
            desk['operationErrors']['act.book_room'] = ['room_taken'],
        'declared twice',
      ),
    ]) {
      test(name, () {
        final desk =
            jsonDecode(encodeSnapshot(_desk())) as Map<String, dynamic>;
        change(desk);
        expect(
          () => generateDartContract(desk, _options),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains(message),
            ),
          ),
        );
      });
    }
  });

  group('configuration mistakes are refused:', () {
    ContractOptions changed(int index, Map<String, dynamic> change) {
      final json = _read('options.json');
      final dispatchers = [...json['dispatchers'] as List];
      dispatchers[index] = <String, dynamic>{
        ...dispatchers[index] as Map<String, dynamic>,
        ...change,
      };
      return ContractOptions.fromJson({...json, 'dispatchers': dispatchers});
    }

    for (final (name, options, message) in [
      (
        'two dispatchers that share a class',
        changed(1, {'inputPrefix': ''}),
        'CloseDeskInput',
      ),
      (
        'an unknown RPC',
        changed(0, {'rpc': 'missing'}),
        'Unknown dispatcher RPC missing',
      ),
      (
        'the same RPC twice',
        changed(1, {'rpc': 'act'}),
        'Duplicate dispatcher RPC act',
      ),
      ('an argument nobody supplies', changed(0, {'input': 'other'}), 'p_with'),
    ]) {
      test(name, () {
        expect(
          () => generateDartContract(_desk(), options),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains(message),
            ),
          ),
        );
      });
    }

    for (final (name, first, second) in [
      ('two decoders of one name', 'decodeAction', 'decode_action'),
      ('a decoder named like that of the nodes', 'decodeAction', 'decodeCards'),
    ]) {
      test(name, () {
        final json = _read('options.json');
        final [act, ask] = (json['dispatchers'] as List).cast<Map>();
        expect(
          () => generateDartContract(
            _desk(),
            ContractOptions.fromJson({
              ...json,
              'dispatchers': [
                <String, dynamic>{...act, 'decoder': first},
                <String, dynamic>{...ask, 'decoder': second},
              ],
            }),
          ),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains(second == 'decodeCards' ? second : 'decodeAction'),
            ),
          ),
        );
      });
    }

    test('an unsafe SQL name', () {
      expect(
        () => actionSnapshotSql(const ActionSource.table('a; drop table b')),
        throwsFormatException,
      );
    });
  });

  group('coverage', () {
    test('names what each operation does not declare', () {
      final gaps = contractGaps(_desk(), _options);
      expect(gaps.keys, isNot(contains('opening_day')));
      expect(gaps.keys, isNot(contains('act.book_room')));
      expect(gaps['act.close_desk'], {'output': 'No response is declared.'});
      expect(gaps['act.rate_room'], {
        'output': 'No response is declared.',
        'errors': 'No errors are declared.',
      });
      expect(gaps['act.free_text']!['input'], contains('undeclared fields'));
      expect(gaps['act.pay']!['input'], contains('Unsupported alternatives'));
      expect(gaps['act.undescribed']!['input'], contains('No input schema'));
      expect(gaps['raw']!['input'], 'Untyped JSON in p_filter.');
    });

    test('does not depend on the names of classes nobody generates', () {
      final json = _read('options.json');
      final untyped = ContractOptions.fromJson({
        ...json,
        'dispatchers': [
          for (final config in json['dispatchers'] as List)
            <String, dynamic>{
              for (final entry in (config as Map<String, dynamic>).entries)
                if (!entry.key.startsWith('input') || entry.key == 'input')
                  entry.key: entry.value,
            },
        ],
      });
      Map<String, String?> inputs(
        Map<String, dynamic> contract,
        ContractOptions options,
      ) => contractGaps(
        contract,
        options,
      ).map((id, gaps) => MapEntry(id, gaps['input']));
      expect(inputs(_desk(), untyped), inputs(_desk(), _options));

      // Two classes of one input would share the name RateRoomInputB.
      final contract = _desk();
      contract['actions']['rate_room']['schema'] = {
        'type': 'object',
        'additionalProperties': false,
        'properties': {
          'b': {'type': 'object', 'properties': <String, dynamic>{}},
          'c': {r'$ref': '#/definitions/rate_room_input_b'},
        },
        'definitions': {
          'rate_room_input_b': {
            'type': 'object',
            'properties': <String, dynamic>{},
          },
        },
      };
      generateDartContract(contract, untyped);
      expect(
        inputs(contract, untyped)['act.rate_room'],
        contains('RateRoomInputB'),
      );
    });

    test('counts a declared response, for one action or all of them', () {
      Map<String, dynamic> declared(String key) {
        final desk = _desk({key: 'Reply'});
        (desk['schemas'] as Map)['Reply'] = {
          'type': 'object',
          'properties': <String, dynamic>{},
        };
        return desk;
      }

      expect(
        contractGaps(
          declared('act.rate_room'),
          _options,
        )['act.rate_room']!.keys,
        ['errors'],
      );
      expect(
        contractGaps(declared('ask'), _options)['ask.close_desk']!.keys,
        isNot(contains('output')),
      );
    });

    late Directory directory;
    late File file;
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('coverage-');
      file = File('${directory.path}/gaps.json');
    });
    tearDown(() => directory.delete(recursive: true));
    const gaps = {
      'act.pay': {'input': 'Unsupported.', 'output': 'None.'},
    };
    Map<String, dynamic> written() =>
        jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;

    Map<String, Object> waivers(Map<String, Map<String, String>> gaps) => {
      for (final entry in gaps.entries)
        entry.key: {
          for (final aspect in entry.value.entries)
            aspect.key: {'gap': aspect.value, 'reason': aspect.value},
        },
    };

    test('starts from what is missing today', () async {
      expect(await syncCoverageFile(file, gaps, update: false), isFalse);
      expect(await syncCoverageFile(file, gaps, update: true), isTrue);
      expect(await syncCoverageFile(file, gaps, update: false), isTrue);
    });

    test('refuses a new operation, also while updating', () async {
      await syncCoverageFile(file, gaps, update: true);
      final more = {
        ...gaps,
        'act.refund': {'output': 'None.'},
      };
      expect(await syncCoverageFile(file, more, update: false), isFalse);
      expect(await syncCoverageFile(file, more, update: true), isFalse);
      expect(written()['gaps'], waivers(gaps));
    });

    test('refuses a gap that is listed without a reason', () async {
      file.writeAsStringSync(
        jsonEncode({
          'aspects': ['input', 'output'],
          'gaps': {
            'act.pay': {'input': ' ', 'output': 'None.'},
          },
        }),
      );
      expect(await syncCoverageFile(file, gaps, update: false), isFalse);
    });

    test('starts with a new aspect once', () async {
      await syncCoverageFile(file, gaps, update: true);
      final more = {
        'act.pay': {...gaps['act.pay']!, 'errors': 'Unknown.'},
      };
      const aspects = {'input', 'output', 'errors'};
      Future<bool> sync(Map<String, Map<String, String>> gaps, bool update) =>
          syncCoverageFile(file, gaps, update: update, aspects: aspects);
      expect(await sync(more, false), isFalse);
      expect(await sync(more, true), isTrue);
      expect(await sync(more, false), isTrue);
      final next = {
        ...more,
        'act.refund': {'errors': 'Unknown.'},
      };
      expect(await sync(next, true), isFalse);
      expect(written()['gaps'], waivers(more));
    });

    test(
      'does not waive a different gap for an already waived aspect',
      () async {
        await syncCoverageFile(file, gaps, update: true);
        final before = file.readAsStringSync();
        const different = {
          'act.pay': {'input': 'A different issue.'},
        };
        expect(await syncCoverageFile(file, different, update: false), isFalse);
        expect(await syncCoverageFile(file, different, update: true), isFalse);
        expect(file.readAsStringSync(), before);
      },
    );

    test('drops a closed gap, and keeps the reason of another', () async {
      file.writeAsStringSync(
        jsonEncode({
          'aspects': ['input', 'output'],
          'gaps': {
            'act.pay': {
              'input': {'gap': 'Unsupported.', 'reason': 'Waits for unions.'},
              'output': 'None.',
            },
          },
        }),
      );
      const fewer = {
        'act.pay': {'input': 'Unsupported.'},
      };
      expect(await syncCoverageFile(file, fewer, update: false), isFalse);
      expect(await syncCoverageFile(file, fewer, update: true), isTrue);
      expect(written()['gaps'], {
        'act.pay': {
          'input': {'gap': 'Unsupported.', 'reason': 'Waits for unions.'},
        },
      });
    });
  });
}
