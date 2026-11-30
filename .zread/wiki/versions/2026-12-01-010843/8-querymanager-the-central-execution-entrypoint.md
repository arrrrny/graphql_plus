Every GraphQL operation in this client — one-off queries, mutations, subscriptions, and watched queries — converges on a single class: `QueryManager`. It owns the **link** (network transport), the **cache**, the registry of live `ObservableQuery` instances, and the rebroadcast machinery that pushes cache changes back into streams. `GraphQLClient` is a thin policy-normalizing facade; `QueryManager` is where execution actually happens. This page dissects its construction, its four entrypoints, the dual eager/network execution pipeline, and the rebroadcast engine, for developers who need to reason about execution order, cancellation, and cache synchronization precisely.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L38-L78), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L53)

## Architectural Position: The Execution Hub

`QueryManager` sits between the public client API and the three subsystems it coordinates. The constructor receives a `Link` and a `GraphQLCache`, instantiates a `QueryScheduler` for polling, and optionally overrides the global deep-equality functions used in cache diffing. `GraphQLClient` constructs exactly one `QueryManager` and delegates every operation to it after merging default policies, which means **policy resolution happens at the client boundary while policy enforcement happens inside the manager**.

```mermaid
graph TD
    subgraph Facade
        C[GraphQLClient<br/>policy merge + delegation]
    end
    subgraph Hub
        QM[QueryManager<br/>entrypoints + registry + rebroadcast]
        QS[QueryScheduler<br/>polling timers]
    end
    subgraph Subsystems
        L[Link<br/>network transport]
        CA[GraphQLCache<br/>normalize + broadcast flag]
        OQ[ObservableQuery registry<br/>queries Map]
    end
    C -->|watchQuery / query / mutate / subscribe| QM
    QM -->|instantiates| QS
    QM -->|link.request| L
    QM -->|readQuery / writeQuery| CA
    QM -->|setQuery / addQueryResult| OQ
    QS -->|refetchQuery| QM
    CA -->|shouldBroadcast| QM
```

The registry itself is a plain `Map<String, ObservableQuery<Object?>>` keyed by a monotonically increasing integer id (`idCounter`, starting at 1, with `'0'` reserved as `_oneOffOpId` for fire-and-forget operations). A `rebroadcastLocked` flag allows bulk operations to suppress rebroadcasts temporarily. Two module-level equality functions, `gqlDeepEquals` (synchronous, `DeepCollectionEquality` by default) and `gqlAsyncDeepEquals` (async wrapper, overridable for isolate-based comparison), are mutated by the constructor when custom comparators are supplied — a deliberate global configuration choice inherited from the Apollo lineage.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L38-L78), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L24-L53)

## The Four Execution Entrypoints

The manager exposes four public execution methods, each with distinct return types, registry semantics, and default policy behavior. `watchQuery` creates and registers an `ObservableQuery` (which eagerly fetches on construction if configured); `query` and `mutate` are one-shot operations that bypass the registry entirely via `_oneOffOpId`; `subscribe` returns a raw stream without any `ObservableQuery` intermediary.

| Entrypoint | Returns | Registry Interaction | Default FetchPolicy | Post-Execution |
|---|---|---|---|---|
| `watchQuery` | `ObservableQuery<TParsed>` | Registers via `setQuery` | `cacheAndNetwork` | Eager fetch if `eagerlyFetchResults` |
| `query` | `Future<QueryResult<TParsed>>` | None (`_oneOffOpId`) | `cacheFirst` | `maybeRebroadcastQueriesAsync` |
| `mutate` | `Future<QueryResult<TParsed>>` | None (`_oneOffOpId`) | `networkOnly` | Callbacks, then rebroadcast |
| `subscribe` | `Stream<QueryResult<TParsed>>` | None | `networkOnly` | Rebroadcast per network event |

The `query` method contains subtle dual-result logic: for `cacheAndNetwork` with a non-loading eager result, it returns the eager (cache) result immediately and schedules rebroadcasts when the network future settles; otherwise it awaits the network result. The `mutate` method runs registered `MutationCallbackHandler` callbacks (optimistic cleanup, cache updates) *before* rebroadcasting, ensuring dependent queries see post-mutation cache state. `subscribe` asserts against `cacheOnly`, optionally yields an optimistic or eager cache result first, then maps the link stream through cache writes and rebroadcast triggers.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L80-L222), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L5-L37), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L121-L192)

## The Dual-Result Execution Pipeline

The heart of the manager is `fetchQueryAsMultiSourceResult`, which splits every operation into an **eager result** (resolved synchronously from cache or optimistic data) and an optional **network result** (a future). This `MultiSourceResult` container is what allows `cacheAndNetwork` to emit twice and `cacheFirst` to short-circuit. The routing decision is governed by three pure policy predicates.

```mermaid
flowchart TD
    A[fetchQueryAsMultiSourceResult] --> B[_resolveQueryEagerly]
    B --> B1{optimisticResult?}
    B1 -->|yes| B2[write optimistic patch<br/>read back from cache]
    B1 -->|no| B3{shouldRespondEagerlyFromCache?}
    B3 -->|yes| B4[reuse latestResult or<br/>cache.readQuery]
    B3 -->|no| B5[QueryResult.loading]
    B4 --> B6{cacheOnly and still loading?}
    B6 -->|yes| B7[CacheMissException result]
    B --> C{shouldStopAtCache AND<br/>not loading?}
    C -->|yes| D[networkResult = null]
    C -->|no| E[_resolveQueryOnNetwork]
    E --> F[link.request + timeout<br/>+ cancellation]
    F --> G[mapFetchResultToQueryResult]
    G --> H[attemptCacheWriteFromResponse]
    H --> I[removeOptimisticPatch]
    I --> J{rereadFromCache?}
    J -->|yes| K[attempCacheRereadIntoResult]
    J -->|no| L[addQueryResult if registered]
    K --> L
```

The policy predicates are deliberately orthogonal: `shouldRespondEagerlyFromCache` is true for `cacheFirst`, `cacheAndNetwork`, and `cacheOnly`; `shouldStopAtCache` is true only for `cacheFirst` and `cacheOnly`; `willAlwaysExecuteOnNetwork` is true for `noCache` and `networkOnly`. The eager resolver first checks for an in-memory `latestResult` from an existing `ObservableQuery` with an identical `Request` (avoiding re-deserialization), falls back to `cache.readQuery`, and synthesizes a `CacheMissException` result for `cacheOnly` misses. For registered queries, both eager and network results are funneled into the owning `ObservableQuery` via `addQueryResult`.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L224-L258), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L400-L492), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L41-L61), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L192-L205)

## Network Resolution: Timeouts, Cancellation, and Cache Negotiation

`_resolveQueryOnNetwork` is the most defensive code path in the manager. It injects a `CancellationContextEntry` into the request context when a `CancellationToken` is present, applies a timeout (per-request `queryRequestTimeout` falling back to the manager-level `requestTimeout`, default 5 seconds), and then manually subscribes to the response stream with a `Completer` rather than using `Stream.first`. Every settlement path — `onData`, `onError`, `onDone`, timeout forwarding, and cancellation — guards with `!completer.isCompleted` before completing and cancels the subscription afterward. This design exists because `Stream.timeout` forwards a `TimeoutException` to `onError` *without* cancelling the source subscription, so a late successful response could otherwise complete an already-settled completer and crash the app — a regression explicitly covered by the test suite.

After the response arrives, the result is mapped via `mapFetchResultToQueryResult`, written to cache through `attemptCacheWriteFromResponse` (which respects `FetchPolicy.noCache` and `ErrorPolicy.none` by skipping writes when data is null), and any optimistic patch for the query id is removed. If the write succeeded and `mergeOptimisticData` is active, the result data is replaced by a normalized re-read from cache so that optimistic layers are folded in. Failures are coalesced into the result's `OperationException` via `translateFailure` rather than thrown, preserving the "data and exception can coexist" contract.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L260-L398), [_query_write_handling.dart](packages/graphql_plus/lib/src/core/_query_write_handling.dart#L51-L114), [cancellation_token.dart](packages/graphql_plus/lib/src/core/cancellation_token.dart#L30-L59), [query_manager_test.dart](packages/graphql_plus/test/query_manager_test.dart#L48-L98)

## The Rebroadcast Engine

Rebroadcasts are how cache mutations propagate to live queries. `maybeRebroadcastQueriesAsync` first checks `rebroadcastLocked` and `cache.shouldBroadcast(claimExecution: true)` — the cache only grants broadcast when no optimistic transactions are in flight. It then iterates a snapshot of registered queries, skipping the excluded query (typically the one that caused the broadcast) and any query whose policies or lifecycle make it unsafe (`isRebroadcastSafe` rejects `unexecuted`, `closed`, and side-effect-pending states, and `Policies.allowsRebroadcasting` rejects `noCache`/`ignoreAll`).

The engine deduplicates work by `Request`: multiple `ObservableQuery` instances backed by the same request share a single `cache.readQuery` and diff. Changed data is detected by `_cachedDataHasChangedForAsync`, which short-circuits to `true` when `alwaysRebroadcast` is set, otherwise awaits `gqlAsyncDeepEquals` between the query's `latestResult.data` and the freshly denormalized cache data. Only changed queries receive a new `QueryResult` with `source: QueryResultSource.cache` pushed through `addQueryResult` with `fromRebroadcast: true`. The experimental `refetchSafeQueries` wraps this by setting `rebroadcastLocked = true`, refetching all refetch-safe queries in parallel, then unlocking and forcing a single rebroadcast.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L581-L672), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L122-L177), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L84-L93), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L173-L175)

## Refetch, Polling, and Registry Lifecycle

`refetchQuery` overrides any non-network fetch policy to `networkOnly` and calls `_resolveQueryOnNetwork` directly — refetching from cache is semantically meaningless. The `QueryScheduler` drives polling by grouping query ids by `pollInterval` and invoking `queryManager.refetchQuery` for each id when a timer fires, pruning stale entries lazily to avoid quadratic behavior. Registry lifecycle is minimal: `setQuery` adds, `closeQuery` removes and closes the observable (guarding against double-close via `fromQuery`), `getQuery` performs a type-checked lookup, and `generateQueryId` hands out monotonically increasing ids. `addQueryResult` is the single funnel into observables, refusing to emit into closed controllers.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L494-L547), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L674-L692), [scheduler.dart](packages/graphql_plus/lib/src/scheduler/scheduler.dart#L10-L65)

## Design Invariants and Advanced Considerations

Three invariants govern correct reasoning about this class. First, **eager results never come from the network** — enforced by an assertion in `MultiSourceResult`. Second, **one-off operations (`query`/`mutate`) never touch the registry**, so they cannot be rebroadcast targets; only watched queries participate in cache-driven updates. Third, **the completer is the single settlement point** for network resolution, which is why cancellation, timeout, and stream closure all funnel through guarded completions. When debugging, the most common sources of confusion are the global mutation of `gqlDeepEquals` (affects all clients in the isolate), the `exclude` parameter in rebroadcasts (a query that just fetched will not be re-notified of its own write), and the fact that `requestTimeout` can be overridden per operation via `BaseOptions.queryRequestTimeout`.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L21-L36), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L233-L258), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L197-L201), [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L25-L72)

## Where to Go Next

To understand the stream-based query object that the manager registers and feeds, continue to [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design). For the policy predicates that route execution between cache and network, see [Fetch Policies and Error Policies](10-fetch-policies-and-error-policies). For cancellation tokens and pagination through `fetchMore`, see [Operation Cancellation and fetchMore Pagination](12-operation-cancellation-and-fetchmore-pagination). For the cache internals that `shouldBroadcast` and `readQuery` delegate to, see [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject).