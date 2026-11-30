`ObservableQuery` is the reactive workhorse of `graphql_plus`. Returned by `GraphQLClient.watchQuery`, it wraps a single GraphQL operation in a **broadcast `Stream`**, letting any number of listeners — most notably `graphql_flutter` widgets and Hooks — observe results as they evolve over time. Its design is modelled closely on Apollo's `ObservableQuery`, but it fuses query streaming, mutation side effects, polling, and cache-driven rebroadcasting into one class. This page dissects that machinery: how results flow into the stream, how ordering is preserved, how the `onData` side-effect system cooperates with mutation lifecycles, and how the `QueryManager` pushes changed cache data back out to every subscribed query through the **rebroadcast** cycle.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L42-L73), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L80-L90)

## The ObservableQuery as a Broadcast Stream

The constructor does three things in a deliberate order. It generates a stable `queryId` from the `QueryManager`, optionally triggers an **eager fetch** when `options.eagerlyFetchResults` is set, and finally creates a **broadcast** `StreamController` whose `onListen` handler is wired to the instance method `onListen`. The stream is broadcast — not single-subscription — precisely because multiple widgets may watch the same logical operation, and because the `QueryManager` needs to inject results (network, cache, optimistic) into it from the outside via `addResult`.

The eager-fetch ordering is subtle and worth dwelling on. Because `_resolveQueryEagerly` resolves synchronously, an eager result can be computed *before* the `StreamController` even exists. The `_latestWasEagerlyFetched` flag records this, and `onListen` replays the stashed `latestResult` into the controller the moment the first listener subscribes. Without this replay, an eagerly resolved cache result would be silently dropped. If eager fetching did not happen, `onListen` instead calls `fetchResults` (gated on `options.fetchResults`) to kick off the operation lazily on first listen.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L62-L76), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L179-L194)

The following diagram shows the lifecycle of a single `ObservableQuery`, from construction through the possible states tracked by `QueryLifecycle`. The enum is not decorative — nearly every behavioral branch in the class (refetch safety, rebroadcast safety, close semantics) is a `switch` over this state.

```mermaid
stateDiagram-v2
    [*] --> unexecuted: constructor
    unexecuted --> pending: fetchResults (network inflight)
    unexecuted --> completed: fetchResults (cache-only hit)
    pending --> completed: addResult(isConcrete)
    pending --> sideEffectsPending: onData callbacks registered
    sideEffectsPending --> completed: callbacks resolved
    completed --> polling: startPolling
    polling --> pollingStopped: stopPolling
    pollingStopped --> polling: startPolling
    completed --> sideEffectsBlocking: close() during side effects
    sideEffectsBlocking --> completed: callbacks resolved (auto-close)
    sideEffectsPending --> closed: close(force:true)
    completed --> closed: close()
    polling --> closed: close()
    closed --> [*]
```

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L11-L40), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L113-L120)

## Fetching: The MultiSourceResult Split

`fetchResults` delegates to `QueryManager.fetchQueryAsMultiSourceResult`, which returns a `MultiSourceResult` — a container that separates an **eager result** (resolved synchronously from cache or an optimistic layer) from an optional **network result** future. This split is the structural foundation of the streaming design: cache and network are not raced, they are *sequenced*. The eager result is available immediately (and may already have been pushed into the stream via `addQueryResult` inside `_resolveQueryEagerly`), while the network result arrives asynchronously and is pushed later.

`fetchResults` uses the presence of `networkResult` to set the lifecycle: if it is `null` (the `cacheFirst`/`cacheOnly` short-circuit path where `shouldStopAtCache` is true and the eager result is concrete), the query is immediately `completed`; otherwise the lifecycle becomes `pending`, or `sideEffectsPending` if `onData` callbacks are registered. It also starts polling if `pollInterval` is set. The `MultiSourceResult` invariant — an eager result can never have a `network` source — is asserted at construction, keeping the two channels conceptually clean.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L202-L227), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L235-L258), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L192-L205)

## addResult: Ordering, Source Propagation, and Emission

`addResult` is the single funnel through which every result — eager, network, optimistic, rebroadcast, or `loading` — enters the stream. It enforces three invariants. First, **timestamp ordering**: if the incoming result predates `latestResult`, it is discarded, guarding against out-of-order async or optimistic completions overwriting fresher data. Second, **exception data carry-forward**: when `options.carryForwardDataOnException` is set and the result carries an exception, the previous data is grafted onto the new result so the UI can keep rendering stale-but-valid data alongside the error. Third, **lifecycle transition**: a `pending` query becomes `completed` as soon as a concrete (`!isLoading && !isOptimistic`) result arrives.

After updating `latestResult`, the result is added to the controller (if not closed) and, when `result.isNotLoading`, the `onData` callbacks are applied via `_applyCallbacks`. Note the ordering choice flagged by the `TODO` in the source: callbacks are applied *after* the stream emission, so listeners see the result before side effects run.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L263-L288), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L125-L148)

## The onData Side-Effect System and Mutation Reuse

`ObservableQuery` is deliberately a "kitchen sink": the same class powers `watchMutation`, which is why it carries an `onData` callback registry. `onData` registers callbacks that fire on the first non-loading result and — by default — deregister after invocation on a concrete result. Callbacks can be marked `removeAfterInvocation: false` to persist across results, and the returned closure removes a batch on demand. This mechanism is what lets a mutation run side effects (e.g., cache writes, navigation) while the query machinery handles stream plumbing.

`_applyCallbacks` also weaves in `_maybeRebroadcast` as a synthetic callback (unless the result itself came from a rebroadcast, guarded by `fromRebroadcast` to prevent infinite loops). After running callbacks, if the result is concrete it prunes removable callbacks and resolves the lifecycle: a `sideEffectsBlocking` query auto-closes, and a `sideEffectsPending` query settles to `completed`. This coupling is exactly the conflation the maintainers flag as problematic — mutation logic living inside the query class — but it is central to how the current streaming model works.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L290-L355), [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L61-L65)

The table below contrasts the two callback collections and the two side-effect lifecycle states, since the distinction between them governs close behavior.

| Mechanism | Collection / State | Removed after concrete result? | Effect on `close()` |
|---|---|---|---|
| Removable callbacks | `_onDataCallbacks` | Yes | Allows close to proceed to `closed` |
| Persistent callbacks | `_notRemovableOnDataCallbacks` | No | Kept across results |
| Side effects inflight | `QueryLifecycle.sideEffectsPending` | — | `close()` transitions to `sideEffectsBlocking` |
| Side effects blocking close | `QueryLifecycle.sideEffectsBlocking` | — | Auto-closes once callbacks drain |

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L87-L91), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L393-L429)

## The Rebroadcast Cycle

Rebroadcast is the mechanism that keeps every watched query consistent with the normalized cache without re-hitting the network. When any cache mutation occurs — a `writeQuery`, an optimistic transaction, or an optimistic patch removal — the cache sets `broadcastRequested`. The `QueryManager.maybeRebroadcastQueriesAsync` is then invoked (as the `_maybeRebroadcast` `onData` callback appended to every non-loading result) and, if the cache reports `shouldBroadcast`, iterates over the live `queries` registry, diffing each query's cached data against its `latestResult` and pushing changed results back into their streams with `fromRebroadcast: true`.

Two guards make this efficient and safe. `isRebroadcastSafe` gates each query on both its `Policies.allowsRebroadcasting` (false for `noCache` fetch or `ignoreAll` cache-reread) and its lifecycle (only `pending`, `completed`, `polling`, `pollingStopped` qualify). The `diffQueryResultCache` and `ignoreQueryResults` maps deduplicate work across queries that share the same underlying `Request`, so identical operations are denormalized and compared only once. The `exclude` parameter skips the very query that triggered the rebroadcast, avoiding redundant self-notification.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L581-L658), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L84-L97), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L173-L175)

```mermaid
sequenceDiagram
    participant Caller
    participant Cache
    participant QM as QueryManager
    participant OQ as ObservableQuery(s)
    participant S as Stream listeners

    Note over OQ: a result is added (network/optimistic)
    OQ->>OQ: addResult(result)
    OQ->>S: controller.add(result)
    OQ->>QM: _maybeRebroadcast (onData)
    QM->>Cache: shouldBroadcast(claimExecution:true)
    alt broadcast requested & no inflight txns
        loop each registered query (not excluded, isRebroadcastSafe)
            QM->>Cache: readQuery(request, optimistic)
            QM->>QM: _cachedDataHasChangedForAsync (deep equals)
            alt data changed
                QM->>OQ: addQueryResult(fromRebroadcast:true)
                OQ->>S: controller.add(cached result)
            end
        end
    end
```

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L593-L672), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L531-L547), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L89-L97)

The change detection itself is asynchronous and pluggable. `_cachedDataHasChangedForAsync` short-circuits to `true` when `alwaysRebroadcast` is set on the manager, otherwise it compares `latestResult.data` to the freshly read cached data using `gqlAsyncDeepEquals` — an isolate-friendly hook that defaults to the synchronous `gqlDeepEquals` (`DeepCollectionEquality`). This async comparison is why the whole routine is `...Async` and why the `QueryManager` exposes both a synchronous and an asynchronous equality function.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L660-L672), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L24-L36)

## Polling and the QueryScheduler

Polling is delegated to the injected `QueryScheduler`. `startPolling` (invoked automatically by `fetchResults` when a `pollInterval` is present, or manually) refuses `cacheFirst`/`cacheOnly` policies, sets the lifecycle to `polling`, and registers the query with the scheduler. The scheduler groups queries by `Duration` and drives a single `Timer.periodic` per distinct interval; on each tick `fetchQueriesOnInterval` prunes stale ids and calls `queryManager.refetchQuery` for each. With `deduplicatePollers` enabled, queries sharing the same `Request` collapse to the single fastest interval, avoiding redundant network chatter.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L357-L383), [scheduler.dart](packages/graphql_plus/lib/src/scheduler/scheduler.dart#L27-L64)

## Refetch, fetchMore, and Close Semantics

Three lifecycle-aware operations round out the class. `refetch` is gated by `isRefetchSafe` (query must be `completed`, `polling`, or `pollingStopped`), emits a `loading` result carrying forward prior data, then forces a network fetch via `refetchQuery`, which overrides any non-network `FetchPolicy`. `fetchMore` emits `loading`, then delegates to `fetchMoreImplementation`, which merges the new page through `FetchMoreOptions.updateQuery`, writes the merged data to cache, and re-adds the result (triggering a rebroadcast). `close` is lifecycle-aware: if side effects are pending and `force` is false, it only escalates to `sideEffectsBlocking`; otherwise it notifies the manager via `closeQuery`, stops polling, closes the controller, and sets `closed`.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L122-L154), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L229-L253), [fetch_more.dart](packages/graphql_plus/lib/src/core/fetch_more.dart#L15-L76), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L400-L429)

The interplay between `rebroadcastLocked` and bulk operations is a final detail worth noting: `refetchSafeQueries` sets `rebroadcastLocked = true` to suppress the storm of rebroadcasts that many simultaneous refetches would otherwise trigger, then issues a single `maybeRebroadcastQueriesAsync` once they all settle.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L77-L78), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L508-L518)

## Where to Go Next

To understand the policies that gate rebroadcast and eager resolution in depth, continue to [Fetch Policies and Error Policies](10-fetch-policies-and-error-policies). For the full result data model behind `latestResult`, `isConcrete`, and `MultiSourceResult`, see [Options and QueryResult Data Model](11-options-and-queryresult-data-model). The pagination and cancellation flows that build on `fetchMore` and `close` are covered in [Operation Cancellation and fetchMore Pagination](12-operation-cancellation-and-fetchmore-pagination), while the cache side of the rebroadcast cycle — `broadcastRequested`, optimistic transactions, and normalization — is detailed in [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject) and [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling).