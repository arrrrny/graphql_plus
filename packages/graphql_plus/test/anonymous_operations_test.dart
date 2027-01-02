import 'dart:io';

import 'package:gql/ast.dart';
import 'package:gql/language.dart';
import 'package:test/test.dart';
import 'package:mockito/mockito.dart';

import 'package:graphql_plus/graphql_plus.dart';

import './helpers.dart';

void main() {
  const String readRepositories = r'''{
    viewer {
      repositories(last: 42) {
        nodes {
          __typename
          id
          name
          viewerHasStarred
        }
      }
    }
  }
''';

  const String addStar = r'''mutation {
    action: addStar(input: {starrableId: "some_repo"}) {
      starrable {
        viewerHasStarred
      }
    }
  }
''';

  late MockLink link;
  late GraphQLClient graphQLClientClient;

  group('simple json', () {
    setUp(() {
      link = MockLink();

      graphQLClientClient = GraphQLClient(
        cache: getTestCache(),
        link: link,
      );
    });

    group('query', () {
      test('successful query', () async {
        final WatchQueryOptions _options = WatchQueryOptions(
          document: parseString(readRepositories),
          variables: <String, dynamic>{},
        );

        when(
          link.request(any),
        ).thenAnswer(
          (_) => Stream.fromIterable(
            [
              Response(
                data: <String, dynamic>{
                  'viewer': {
                    'repositories': {
                      'nodes': [
                        {
                          '__typename': 'Repository',
                          'id': 'MDEwOlJlcG9zaXRvcnkyNDgzOTQ3NA==',
                          'name': 'pq',
                          'viewerHasStarred': false,
                        },
                        {
                          '__typename': 'Repository',
                          'id': 'MDEwOlJlcG9zaXRvcnkzMjkyNDQ0Mw==',
                          'name': 'go-evercookie',
                          'viewerHasStarred': false,
                        },
                        {
                          '__typename': 'Repository',
                          'id': 'MDEwOlJlcG9zaXRvcnkzNTA0NjgyNA==',
                          'name': 'watchbot',
                          'viewerHasStarred': false,
                        },
                      ],
                    },
                  },
                },
                response: {},
              ),
            ],
          ),
        );

        final QueryResult r = await graphQLClientClient.query(_options);

        verify(
          link.request(
            Request(
              operation: Operation(
                document: parseString(readRepositories),
                operationName: null,
              ),
              variables: <String, dynamic>{},
              context: Context(),
            ),
          ),
        );

        expect(r.exception, isNull);
        expect(r.data, isNotNull);
        final List<Map<String, dynamic>> nodes =
            (r.data!['viewer']['repositories']['nodes'] as List<dynamic>)
                .cast<Map<String, dynamic>>();
        expect(nodes, hasLength(3));
        expect(nodes[0]['id'], 'MDEwOlJlcG9zaXRvcnkyNDgzOTQ3NA==');
        expect(nodes[1]['name'], 'go-evercookie');
        expect(nodes[2]['viewerHasStarred'], false);
        return;
      });
//    test('failed query because of network', {});
//    test('failed query because of because of error response', {});
//    test('failed query because of because of invalid response', () {
//      String responseBody =
//          '{\"message\":\"Bad credentials\",\"documentation_url\":\"https://developer.github.com/v4\"}';
//      int responseCode = 401;
//    });
//    test('partially success query with some errors', {});
    });
    group('mutation', () {
      test('successful mutation', () async {
        final MutationOptions _options = MutationOptions(
          document: parseString(addStar),
        );

        when(
          link.request(any),
        ).thenAnswer(
          (_) => Stream.fromIterable(
            [
              Response(
                data: <String, dynamic>{
                  'action': {
                    'starrable': {
                      'viewerHasStarred': true,
                    },
                  },
                },
                response: {},
              ),
            ],
          ),
        );

        final QueryResult response = await graphQLClientClient.mutate(_options);

        verify(
          link.request(
            Request(
              operation: Operation(
                document: parseString(addStar),
              ),
              variables: {},
              context: Context(),
            ),
          ),
        );

        expect(response.exception, isNull);
        expect(response.data, isNotNull);
        final bool? viewerHasStarred =
            response.data!['action']['starrable']['viewerHasStarred'] as bool?;
        expect(viewerHasStarred, true);
      });
    });
  });

  group('multi-operation documents with an anonymous operation', () {
    // Regression for #87: the four operationName filters force-unwrapped
    // `node.name!` and threw a null-check error on the anonymous definition.
    const String multiOpSource = 'query { a } mutation Named { b }';

    late HttpServer server;
    late String serverUrl;
    final List<String> methods = [];

    setUp(() async {
      methods.clear();
      server = await HttpServer.bind('127.0.0.1', 0);
      serverUrl = 'http://127.0.0.1:${server.port}/graphql';
      server.listen((request) async {
        methods.add(request.method);
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"data": {"ok": true}}');
        await request.response.close();
      });
    });

    tearDown(() => server.close(force: true));

    Request _multiOpRequest() => Request(
          operation: Operation(
            document: parseString(multiOpSource),
            operationName: 'Named',
          ),
          variables: <String, dynamic>{},
          context: Context(),
        );

    test('QueryOptions.type picks the named mutation without throwing', () {
      final options = QueryOptions(
        document: parseString(multiOpSource),
        operationName: 'Named',
      );

      expect(options.type, OperationType.mutation);
    });

    test('Request.type picks the named mutation without throwing', () {
      final request = _multiOpRequest();

      expect(request.type, OperationType.mutation);
    });

    test(
      'CancellableHttpLink with useGETForQueries POSTs the named mutation',
      () async {
        final link = CancellableHttpLink(serverUrl, useGETForQueries: true);
        final responses = await link.request(_multiOpRequest()).toList();

        expect(methods, ['POST']);
        expect(responses, hasLength(1));
        expect(responses.single.data, {'ok': true});
        await link.dispose();
      },
    );

    test(
      'DioLink with useGETForQueries POSTs the named mutation',
      () async {
        final link = DioLink(serverUrl, useGETForQueries: true);
        final responses = await link.request(_multiOpRequest()).toList();

        expect(methods, ['POST']);
        expect(responses, hasLength(1));
        expect(responses.single.data, {'ok': true});
        await link.dispose();
      },
    );
  });
}
