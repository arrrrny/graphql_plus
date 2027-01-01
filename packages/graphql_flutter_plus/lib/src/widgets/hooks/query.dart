import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:graphql_plus/graphql_plus.dart';
import 'package:graphql_flutter_plus/src/widgets/hooks/graphql_client.dart';
import 'package:graphql_flutter_plus/src/widgets/hooks/watch_query.dart';

// method to call from widget to fetchmore queries
typedef FetchMore<TParsed extends Object?> = Future<QueryResult<TParsed>>
    Function(FetchMoreOptions options);

typedef Refetch<TParsed extends Object?> = Future<QueryResult<TParsed>?>
    Function();

class QueryHookResult<TParsed> {
  final QueryResult<TParsed> result;
  final Refetch<TParsed> refetch;
  final FetchMore<TParsed> fetchMore;

  QueryHookResult({
    required this.result,
    required this.refetch,
    required this.fetchMore,
  });
}

QueryHookResult<TParsed> useQuery<TParsed>(QueryOptions<TParsed> options) {
  final client = useGraphQLClient();
  return useQueryOnClient(client, options);
}

QueryHookResult<TParsed> useQueryOnClient<TParsed>(
  GraphQLClient client,
  QueryOptions<TParsed> options,
) {
  final watchQueryOptions = useMemoized(
    () => options.asWatchQueryOptions(),
    [options],
  );
  final query = useWatchQueryOnClient(client, watchQueryOptions);
  final snapshot = useStream(
    query.stream,
    initialData: query.latestResult,
  );

  final firedInitial = useRef<QueryResult<TParsed>?>(null);

  useEffect(() {
    final handler = QueryCallbackHandler<TParsed>(options: options);
    final cleanup = query.onData(
      handler.callbacks,
      removeAfterInvocation: false,
    );
    // The hook's initHook can eagerly fetch synchronously (a warm cacheFirst
    // hit) before this effect registers its callbacks, so fire them once for
    // that concrete result; the identity guard stops a re-run from re-firing
    // the same result while later results flow through onData as before.
    final latest = query.latestResult;
    if (latest != null &&
        latest.isNotLoading &&
        !identical(firedInitial.value, latest)) {
      firedInitial.value = latest;
      for (final callback in handler.callbacks) {
        callback(latest);
      }
    }
    return cleanup;
  }, [options, query]);

  return QueryHookResult(
    result: snapshot.data ?? QueryResult.loading(options: options),
    refetch: query.refetch,
    fetchMore: query.fetchMore,
  );
}
