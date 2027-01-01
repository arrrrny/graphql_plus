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

  group('Cancellation', () {
    test('query can be cancelled with CancellationToken', () async {
      final cancellationToken = CancellationToken();

      when(link.request(any)).thenAnswer(
        (_) => Stream.fromFuture(
          Future.delayed(
            Duration(milliseconds: 500),
            () => Response(
              data: <String, dynamic>{'test': 'data'},
              response: {},
            ),
          ),
        ),
      );

      final resultFuture = client.query(
        QueryOptions(
          document: parseString('query { test }'),
          fetchPolicy: FetchPolicy.networkOnly,
          cancellationToken: cancellationToken,
        ),
      );

      // Cancel after a short delay
      await Future<void>.delayed(Duration(milliseconds: 10));
      cancellationToken.cancel();

      final result = await resultFuture;
      expect(result.hasException, isTrue);
      expect(result.exception, isA<OperationException>());
      expect(result.exception!.linkException, isA<CancelledException>());

      cancellationToken.dispose();
    });

    test('queryCancellable returns CancellableOperation', () async {
      when(link.request(any)).thenAnswer(
        (_) => Stream.fromFuture(
          Future.delayed(
            Duration(milliseconds: 500),
            () => Response(
              data: <String, dynamic>{'test': 'data'},
              response: {},
            ),
          ),
        ),
      );

      final operation = client.queryCancellable(
        QueryOptions(
          document: parseString('query { test }'),
          fetchPolicy: FetchPolicy.networkOnly,
        ),
      );

      expect(operation, isA<CancellableOperation<QueryResult>>());
      expect(operation.cancellationToken, isA<CancellationToken>());

      // Cancel after a short delay
      await Future<void>.delayed(Duration(milliseconds: 10));
      operation.cancel();

      final result = await operation.result;
      expect(result.hasException, isTrue);
      expect(result.exception, isA<OperationException>());
      expect(result.exception!.linkException, isA<CancelledException>());
    });

    test('mutation can be cancelled with CancellationToken', () async {
      final cancellationToken = CancellationToken();

      when(link.request(any)).thenAnswer(
        (_) => Stream.fromFuture(
          Future.delayed(
            Duration(milliseconds: 500),
            () => Response(
              data: <String, dynamic>{
                'createItem': {'id': '1'}
              },
              response: {},
            ),
          ),
        ),
      );

      final resultFuture = client.mutate(
        MutationOptions(
          document: parseString('mutation { createItem { id } }'),
          cancellationToken: cancellationToken,
        ),
      );

      // Cancel after a short delay
      await Future<void>.delayed(Duration(milliseconds: 10));
      cancellationToken.cancel();

      final result = await resultFuture;
      expect(result.hasException, isTrue);
      expect(result.exception, isA<OperationException>());
      expect(result.exception!.linkException, isA<CancelledException>());

      cancellationToken.dispose();
    });

    test('mutateCancellable returns CancellableOperation', () async {
      when(link.request(any)).thenAnswer(
        (_) => Stream.fromFuture(
          Future.delayed(
            Duration(milliseconds: 500),
            () => Response(
              data: <String, dynamic>{
                'createItem': {'id': '1'}
              },
              response: {},
            ),
          ),
        ),
      );

      final operation = client.mutateCancellable(
        MutationOptions(
          document: parseString('mutation { createItem { id } }'),
        ),
      );

      expect(operation, isA<CancellableOperation<QueryResult>>());
      expect(operation.cancellationToken, isA<CancellationToken>());

      // Cancel after a short delay
      await Future<void>.delayed(Duration(milliseconds: 10));
      operation.cancel();

      final result = await operation.result;
      expect(result.hasException, isTrue);
      expect(result.exception, isA<OperationException>());
      expect(result.exception!.linkException, isA<CancelledException>());
    });

    test('completed query is not affected by late cancellation', () async {
      final cancellationToken = CancellationToken();

      when(link.request(any)).thenAnswer(
        (_) => Stream.fromIterable([
          Response(
            data: <String, dynamic>{'test': 'data'},
            response: {},
          ),
        ]),
      );

      final result = await client.query(
        QueryOptions(
          document: parseString('query { test }'),
          cancellationToken: cancellationToken,
        ),
      );

      // Cancel after completion should not affect the result
      cancellationToken.cancel();

      expect(result.data, equals({'test': 'data'}));
      expect(result.hasException, isFalse);

      cancellationToken.dispose();
    });

    test('CancellationToken.isCancelled returns correct state', () {
      final token = CancellationToken();

      expect(token.isCancelled, isFalse);

      token.cancel();

      expect(token.isCancelled, isTrue);

      token.dispose();
    });

    test('cancelling already cancelled token has no effect', () {
      final token = CancellationToken();

      token.cancel();
      expect(token.isCancelled, isTrue);

      // Should not throw
      token.cancel();
      expect(token.isCancelled, isTrue);

      token.dispose();
    });

    test(
        'subscribe with a pre-cancelled token emits CancelledException without linking',
        () async {
      final cancellationToken = CancellationToken();
      cancellationToken.cancel();

      when(link.request(any)).thenAnswer(
        (_) => Stream.value(
          Response(data: <String, dynamic>{'test': 'data'}, response: {}),
        ),
      );

      final results = await client
          .subscribe(
            SubscriptionOptions(
              document: parseString('subscription { test }'),
              fetchPolicy: FetchPolicy.networkOnly,
              cancellationToken: cancellationToken,
            ),
          )
          .toList();

      expect(results, hasLength(1));
      expect(results.single.hasException, isTrue);
      expect(results.single.exception, isA<OperationException>());
      expect(
          results.single.exception!.linkException, isA<CancelledException>());
      // the pre-cancelled short-circuit must never reach the link
      verifyNever(link.request(any));
      cancellationToken.dispose();
    });

    test(
        'subscribe cancelled in-flight emits CancelledException and cancels upstream',
        () async {
      final cancellationToken = CancellationToken();
      final controller = StreamController<Response>();
      when(link.request(any)).thenAnswer((_) => controller.stream);

      final results = <QueryResult>[];
      final done = Completer<void>();
      final subscription = client
          .subscribe(
        SubscriptionOptions(
          document: parseString('subscription { test }'),
          fetchPolicy: FetchPolicy.networkOnly,
          cancellationToken: cancellationToken,
        ),
      )
          .listen(
        results.add,
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );

      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(controller.hasListener, isTrue); // upstream live before cancel

      cancellationToken.cancel();

      await done.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError(
          'subscribe stream did not close after the token was cancelled',
        ),
      );

      expect(results, hasLength(1));
      expect(results.single.hasException, isTrue);
      expect(results.single.exception, isA<OperationException>());
      expect(
          results.single.exception!.linkException, isA<CancelledException>());
      // the upstream link subscription is torn down on cancellation
      expect(controller.hasListener, isFalse);
      await subscription.cancel();
      cancellationToken.dispose();
    });

    test('consumer cancelling the subscription cancels the upstream link',
        () async {
      final cancellationToken = CancellationToken();
      final controller = StreamController<Response>();
      when(link.request(any)).thenAnswer((_) => controller.stream);

      final results = <QueryResult>[];
      final subscription = client
          .subscribe(
            SubscriptionOptions(
              document: parseString('subscription { test }'),
              fetchPolicy: FetchPolicy.networkOnly,
              cancellationToken: cancellationToken,
            ),
          )
          .listen(results.add);

      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(controller.hasListener, isTrue);

      await subscription.cancel();

      await Future<void>.delayed(const Duration(milliseconds: 10));
      // consumer cancel tears down the upstream link subscription
      expect(controller.hasListener, isFalse);

      // a later token fire must not emit into the closed stream
      cancellationToken.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(results, isEmpty);

      cancellationToken.dispose();
    });

    test('cancel after normal completion does not throw', () async {
      when(link.request(any)).thenAnswer(
        (_) => Stream.fromIterable([
          Response(
            data: <String, dynamic>{'test': 'data'},
            response: {},
          ),
        ]),
      );

      final operation = client.queryCancellable(
        QueryOptions(
          document: parseString('query { test }'),
          fetchPolicy: FetchPolicy.networkOnly,
        ),
      );

      final result = await operation.result;
      expect(result.hasException, isFalse);

      // Late cancel after the operation completed and disposed its token
      // must be a no-op, not a StateError.
      expect(() => operation.cancel(), returnsNormally);

      expect(result.hasException, isFalse);
      expect(result.data, equals({'test': 'data'}));
    });

    test('dispose then cancel then dispose does not throw', () {
      final token = CancellationToken();

      token.dispose();

      expect(() => token.cancel(), returnsNormally);
      expect(token.isCancelled, isFalse);
      expect(() => token.dispose(), returnsNormally);
    });
  });
}
