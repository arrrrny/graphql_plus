import 'package:gql/ast.dart';
import 'package:gql/language.dart';
import 'package:graphql_plus/graphql_plus.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import './helpers.dart';

void main() {
  group('query options', () {
    group('equality', () {
      test('compares content', () {
        final fn = (_d) => null;
        final t1 = QueryOptions(
          variables: {'foo': 'bar'},
          document: parseString('query { bar }'),
          parserFn: fn,
        );
        final t2 = QueryOptions(
          variables: {'foo': 'bar'},
          document: parseString('query { bar }'),
          parserFn: fn,
        );
        final t3 = QueryOptions(
          document: parseString('query { barz }'),
          parserFn: fn,
        );
        expect(t1, equals(t2));
        expect(t1.hashCode, equals(t2.hashCode));
        expect(t1, isNot(equals(t3)));
        expect(t1.hashCode, isNot(equals(t3.hashCode)));
      });
    });
    group('copyWith preserves omitted fields (#86)', () {
      test('Policies.copyWith preserves omitted fetch, error and cacheReread',
          () {
        final policies = Policies(
          fetch: FetchPolicy.networkOnly,
          error: ErrorPolicy.all,
          cacheReread: CacheRereadPolicy.ignoreAll,
        );
        final copy = policies.copyWith(error: ErrorPolicy.ignore);
        expect(copy.fetch, FetchPolicy.networkOnly);
        expect(copy.error, ErrorPolicy.ignore);
        expect(copy.cacheReread, CacheRereadPolicy.ignoreAll);
      });

      test('Policies.copyWith with no arguments is identity', () {
        final policies = Policies(
          fetch: FetchPolicy.cacheOnly,
          error: ErrorPolicy.none,
          cacheReread: CacheRereadPolicy.mergeOptimistic,
        );
        expect(policies.copyWith(), policies);
      });

      test('DefaultPolicies.copyWith preserves omitted policies', () {
        final defaults = DefaultPolicies(
          query: Policies(fetch: FetchPolicy.networkOnly, error: ErrorPolicy.all),
        );
        final copy = defaults.copyWith(
          mutate: Policies(fetch: FetchPolicy.cacheOnly),
        );
        expect(copy.query, defaults.query);
        expect(copy.watchQuery, defaults.watchQuery);
        expect(copy.watchMutation, defaults.watchMutation);
        expect(copy.subscribe, defaults.subscribe);
        expect(copy.mutate.fetch, FetchPolicy.cacheOnly);
      });

      test('QueryOptions.copyWithPolicies preserves onComplete and onError',
          () {
        final options = QueryOptions(
          document: parseString('query { bar }'),
          onComplete: (_) {},
          onError: (_) {},
        );
        final copy = options.copyWithPolicies(
          Policies(fetch: FetchPolicy.networkOnly),
        );
        expect(copy.onComplete, isNotNull);
        expect(copy.onError, isNotNull);
      });

      test('MutationOptions.asWatchQueryOptions preserves optimisticResult',
          () {
        const optimisticResult = <String, dynamic>{'__typename': 'Query'};
        final options = MutationOptions(
          document: parseString('mutation { bar }'),
          optimisticResult: optimisticResult,
        );
        final watch = options.asWatchQueryOptions();
        expect(watch.optimisticResult, same(optimisticResult));
      });

      test('GraphQLClient.copyWith preserves deduplicatePollers', () {
        final client = GraphQLClient(
          cache: getTestCache(),
          link: MockLink(),
          deduplicatePollers: true,
        );
        expect(client.copyWith().queryManager.deduplicatePollers, isTrue);
      });
    });

    group('type getters', () {
      test('on QueryOptions', () {
        final options = QueryOptions(
          document: parseString('query { bar }'),
        );
        expect(options.type, equals(OperationType.query));
        expect(options.isQuery, equals(true));
      });
      test('on MutationOptions', () {
        final options = MutationOptions(
          document: parseString('mutation { bar }'),
        );
        expect(options.type, equals(OperationType.mutation));
        expect(options.isMutation, equals(true));
      });
      test('on SubscriptionOptions', () {
        final options = SubscriptionOptions(
          document: parseString('subscription { bar }'),
        );
        expect(options.type, equals(OperationType.subscription));
        expect(options.isSubscription, equals(true));
      });
    });
    group('gql integration', () {
      test('Options.asRequest', () {
        final options = QueryOptions(
            document: parseString('query { bar }'),
            variables: {
              'foo': {
                'biz': 'bar',
                'bam': [1]
              }
            },
            context: Context.fromList([
              HttpLinkHeaders(headers: {'my': 'header'})
            ]));
        final req = options.asRequest;
        expect(options.document, equals(req.operation.document));
        expect(options.variables, equals(req.variables));
        expect(options.context, equals(req.context));
      });
    });
  });
}
