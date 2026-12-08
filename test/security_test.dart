import 'package:pg_dart_contract/project.dart';
import 'package:pg_dart_contract/src/security_policy.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('search_path settings read the way PostgreSQL reads them', () {
    expect(searchPathSchemas('app, pg_temp'), ['app', 'pg_temp']);
    expect(searchPathSchemas('""'), isEmpty);
    expect(searchPathSchemas('"My App", Public,pg_temp'), [
      'My App',
      'public',
      'pg_temp',
    ]);
    expect(searchPathSchemas('"a""b"'), ['a"b']);
    expect(searchPathSchemas(r'"$user", public'), [r'$user', 'public']);
  });

  test('a definer search_path is safe without writable schemas and with '
      'pg_temp last', () {
    const writable = {
      'shared': ['PUBLIC', 'web'],
    };
    expect(searchPathProblems('pg_catalog, pg_temp', writable), isEmpty);
    expect(searchPathProblems('app, pg_temp', writable), isEmpty);
    expect(searchPathProblems('""', writable), isEmpty);
    expect(
      searchPathProblems(null, writable).single,
      contains('has no search_path'),
    );
    expect(
      searchPathProblems('public, pg_temp', writable).single,
      contains('includes public, which every role could write to'),
    );
    expect(
      searchPathProblems('shared, pg_temp', writable).single,
      contains('includes shared, where PUBLIC, web may create objects'),
    );
    expect(
      searchPathProblems('app', writable).single,
      contains('creates are searched first'),
    );
    expect(
      searchPathProblems('pg_temp, app', writable).single,
      contains('searched before the schemas after it'),
    );
    expect(
      searchPathProblems('public', {
        'public': ['PUBLIC'],
      }),
      [contains('where PUBLIC may create'), contains('searched first')],
    );
  });

  group('generation', () {
    ContractProject project(String extra) => ContractProject.parse('''
name: example
api_schema: example
caller_role: visitor
coverage_file: gaps.json
exposed_relations: [example.prices, example.totals, example.ranked]
$extra
''', configPath: 'pg_dart_contract.yaml').single;

    Map<String, dynamic> snapshot() => contract({'type': 'string'})
      ..['actors'] = ['visitor']
      ..['apiRelations'] = {
        'example.prices': {
          'kind': 'view',
          'access': {
            'visitor': ['SELECT'],
          },
          'securityInvoker': true,
          'readsDefinerViews': ['helper.costs'],
        },
        'example.totals': {
          'kind': 'view',
          'access': {
            'visitor': ['SELECT'],
          },
          'securityInvoker': false,
        },
        'example.ranked': {
          'kind': 'materialized view',
          'access': {
            'visitor': ['SELECT'],
          },
        },
      }
      ..['security'] = {
        'definers': {
          'app.pay(integer)': {
            'owner': 'app_owner',
            'searchPath': 'app, pg_temp',
          },
          'app.refund(integer)': {
            'owner': 'postgres',
            'superuserOwner': true,
            'publicExecute': true,
          },
        },
        'writableSchemas': {
          'public': ['PUBLIC'],
        },
        'privilegedRoles': {
          'visitor': ['member of service (BYPASSRLS)'],
        },
      };

    const keys = [
      'definer_view:example.ranked',
      'definer_view:example.totals',
      'definer_view:helper.costs',
      'privileged_role:visitor',
      'public_definer:app.refund(integer)',
      'search_path:app.refund(integer)',
      'superuser_definer:app.refund(integer)',
    ];

    String waivers(String fields, {List<String> names = keys}) => [
      'security_waivers:',
      for (final key in names)
        '  "$key": {reason: Reviewed with the data team.'
            '${fields.isEmpty ? '' : ', $fields'}}',
    ].join('\n');

    Matcher refusal(List<Matcher> parts) => throwsA(
      isA<FormatException>().having(
        (error) => error.message,
        'message',
        allOf(parts),
      ),
    );

    test('refuses what runs with more rights than the caller', () {
      expect(
        () => project('').artifacts(snapshot()),
        refusal([
          contains(
            'definer_view:helper.costs: example.prices reads helper.costs, '
            "which runs with its owner's rights.",
          ),
          contains(
            'definer_view:example.totals: example.totals runs with its '
            "owner's rights",
          ),
          contains(
            'definer_view:example.ranked: example.ranked is a materialized view',
          ),
          contains(
            'search_path:app.refund(integer): app.refund(integer) is SECURITY '
            'DEFINER and has no search_path',
          ),
          contains(
            'superuser_definer:app.refund(integer): app.refund(integer) is '
            'SECURITY DEFINER and owned by superuser postgres',
          ),
          contains(
            'public_definer:app.refund(integer): app.refund(integer) is '
            'SECURITY DEFINER and PUBLIC may run it.',
          ),
          contains(
            'privileged_role:visitor: API role visitor is member of service '
            '(BYPASSRLS)',
          ),
          isNot(contains('app.pay')),
        ]),
      );
    });

    test('accepts reviewed waivers and refuses expired or obsolete ones', () {
      final waived = project(waivers('owner: platform'));
      expect(waived.artifacts(snapshot()), contains(waived.snapshot));

      expect(
        () => project(waivers('')).artifacts(snapshot()),
        refusal([
          contains(
            'privileged_role:visitor: the waiver needs an owner, review tag, '
            'or expiry.',
          ),
        ]),
      );
      expect(
        () => project(waivers('expires: 2000-01-01')).artifacts(snapshot()),
        refusal([
          contains(
            'definer_view:helper.costs: the waiver expired on 2000-01-01.',
          ),
        ]),
      );
      // Turning review fields off for coverage waivers keeps them on here.
      expect(
        () =>
            project('require_waiver_review: false\n${waivers('')}')
                .artifacts(snapshot()),
        refusal([
          contains('the waiver needs an owner, review tag, or expiry.'),
        ]),
      );
      expect(
        () => project(
          'require_waiver_review: false\n${waivers('expires: 2000-01-01')}',
        ).artifacts(snapshot()),
        refusal([contains('the waiver expired on 2000-01-01.')]),
      );
      expect(
        () => project(
          waivers(
            'owner: platform',
            names: [...keys, 'search_path:app.gone()'],
          ),
        ).artifacts(snapshot()),
        refusal([
          contains(
            'search_path:app.gone(): the waiver is obsolete because nothing '
            'needs it.',
          ),
        ]),
      );
    });

    test('require_all_waiver_fields asks for an owner, review and expiry', () {
      expect(
        () => project(
          'require_all_waiver_fields: true\n${waivers('owner: platform')}',
        ).artifacts(snapshot()),
        refusal([
          contains(
            'the waiver needs review, expires under '
            'require_all_waiver_fields.',
          ),
        ]),
      );
      final complete = project(
        'require_all_waiver_fields: true\n'
        '${waivers('owner: platform, review: SEC-12, expires: 2999-12-31')}',
      );
      expect(complete.artifacts(snapshot()), contains(complete.snapshot));
    });

    test('rejects malformed waivers', () {
      for (final invalid in [
        '[definer_view:example.totals]',
        '{definer: {reason: Reviewed.}}',
        '{"search_path:app.f()": reviewed}',
      ]) {
        expect(
          () => project('security_waivers: $invalid'),
          throwsFormatException,
          reason: invalid,
        );
      }
      expect(
        () => project('require_all_waiver_fields: yes please'),
        throwsFormatException,
      );
    });
  });
}
