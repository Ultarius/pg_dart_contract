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
    }) async {
      final transport = ContractMockTransport(
        DbContract.fromJson(encodeSnapshot(_desk()), _options),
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

    test('may answer with a declared or a common error', () async {
      final declared = await refuse(409, error('room_taken'));
      declared.verify();
      expect(declared.exercised, {'act.book_room!room_taken'});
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

    test('by a proxy is not an error of the database', () async {
      (await refuse(429, {'error': 'slow down'})).verify();
    });

    test('lists what a live test has to exercise', () {
      expect(
        DbContract.fromJson(encodeSnapshot(_desk()), _options).declaredErrors,
        {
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
      expect(written()['gaps'], gaps);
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
      expect(written()['gaps'], more);
    });

    test('drops a closed gap, and keeps the reason of another', () async {
      file.writeAsStringSync(
        jsonEncode({
          'aspects': ['input', 'output'],
          'gaps': {
            'act.pay': {'input': 'Waits for unions.', 'output': 'None.'},
          },
        }),
      );
      const fewer = {
        'act.pay': {'input': 'Unsupported.'},
      };
      expect(await syncCoverageFile(file, fewer, update: false), isFalse);
      expect(await syncCoverageFile(file, fewer, update: true), isTrue);
      expect(written()['gaps'], {
        'act.pay': {'input': 'Waits for unions.'},
      });
    });
  });
}
