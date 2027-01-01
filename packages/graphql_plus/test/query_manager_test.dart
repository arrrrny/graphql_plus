import 'dart:async';

import 'package:gql/language.dart';
import 'package:graphql_plus/graphql_plus.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  late MockLink link;
  late GraphQLClient client;

  setUp(() {
    link = MockLink();

    client = GraphQLClient(
      cache: getTestCache(),
      link: link,
    );
  });

  group('QueryManager', () {
    test("Can refetch", () {
      final response = Response(
        data: <String, dynamic>{
          'fetchPerson': null,
        },
        response: {},
      );
      when(
        link.request(any),
      ).thenAnswer(
        (_) => Stream.fromIterable(
          [response],
        ),
      );

      final observable = client.watchQuery(
        WatchQueryOptions<String?>(
          document: parseString("""{ fetchPerson { name } }"""),
          parserFn: (data) => data['fetchPerson']?['name'] as String?,
        ),
      );
      client.queryManager.refetchQuery<dynamic>(observable.queryId);
    });

    // Regression test for https://github.com/zino-hofmann/graphql-flutter/issues/1525
    //
    // When a request times out and the underlying link later delivers a
    // successful response, the late event must be ignored rather than
    // completing the already-settled completer (which used to throw an
    // uncaught "Bad state: Future already completed").
    test(
      "late response after queryRequestTimeout does not crash",
      () async {
        final controller = StreamController<Response>();
        when(
          link.request(any),
        ).thenAnswer((_) => controller.stream);

        final timeoutClient = GraphQLClient(
          cache: getTestCache(),
          link: link,
          queryRequestTimeout: const Duration(milliseconds: 50),
        );

        // The request never emits before the timeout fires.
        final result = await timeoutClient.query(
          QueryOptions<dynamic>(
            document: parseString("{ fetchPerson { name } }"),
          ),
        );

        expect(result.hasException, isTrue);
        expect(result.exception!.linkException, isA<UnknownException>());
        expect(
          (result.exception!.linkException as UnknownException)
              .originalException,
          isA<TimeoutException>(),
        );

        // The real response arrives after the timeout already settled the
        // request. This must not throw an uncaught error.
        controller.add(
          Response(
            data: <String, dynamic>{
              'fetchPerson': <String, dynamic>{'name': 'late'},
            },
            response: <String, dynamic>{},
          ),
        );
        await controller.close();

        // Pump the event loop so any late delivery would surface here.
        await Future<void>.delayed(const Duration(milliseconds: 20));
      },
    );
  });

  group('shared Request with distinct TParsed (issue #83)', () {
    const String getValueQuery = 'query GetValue { value }';

    test(
        'eager: two watchQuery on one Request with <String>/<int> resolve without TypeError, each with its own parserFn',
        () async {
      final doc = parseString(getValueQuery);
      when(link.request(any)).thenAnswer(
        (_) => Stream.fromIterable([
          Response(data: <String, dynamic>{'value': 42}, response: {}),
        ]),
      );

      // <String> watcher first: registers the Request and populates the cache
      // with the raw data, and holds a QueryResult<String> for that Request.
      final stringObs = client.watchQuery<String>(
        WatchQueryOptions<String>(
          document: doc,
          parserFn: (data) => (data['value'] as num).toString(),
          fetchResults: true,
          eagerlyFetchResults: false,
        ),
      );
      final stringResult = await stringObs.stream
          .firstWhere((r) => !r.isLoading && !r.hasException)
          .timeout(const Duration(seconds: 5));
      expect(stringResult.parsedData, '42');

      // <int> watcher on the SAME Request (same parsed document). Its eager
      // cache reuse must not throw a TypeError and must re-parse the cached
      // raw data with its OWN parserFn -> 42 (int) sourced from the cache,
      // not the <String> parserFn and not a silent network re-fetch.
      final intObs = client.watchQuery<int>(
        WatchQueryOptions<int>(
          document: doc,
          parserFn: (data) => data['value'] as int,
          fetchResults: true,
          eagerlyFetchResults: false,
        ),
      );
      final intResult = await intObs.stream
          .firstWhere((r) => !r.isLoading && !r.hasException)
          .timeout(const Duration(seconds: 5));
      expect(intResult.source, QueryResultSource.cache,
          reason:
              'eager cache reuse re-parsed with the int parserFn; before the '
              'fix the unchecked cast to QueryResult<int> throws and the first '
              'clean result is the network re-fetch (source network)');
      expect(intResult.parsedData, 42);
      expect(intResult.hasException, isFalse);

      await stringObs.close();
      await intObs.close();
    });

    test(
        'rebroadcast: a cache write gives each watcher its own TParsed/parserFn',
        () async {
      final doc = parseString(getValueQuery);
      when(link.request(any)).thenAnswer(
        (_) => Stream.fromIterable([
          Response(data: <String, dynamic>{'value': 42}, response: {}),
        ]),
      );

      // networkOnly for the initial resolve so the eager cache-reuse path is
      // out of the way; the REBROADCAST path (writeQuery) is what is under test.
      final stringObs = client.watchQuery<String>(
        WatchQueryOptions<String>(
          document: doc,
          parserFn: (data) => (data['value'] as num).toString(),
          fetchResults: true,
          eagerlyFetchResults: false,
          fetchPolicy: FetchPolicy.networkOnly,
        ),
      );
      final intObs = client.watchQuery<int>(
        WatchQueryOptions<int>(
          document: doc,
          parserFn: (data) => data['value'] as int,
          fetchResults: true,
          eagerlyFetchResults: false,
          fetchPolicy: FetchPolicy.networkOnly,
        ),
      );

      // Collect every concrete emission per watcher. An automatic rebroadcast
      // can fire before the explicit writeQuery rebroadcast, so wait for the
      // post-write value instead of assuming an emission index.
      final stringEmissions = <QueryResult<String>>[];
      final intEmissions = <QueryResult<int>>[];
      final stringSub = stringObs.stream.listen((r) {
        if (!r.isLoading && !r.hasException) stringEmissions.add(r);
      });
      final intSub = intObs.stream.listen((r) {
        if (!r.isLoading && !r.hasException) intEmissions.add(r);
      });

      Future<void> until(bool Function() cond, String what) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!cond()) {
          if (DateTime.now().isAfter(deadline)) {
            fail('Timed out waiting for $what. '
                'string=${stringEmissions.map((e) => e.parsedData).toList()} '
                'int=${intEmissions.map((e) => e.parsedData).toList()}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      await until(
        () => stringEmissions.isNotEmpty && intEmissions.isNotEmpty,
        'initial results',
      );
      expect(stringEmissions.first.parsedData, '42');
      expect(intEmissions.first.parsedData, 42);

      // update the shared cache and broadcast -> maybeRebroadcastQueriesAsync
      client.writeQuery(
        stringObs.options.asRequest,
        data: <String, dynamic>{'value': 99},
      );

      // Each watcher must receive a rebroadcast carrying the new data parsed
      // with its OWN parserFn: <String> -> '99' (String), <int> -> 99 (int).
      // Before the fix the second watcher is handed the first watcher's cached
      // QueryResult (built with the <String> parserFn, yielding '99' as a
      // String) or a stale value, never 99 as an int.
      await until(
        () =>
            stringEmissions.any((e) => e.parsedData == '99') &&
            intEmissions.any((e) => e.parsedData == 99 && e.parsedData is int),
        'rebroadcast to 99 with each parserFn',
      );

      final stringRe = stringEmissions.lastWhere((e) => e.parsedData == '99');
      final intRe = intEmissions
          .lastWhere((e) => e.parsedData == 99 && e.parsedData is int);
      expect(stringRe.parsedData, '99');
      expect(intRe.parsedData, 99);
      expect(intRe.parsedData, isA<int>());

      await stringSub.cancel();
      await intSub.cancel();
      await stringObs.close();
      await intObs.close();
    });
  });
}
