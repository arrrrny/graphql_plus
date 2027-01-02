import 'dart:async';

import 'package:collection/collection.dart';
import 'package:gql_exec/gql_exec.dart';
import 'package:gql_link/gql_link.dart' show Link;
import 'package:graphql_plus/src/cache/cache.dart';
import 'package:graphql_plus/src/core/_base_options.dart';
import 'package:graphql_plus/src/core/_query_write_handling.dart';
import 'package:graphql_plus/src/core/mutation_options.dart';
import 'package:graphql_plus/src/core/observable_query.dart';
import 'package:graphql_plus/src/core/policies.dart';
import 'package:graphql_plus/src/core/query_options.dart';
import 'package:graphql_plus/src/core/query_result.dart';
import 'package:graphql_plus/src/exceptions.dart';
import 'package:graphql_plus/src/scheduler/scheduler.dart';
import 'package:graphql_plus/src/utilities/helpers.dart';
import 'package:graphql_plus/src/utilities/response.dart';
import 'package:meta/meta.dart';
import 'package:graphql_plus/src/core/cancellation_token.dart';

typedef DeepEqualsFn = bool Function(dynamic a, dynamic b);
typedef AsyncDeepEqualsFn = Future<bool> Function(dynamic a, dynamic b);

/// The equality function used for comparing cached and new data
/// in synchronous contexts like operator overrides or custom logic.
///
/// You can alternatively provide [optimizedDeepEquals] for a faster
/// equality check, or provide your own via the [GqlClient] constructor.
DeepEqualsFn gqlDeepEquals = const DeepCollectionEquality().equals;

/// The async equality function used for comparing cached and new data
/// during asynchronous operations like rebroadcast checks.
///
/// Can be provided via the constructor for custom or isolate-based comparison logic.
AsyncDeepEqualsFn gqlAsyncDeepEquals =
    (dynamic a, dynamic b) async => gqlDeepEquals(a, b);

class QueryManager {
  /// Whether to deduplicate in-flight pollers for the same request.
  final bool deduplicatePollers;

  QueryManager({
    required this.link,
    required this.cache,
    this.alwaysRebroadcast = false,
    DeepEqualsFn? deepEquals,
    AsyncDeepEqualsFn? asyncDeepEquals,
    this.deduplicatePollers = false,
    this.requestTimeout = const Duration(seconds: 5),
  }) {
    scheduler = QueryScheduler(
      queryManager: this,
      deduplicatePollers: deduplicatePollers,
    );
    if (deepEquals != null) {
      gqlDeepEquals = deepEquals;
    }
    if (asyncDeepEquals != null) {
      gqlAsyncDeepEquals = asyncDeepEquals;
    }
  }

  final Link link;
  final GraphQLCache cache;

  /// Whether to skip deep equality checks in [maybeRebroadcastQueriesAsync]
  final bool alwaysRebroadcast;

  /// The timeout for resolving a query
  final Duration? requestTimeout;

  QueryScheduler? scheduler;
  static final _oneOffOpId = '0';
  int idCounter = 1;

  /// [ObservableQuery] registry
  Map<String, ObservableQuery<Object?>> queries =
      <String, ObservableQuery<Object?>>{};

  /// prevents rebroadcasting for some intensive bulk operation like [refetchSafeQueries]
  bool rebroadcastLocked = false;

  ObservableQuery<TParsed> watchQuery<TParsed>(
      WatchQueryOptions<TParsed> options) {
    final ObservableQuery<TParsed> observableQuery = ObservableQuery<TParsed>(
      queryManager: this,
      options: options,
    );

    setQuery(observableQuery);

    return observableQuery;
  }

  /// Subscribes to [options], streaming one [QueryResult] per response.
  ///
  /// When [SubscriptionOptions.cancellationToken] is set, the token is carried
  /// in the request context ([CancellationContextEntry]) so links can abort the
  /// underlying operation. A token that is already cancelled terminates the
  /// stream immediately with a `CancelledException` [QueryResult] without
  /// calling [Link.request]; cancelling it mid-flight cancels the upstream link
  /// subscription and terminates the stream with a single `CancelledException`
  /// [QueryResult]. Cancelling the returned subscription tears down both the
  /// upstream link subscription and the token listener.
  ///
  /// **Note:** [SubscriptionOptions.queryRequestTimeout] is not applied to
  /// long-lived subscription streams.
  Stream<QueryResult<TParsed>> subscribe<TParsed>(
      SubscriptionOptions<TParsed> options) async* {
    assert(
      options.fetchPolicy != FetchPolicy.cacheOnly,
      "Cannot subscribe with FetchPolicy.cacheOnly: $options",
    );
    final request = options.asRequest;
    final cancellationToken = options.cancellationToken;

    // A token that is already cancelled terminates the stream before any
    // eager result or network call.
    if (cancellationToken != null && cancellationToken.isCancelled) {
      yield _wrapFailure(
        options,
        const CancelledException('Operation was cancelled'),
        StackTrace.current,
      );
      return;
    }

    // Add optimistic or cache-based result to the stream if any
    if (options.optimisticResult != null) {
      // TODO optimisticResults for streams just skip the cache for now
      yield QueryResult.optimistic(
        data: options.optimisticResult as Map<String, dynamic>?,
        options: options,
      );
    } else if (shouldRespondEagerlyFromCache(options.fetchPolicy)) {
      final cacheResult = cache.readQuery(
        request,
        optimistic: options.policies.mergeOptimisticData,
      );
      if (cacheResult != null) {
        yield QueryResult(
          options: options,
          source: QueryResultSource.cache,
          data: cacheResult,
        );
      }
    }

    // The network leg carries the token in its context so links can abort;
    // the original [request] is kept for the eager cache reads above and for
    // the cache writes.
    var networkRequest = request;
    if (cancellationToken != null) {
      networkRequest = request.updateContextEntry<CancellationContextEntry>(
        (entry) => CancellationContextEntry(cancellationToken),
      );
    }

    StreamController<QueryResult<TParsed>>? controller;
    try {
      Stream<QueryResult<TParsed>> mapped = link
          .request(networkRequest)
          .map((response) {
            QueryResult<TParsed>? queryResult;
            bool rereadFromCache = false;
            try {
              queryResult = mapFetchResultToQueryResult(
                response,
                options,
                source: QueryResultSource.network,
              );

              rereadFromCache = attemptCacheWriteFromResponse(
                options.policies,
                request,
                response,
                queryResult,
              );
            } catch (failure, trace) {
              // we set the source to indicate where the source of failure
              queryResult ??= QueryResult(
                options: options,
                source: QueryResultSource.network,
              );

              queryResult.exception = coalesceErrors(
                exception: queryResult.exception,
                linkException: translateFailure(failure, trace),
              );
            }

            if (rereadFromCache) {
              // normalize results if previously written
              attempCacheRereadIntoResult(request, queryResult);
            }

            return queryResult;
          })
          .transform<QueryResult<TParsed>>(StreamTransformer.fromHandlers(
            handleError: (err, trace, sink) => sink.add(_wrapFailure(
              options,
              err,
              trace,
            )),
          ))
          .map((QueryResult<TParsed> queryResult) {
            maybeRebroadcastQueriesAsync();
            return queryResult;
          });

      if (cancellationToken == null) {
        yield* mapped;
        return;
      }

      // Cancellation wiring: when the token fires, cancel the upstream link
      // subscription and terminate the stream with a single CancelledException;
      // on upstream completion (or consumer cancellation) release both.
      final streamController = StreamController<QueryResult<TParsed>>();
      controller = streamController;
      StreamSubscription<QueryResult<TParsed>>? upstreamSubscription;
      StreamSubscription<void>? cancellationSubscription;

      void cancelUpstreamAndTerminate() {
        upstreamSubscription?.cancel();
        upstreamSubscription = null;
        if (!streamController.isClosed) {
          streamController.add(_wrapFailure(
            options,
            const CancelledException('Operation was cancelled'),
            StackTrace.current,
          ));
          streamController.close();
        }
      }

      cancellationSubscription = cancellationToken.onCancel.listen((_) {
        cancelUpstreamAndTerminate();
      });

      upstreamSubscription = mapped.listen(
        streamController.add,
        onError: (Object error, StackTrace stackTrace) {
          if (!streamController.isClosed) {
            streamController.add(_wrapFailure(options, error, stackTrace));
          }
        },
        onDone: () {
          cancellationSubscription?.cancel();
          if (!streamController.isClosed) streamController.close();
        },
      );

      // the token may have been cancelled while the generator was suspended
      // at an eager yield, before this listener was registered: catch it here
      // (upstream is attached above so it is torn down too)
      if (cancellationToken.isCancelled) {
        cancelUpstreamAndTerminate();
      }

      // consumer cancellation: tear down the upstream link and the token
      // listener so nothing outlives the subscription
      streamController.onCancel = () async {
        await upstreamSubscription?.cancel();
        await cancellationSubscription?.cancel();
      };

      yield* streamController.stream;
    } catch (ex, trace) {
      controller?.close();
      yield* Stream.fromIterable([
        _wrapFailure(
          options,
          ex,
          trace,
        )
      ]);
    }
  }

  Future<QueryResult<TParsed>> query<TParsed>(
      QueryOptions<TParsed> options) async {
    final results = await fetchQueryAsMultiSourceResult(_oneOffOpId, options);
    final eagerResult = results.eagerResult;
    final networkResult = results.networkResult;
    if (options.fetchPolicy != FetchPolicy.cacheAndNetwork ||
        eagerResult.isLoading) {
      final result = networkResult ?? eagerResult;
      await result;
      maybeRebroadcastQueriesAsync();
      return result;
    }
    maybeRebroadcastQueriesAsync();
    if (networkResult is Future<QueryResult<TParsed>>) {
      networkResult.then((value) => maybeRebroadcastQueriesAsync());
    }
    return eagerResult;
  }

  Future<QueryResult<TParsed>> mutate<TParsed>(
      MutationOptions<TParsed> options) async {
    // A unique id per mutation: concurrent one-off mutations must not share
    // `_oneOffOpId`, or one settling would remove the other's optimistic patch
    // (and its `.update` child) from the cache.
    final String opId = 'mutate-${generateQueryId()}';

    final mutationCallbacks = MutationCallbackHandler<TParsed>(
      cache: cache,
      options: options,
      queryId: opId,
    );

    // Resolve eagerly first: with an [MutationOptions.optimisticResult] this
    // records the optimistic patch for `opId` in the cache, which is
    // the parent of the patch the optimistic `update` pass writes into.
    final MultiSourceResult<TParsed> allResults =
        fetchQueryAsMultiSourceResult(opId, options);

    // Optimistic pass — the same contract the `Mutation` widget gets from its
    // ObservableQuery: `update` is invoked with the optimistic result before it
    // is invoked with the network result. A one-off operation has no
    // ObservableQuery to emit through, so this is the only place it can run.
    final QueryResult<TParsed> eagerResult = allResults.eagerResult;
    if (eagerResult.isOptimistic) {
      await mutationCallbacks.update?.call(eagerResult);
    }

    final result = await (allResults.networkResult ?? eagerResult);
    // once the mutation has been process successfully, execute callbacks
    // before returning the results
    final callbacks = mutationCallbacks.callbacks;

    for (final callback in callbacks) {
      await callback(result);
    }

    final refetchQueries = options.refetchQueries;
    if (refetchQueries == null ||
        refetchQueries.isEmpty ||
        result.hasException) {
      /// wait until callbacks complete to rebroadcast
      maybeRebroadcastQueriesAsync();

      return result;
    }

    /// refetches must hit the network, so default a null fetch policy
    /// to [FetchPolicy.networkOnly]
    final futures = <Future<QueryResult<Object?>>>[];
    for (final (i, queryOptions) in refetchQueries.indexed) {
      final effectiveOptions = queryOptions.fetchPolicy == null
          ? queryOptions.copyWithOptions(
              fetchPolicy: FetchPolicy.networkOnly,
            )
          : queryOptions;
      futures.add(
        fetchQuery('$opId-refetch-$i', effectiveOptions),
      );
    }

    if (options.awaitRefetchQueries == true) {
      /// refetch failures surface on the mutation future
      final results = await Future.wait(futures);
      final failures = results.where((r) => r.hasException).toList();
      if (failures.isNotEmpty) {
        throw failures.first.exception!;
      }
      maybeRebroadcastQueriesAsync();
    } else {
      /// fire-and-forget: refetch failures are ignored
      unawaited(
        Future.wait<void>(
          [
            for (final future in futures)
              future.then<void>(
                (dynamic _) {},
                onError: (Object _) {},
              ),
          ],
        ).whenComplete(maybeRebroadcastQueriesAsync),
      );
    }

    return result;
  }

  Future<QueryResult<TParsed>> fetchQuery<TParsed>(
    String queryId,
    BaseOptions<TParsed> options,
  ) async {
    final MultiSourceResult<TParsed> allResults =
        fetchQueryAsMultiSourceResult(queryId, options);
    return allResults.networkResult ?? allResults.eagerResult;
  }

  /// Wrap both the `eagerResult` and `networkResult` future in a `MultiSourceResult`
  /// if the cache policy precludes a network request, `networkResult` will be `null`
  MultiSourceResult<TParsed> fetchQueryAsMultiSourceResult<TParsed>(
    String queryId,
    BaseOptions<TParsed> options,
  ) {
    // create a new request to execute
    final request = options.asRequest;

    final QueryResult<TParsed> eagerResult = _resolveQueryEagerly(
      request,
      queryId,
      options,
    );

    // _resolveQueryEagerly handles cacheOnly,
    // so if we're loading + cacheFirst we continue to network
    return MultiSourceResult(
      options: options,
      eagerResult: eagerResult,
      networkResult:
          (shouldStopAtCache(options.fetchPolicy) && !eagerResult.isLoading)
              ? null
              : _resolveQueryOnNetwork(request, queryId, options),
    );
  }

  /// Resolve the query on the network,
  /// negotiating any necessary cache edits / optimistic cleanup
  Future<QueryResult<TParsed>> _resolveQueryOnNetwork<TParsed>(
    Request request,
    String queryId,
    BaseOptions<TParsed> options,
  ) async {
    Response response;
    QueryResult<TParsed>? queryResult;

    bool rereadFromCache = false;

    // Add cancellation token to context if present
    if (options.cancellationToken != null) {
      request = request.updateContextEntry<CancellationContextEntry>(
        (entry) => CancellationContextEntry(options.cancellationToken!),
      );
    }

    try {
      // execute the request through the provided link(s)
      Stream<Response> responseStream = link.request(request);

      // Resolve the request timeout by first checking the options of this specific request,
      // then the manager level requestTimeout.
      // Only apply the timeout if it is non-null.
      final timeout = options.queryRequestTimeout ?? this.requestTimeout;
      if (timeout case final Duration timeout) {
        responseStream = responseStream.timeout(timeout);
      }

      final completer = Completer<Response>();
      late final StreamSubscription<Response> subscription;

      // If a cancellation token is provided, settle the completer with a
      // CancelledException when it fires so the awaiting future completes even
      // if the link does not surface the abort as an error. A token that was
      // already cancelled short-circuits before we subscribe.
      final cancellationToken = options.cancellationToken;
      StreamSubscription<void>? cancellationSubscription;
      if (cancellationToken != null) {
        if (cancellationToken.isCancelled) {
          throw const CancelledException('Operation was cancelled');
        }
        cancellationSubscription = cancellationToken.onCancel.listen((_) {
          // The link (e.g. CancellableHttpLink) will detect cancellation and
          // abort the underlying request; settle the completer regardless and
          // stop listening to the response stream.
          if (!completer.isCompleted) {
            completer.completeError(
              const CancelledException('Operation was cancelled'),
              StackTrace.current,
            );
          }
          subscription.cancel();
        });
      }

      // Listen for the first response or error.
      //
      // Both `onData` and `onError` must be guarded against completing the
      // completer more than once. `Stream.timeout` forwards a
      // `TimeoutException` to `onError` without cancelling the source
      // subscription, so a late event (e.g. a successful response that
      // arrives after the timeout has already settled the completer) can
      // still be delivered. Completing an already-completed completer throws
      // "Bad state: Future already completed" from inside this async callback,
      // which escapes the surrounding try/catch and crashes the app.
      //
      // Once the completer is settled we cancel the subscription so the
      // underlying request does not keep running after we have a result.
      subscription = responseStream.listen(
        (response) {
          if (!completer.isCompleted) {
            completer.complete(response);
          }
          subscription.cancel();
          cancellationSubscription?.cancel();
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!completer.isCompleted) {
            // We return the first error encountered
            completer.completeError(error, stackTrace);
          }
          subscription.cancel();
          cancellationSubscription?.cancel();
        },
        onDone: () {
          // The stream closed without emitting; surface this the same way
          // `Stream.first` used to so the awaiting future does not hang.
          if (!completer.isCompleted) {
            completer.completeError(StateError('No element'));
          }
        },
      );

      // Await the response or error
      response = await completer.future;

      queryResult = mapFetchResultToQueryResult(
        response,
        options,
        source: QueryResultSource.network,
      );

      rereadFromCache = attemptCacheWriteFromResponse(
        options.policies,
        request,
        response,
        queryResult,
      );
    } catch (failure, trace) {
      // we set the source to indicate where the source of failure
      queryResult ??= QueryResult(
        options: options,
        source: QueryResultSource.network,
      );

      queryResult.exception = coalesceErrors(
        exception: queryResult.exception,
        linkException: translateFailure(failure, trace),
      );
    }

    // cleanup optimistic results
    cache.removeOptimisticPatch(queryId);

    if (rereadFromCache) {
      // normalize results if previously written
      attempCacheRereadIntoResult(request, queryResult);
    }

    // one off operations do not have an ObservableQuery to add to
    if (queryId != _oneOffOpId) {
      addQueryResult(request, queryId, queryResult);
    }

    return queryResult;
  }

  /// Add an eager cache response to the stream if possible,
  /// based on `fetchPolicy` and `optimisticResults`
  QueryResult<TParsed> _resolveQueryEagerly<TParsed>(
    Request request,
    String queryId,
    BaseOptions<TParsed> options,
  ) {
    QueryResult<TParsed> queryResult = QueryResult.loading(options: options);

    try {
      if (options.optimisticResult != null) {
        queryResult = _getOptimisticQueryResult(
          request,
          queryId: queryId,
          optimisticResult: options.optimisticResult,
          options: options,
        );
      }

      // if we haven't already resolved results optimistically,
      // we attempt to resolve the from the cache
      if (shouldRespondEagerlyFromCache(options.fetchPolicy) &&
          !queryResult.isOptimistic) {
        final latestResult = _getQueryResultByRequest<TParsed>(request);
        if (latestResult != null && latestResult.data != null) {
          // we have a result already cached + deserialized for this request
          // so we reuse it.
          // latest result won't be for loading, it must contain data
          queryResult = latestResult.copyWith(
            source: QueryResultSource.cache,
          );
        } else {
          // otherwise, we try to find the query in cache (which will require
          // deserialization)
          final data = cache.readQuery(request, optimistic: false);
          // we only push an eager query with data
          if (data != null) {
            queryResult = QueryResult(
              options: options,
              data: data,
              source: QueryResultSource.cache,
            );
          }
        }

        if (options.fetchPolicy == FetchPolicy.cacheOnly &&
            queryResult.isLoading) {
          queryResult = QueryResult(
            options: options,
            source: QueryResultSource.cache,
            exception: OperationException(
              linkException: CacheMissException(
                'Could not resolve the given request against the cache. (FetchPolicy.cacheOnly)',
                request,
              ),
            ),
          );
        }
      }
    } catch (failure, trace) {
      queryResult.exception = coalesceErrors(
        exception: queryResult.exception,
        linkException: translateFailure(failure, trace),
      );
    }

    // If not a regular eager cache resolution,
    // will either be loading, or optimistic.
    //
    // if there's an optimistic result, we add it regardless of fetchPolicy.
    // This is undefined-ish behavior/edge case, but still better than just
    // ignoring a provided optimisticResult.
    // Would probably be better to add it ignoring the cache in such cases
    //
    // one off operations do not have an ObservableQuery to add to
    if (queryId != _oneOffOpId) {
      addQueryResult(request, queryId, queryResult);
    }

    return queryResult;
  }

  /// If a request already has a result associated with it in cache (as
  /// determined by [ObservableQuery.latestResult]), we can return it without
  /// needing to denormalize + parse again.
  QueryResult<TParsed>? _getQueryResultByRequest<TParsed>(Request request) {
    for (final query in queries.values) {
      if (query.options.asRequest == request) {
        // Only reuse a cached result whose TParsed matches this request. A
        // QueryResult<Other> here would throw on the unchecked cast and leak
        // the first query's parserFn to this watcher (issue #83).
        final latest = query.latestResult;
        if (latest is QueryResult<TParsed>) {
          return latest;
        }
      }
    }
    return null;
  }

  /// Refetch the [ObservableQuery] referenced by [queryId],
  /// overriding any present non-network-only [FetchPolicy].
  Future<QueryResult<TParsed>?> refetchQuery<TParsed>(String queryId) {
    var options = getQuery<TParsed>(queryId)!.options;
    if (!willAlwaysExecuteOnNetwork(options.fetchPolicy)) {
      options = options.copyWithFetchPolicy(FetchPolicy.networkOnly);
    }

    // create a new request to execute
    final request = options.asRequest;

    return _resolveQueryOnNetwork(request, queryId, options);
  }

  @experimental
  Future<List<QueryResult<Object?>?>> refetchSafeQueries() async {
    rebroadcastLocked = true;
    final queriesSnapshot = List.of(queries.values);
    final results = await Future.wait(
      queriesSnapshot.where((q) => q.isRefetchSafe).map((q) => q.refetch()),
    );
    rebroadcastLocked = false;
    maybeRebroadcastQueriesAsync();
    return results;
  }

  ObservableQuery<TParsed>? getQuery<TParsed>(final String? queryId) {
    if (!queries.containsKey(queryId) || queryId == null) {
      return null;
    }
    final query = queries[queryId];
    if (query is ObservableQuery<TParsed>) {
      return query;
    }
    return null;
  }

  /// Add a result to the [ObservableQuery] specified by `queryId`, if it exists.
  ///
  /// Will [maybeRebroadcastQueriesAsync] from [ObservableQuery.addResult] if the [cache] has flagged the need to.
  ///
  /// Queries are registered via [setQuery] and [watchQuery]
  void addQueryResult<TParsed>(
    Request request,
    String? queryId,
    QueryResult<TParsed> queryResult, {
    bool fromRebroadcast = false,
  }) {
    final observableQuery = getQuery<TParsed>(queryId);

    if (observableQuery != null && !observableQuery.controller.isClosed) {
      observableQuery.addResult(queryResult, fromRebroadcast: fromRebroadcast);
    }
  }

  /// Create an optimistic result for the query specified by `queryId`, if it exists
  QueryResult<TParsed> _getOptimisticQueryResult<TParsed>(
    Request request, {
    required String queryId,
    required Object? optimisticResult,
    required BaseOptions<TParsed> options,
  }) {
    QueryResult<TParsed> queryResult = QueryResult(
      options: options,
      source: QueryResultSource.optimisticResult,
    );

    attemptCacheWriteFromClient(
      request,
      optimisticResult as Map<String, dynamic>?,
      queryResult,
      writeQuery: (req, data) => cache.recordOptimisticTransaction(
        (proxy) => proxy..writeQuery(req, data: data!),
        queryId,
      ),
    );

    if (!queryResult.hasException) {
      queryResult.data = cache.readQuery(
        request,
        optimistic: true,
      );
    }

    return queryResult;
  }

  /// Rebroadcast cached queries with changed underlying data if [cache.broadcastRequested] or [force].
  ///
  /// Push changed data from cache to query streams.
  /// [exclude] is used to skip a query if it was recently executed
  /// (normally the query that caused the rebroadcast)
  ///
  /// Returns whether a broadcast was executed, which depends on the state of the cache.
  /// If there are multiple in-flight cache updates, we wait until they all complete
  ///
  /// **Note on internal implementation details**:
  /// There is sometimes confusion on when this is called, but rebroadcasts are requested
  /// from every [addQueryResult] where `result.isNotLoading` as an [OnData] callback from [ObservableQuery].
  Future<bool> maybeRebroadcastQueriesAsync({
    ObservableQuery<Object?>? exclude,
    bool force = false,
  }) async {
    if (rebroadcastLocked && !force) {
      return false;
    }

    final shouldBroadcast = cache.shouldBroadcast(claimExecution: true);

    if (!shouldBroadcast && !force) {
      return false;
    }

    // If two ObservableQueries are backed by the same [Request], we only need
    // to [readQuery] for it once.
    // Cache the RAW cached data per Request, not a QueryResult: a single
    // QueryResult carries the first query's options/parserFn, so reusing it for
    // another watcher on the same Request would leak the wrong TParsed (issue
    // #83). Each query gets a fresh QueryResult built with its own options.
    final Map<Request, Map<String, dynamic>?> diffQueryResultCache = {};
    final Map<Request, bool> ignoreQueryResults = {};

    final List<ObservableQuery<Object?>> queriesSnapshot =
        List.of(queries.values);

    for (final query in queriesSnapshot) {
      final Request request = query.options.asRequest;
      final cachedData = diffQueryResultCache[request];
      if (query == exclude || !query.isRebroadcastSafe) {
        continue;
      }
      if (cachedData != null) {
        // Reuse the cached raw data but rebuild a QueryResult for THIS query so
        // it carries this query's own options/parserFn.
        final queryResult = QueryResult(
          data: cachedData,
          options: query.options,
          source: QueryResultSource.cache,
        );
        addQueryResult(
          request,
          query.queryId,
          queryResult,
          fromRebroadcast: true,
        );
      } else if (ignoreQueryResults.containsKey(request)) {
        // We've already seen this one and don't need to notify
        continue;
      } else {
        // We haven't seen this one yet, denormalize from cache and diff
        final data = cache.readQuery(
          query.options.asRequest,
          optimistic: query.options.policies.mergeOptimisticData,
        );
        if (await _cachedDataHasChangedForAsync(query, data)) {
          // The data has changed
          diffQueryResultCache[request] = data;
          final queryResult = QueryResult(
            data: data,
            options: query.options,
            source: QueryResultSource.cache,
          );
          addQueryResult(
            request,
            query.queryId,
            queryResult,
            fromRebroadcast: true,
          );
        } else {
          ignoreQueryResults[request] = true;
        }
      }
    }
    return true;
  }

  Future<bool> _cachedDataHasChangedForAsync(
    ObservableQuery<Object?> query,
    Map<String, dynamic>? cachedData,
  ) async {
    if (query.latestResult == null) return false;
    // The cache read is null but the query had data (evicted, invalidated, or
    // expired): that IS a change, so the watcher must be rebroadcast a null.
    // Once latestResult.data is null too, return false to avoid emitting null
    // repeatedly on subsequent rebroadcasts.
    if (cachedData == null) return query.latestResult!.data != null;
    if (alwaysRebroadcast) return true;

    final isEqual = await gqlAsyncDeepEquals(
      query.latestResult!.data,
      cachedData,
    );
    return !isEqual;
  }

  void setQuery(ObservableQuery<Object?> observableQuery) {
    queries[observableQuery.queryId] = observableQuery;
  }

  void closeQuery(ObservableQuery<Object?> observableQuery,
      {bool fromQuery = false}) {
    if (!fromQuery) {
      // close() defers (and reports sideEffectsBlocking) while side effects
      // are pending: the query stays open and must stay registered in `queries`
      // until it actually reaches closed.
      final state = observableQuery.close(fromManager: true);
      if (state is QueryLifecycle) {
        if (state == QueryLifecycle.closed) {
          queries.remove(observableQuery.queryId);
        }
      } else {
        // close() is async: the deferred path resolves with the final lifecycle
        state.then((s) {
          if (s == QueryLifecycle.closed) {
            queries.remove(observableQuery.queryId);
          }
        });
      }
    } else {
      // the query itself chose to proceed past the sideEffectsPending check
      queries.remove(observableQuery.queryId);
    }
  }

  int generateQueryId() {
    final int requestId = idCounter;

    idCounter++;

    return requestId;
  }
}

QueryResult<TParsed> _wrapFailure<TParsed>(
  BaseOptions<TParsed> options,
  Object ex,
  StackTrace trace,
) =>
    QueryResult(
      options: options,
      // we set the source to indicate where the source of failure
      source: QueryResultSource.network,
      exception: coalesceErrors(linkException: translateFailure(ex, trace)),
    );
