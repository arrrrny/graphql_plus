Every operation executed by `graphql_plus` passes through two orthogonal decision layers before a `QueryResult` reaches your UI: a **FetchPolicy** that decides *where a result may come from* (cache, network, or both), and an **ErrorPolicy** that decides *what happens to GraphQL errors and the data that accompanies them*. Both are bundled with a third sibling, `CacheRereadPolicy`, into an immutable `Policies` container that is resolved per operation from `DefaultPolicies`, then consulted at precise points inside `QueryManager`. This page documents the policy vocabulary, the resolution order, and the exact branches in the execution engine that each value controls.

Sources: [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L5-L44), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L63-L91)

## The Three Policy Enums

`FetchPolicy` has exactly five members, and their semantics are asymmetric with respect to the cache write: `cacheFirst` reads cache and only hits the network on a miss, `cacheAndNetwork` emits the cached value (if any) and *then* the network value, `cacheOnly` never touches the network and fails on a miss, `noCache` always hits the network and **does not** write to the cache, and `networkOnly` always hits the network and **does** write. `ErrorPolicy` has three members — `none` (default) treats GraphQL errors like network errors and discards data, `ignore` keeps data but swallows the errors entirely, and `all` keeps both data and errors and writes both into the cache. `CacheRereadPolicy` governs optimistic merging: `mergeOptimistic`, `ignoreOptimisitic`, and `ignoreAll` (note the library's spelling of the middle member).

Sources: [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L22-L37), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L78-L121)

| Enum | Member | Cache read | Network | Cache write | Notes |
| --- | --- | --- | --- | --- | --- |
| `FetchPolicy` | `cacheFirst` | yes | on miss only | yes | stops at cache when data present |
| `FetchPolicy` | `cacheAndNetwork` | yes | always | yes | two emissions possible |
| `FetchPolicy` | `cacheOnly` | yes | never | n/a | `CacheMissException` on miss; invalid for subscriptions |
| `FetchPolicy` | `noCache` | no | always | **no** | also disables rebroadcast |
| `FetchPolicy` | `networkOnly` | no | always | yes | default for mutate/subscribe |
| `ErrorPolicy` | `none` | — | — | only if data survives | data dropped when errors present |
| `ErrorPolicy` | `ignore` | — | — | yes | errors never surfaced, `onError` suppressed |
| `ErrorPolicy` | `all` | — | — | yes | data + errors both cached |

Three pure predicates translate a `FetchPolicy` into engine behavior, and they are the vocabulary the rest of the codebase uses instead of raw comparisons. `shouldRespondEagerlyFromCache` is true for `cacheFirst`, `cacheAndNetwork`, and `cacheOnly`; `shouldStopAtCache` is true only for `cacheFirst` and `cacheOnly`; `willAlwaysExecuteOnNetwork` is true only for `noCache` and `networkOnly`. Note that `cacheAndNetwork` responds eagerly but does *not* stop at cache — that single distinction is what produces its two-phase emission.

Sources: [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L41-L61)

## Resolution Order: DefaultPolicies and withOverrides

Policies are never resolved ad hoc. `BaseOptions` accepts three loose parameters (`fetchPolicy`, `errorPolicy`, `cacheRereadPolicy`) and immediately folds them into a single `Policies` instance, so downstream code only ever inspects `options.policies` with convenience getters `fetchPolicy`, `errorPolicy`, and `cacheRereadPolicy` reading through it. `GraphQLClient` then merges the operation-level policies over the client-level defaults using `Policies.withOverrides`, where each `null` field falls back to the default rather than to a hardcoded constant, and finally calls `copyWithPolicies` on the options to produce a fully-populated immutable copy handed to `QueryManager`.

Sources: [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L16-L58), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L152-L156), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L121-L125)

| Client method | Default `Policies` | Rationale |
| --- | --- | --- |
| `watchQuery` | `cacheAndNetwork`, `none`, `mergeOptimistic` | immediate cache paint plus fresh network data |
| `watchMutation` | `networkOnly`, `none`, `ignoreAll` | stop-gap for `graphql_flutter` mutation widgets |
| `query` | `cacheFirst`, `none`, `mergeOptimistic` | one-shot reads prefer cache |
| `mutate` | `networkOnly`, `none`, `ignoreAll` | mutations must reach the server |
| `subscribe` | `networkOnly`, `none`, `mergeOptimistic` | subscription spec is flexible; `cacheOnly` is rejected |

`DefaultPolicies` is itself immutable and merged field-wise in its constructor via the private static defaults `_watchQueryDefaults`, `_queryDefaults`, `_mutateDefaults`, and `_subscribeDefaults`, so passing a partial override such as `DefaultPolicies(query: Policies(fetch: FetchPolicy.noCache))` still yields fully-specified policies for every method. Equality on both `Policies` and `DefaultPolicies` is deep, which matters because `BaseOptions` equality includes `policies` in its `properties` list — two options objects that differ only in fetch policy are correctly treated as distinct requests.

Sources: [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L247-L281), [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L86-L96)

## Decision Flow Inside QueryManager

The fetch policy is consumed in four distinct places. Understanding the flow requires seeing that a single call fans out into an **eagerResult** (resolved synchronously, possibly from cache) and an optional **networkResult** future, wrapped together in a `MultiSourceResult`.

```mermaid
flowchart TD
    A[options.policies resolved] --> B[_resolveQueryEagerly]
    B --> C{optimisticResult != null?}
    C -- yes --> D[optimistic QueryResult]
    C -- no --> E{shouldRespondEagerlyFromCache?}
    E -- no --> F[loading result]
    E -- yes --> G[read cache / reuse latestResult]
    G --> H{fetchPolicy == cacheOnly and still loading?}
    H -- yes --> I[CacheMissException result]
    H -- no --> J[eager result with cache source]
    D --> K{fetchQueryAsMultiSourceResult}
    F --> K
    J --> K
    I --> K
    K --> L{shouldStopAtCache and eager not loading?}
    L -- yes --> M[networkResult = null]
    L -- no --> N[_resolveQueryOnNetwork]
    N --> O[mapFetchResultToQueryResult: ErrorPolicy applied]
    O --> P{attemptCacheWriteFromResponse}
    P --> Q[maybe reread from cache]
```

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L235-L258), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L402-L480)

The eager phase first checks `options.optimisticResult` and, if absent, consults `shouldRespondEagerlyFromCache`. It prefers an already-deserialized `latestResult` from a matching `ObservableQuery` (looked up by request equality) and falls back to `cache.readQuery`. Only when the policy is `cacheOnly` and the result is still loading does it synthesize a `QueryResult` carrying a `CacheMissException`. The network phase is then gated by `shouldStopAtCache(policy) && !eagerResult.isLoading` — if that holds, `networkResult` is `null` and the operation is complete. `query` adds one more layer: with `cacheAndNetwork` and a non-loading eager result it returns the eager value immediately while the network future continues and triggers a rebroadcast on completion; every other policy awaits the network result.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L182-L199), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L242-L257), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L445-L457)

## ErrorPolicy Applied to the Response

`ErrorPolicy` is enforced in exactly one function, `mapFetchResultToQueryResult`, which runs on every network response for queries, mutations, and subscriptions alike. When `response.errors` is non-empty the switch decides the fate of both channels: `all` assigns errors *and* data, `ignore` assigns data only, and `none` (the `default` branch) assigns errors only. When there are no errors, data is assigned unconditionally. The resulting `QueryResult` receives its exception through `coalesceErrors(graphqlErrors: errors, raw: raw['errors'])`, which is why `ErrorPolicy.none` still surfaces GraphQL errors as an `OperationException` while discarding the partial data.

Sources: [response.dart](packages/graphql_plus/lib/src/utilities/response.dart#L5-L49)

Because `ErrorPolicy.none` leaves `queryResult.data == null` whenever errors are present, it indirectly controls persistence: `attemptCacheWriteFromResponse` returns `false` — skipping both the cache write and the subsequent reread — when either the fetch policy is `noCache` or the data is `null`. `ErrorPolicy.ignore` has a second, subtler effect: `WatchQueryOptions.onError` is only wired up when `errorPolicy != ErrorPolicy.ignore`, so ignored errors never reach the `onError` callback. Client-side and network exceptions are exempt from all of this; they are coalesced onto the `QueryResult` as they occur and can co-exist with data.

Sources: [_query_write_handling.dart](packages/graphql_plus/lib/src/core/_query_write_handling.dart#L51-L72), [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L485-L494), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L75-L77)

## Policy Overrides at Runtime

Policies are not immutable for the lifetime of an operation. `ObservableQuery.fetchResults` accepts an optional `fetchPolicy` that overrides the options' policy for that single request via `copyWithFetchPolicy`, leaving the stored options untouched. `refetch` deliberately overrides any non-network-only policy — refetching from cache is semantically meaningless — by routing through `QueryManager.refetchQuery`, which promotes the policy to `networkOnly` when `willAlwaysExecuteOnNetwork` is false. `fetchMore` respects `noCache` by skipping the client-side cache write of the merged page. `noCache` and `ignoreAll` also disable rebroadcasting entirely through `Policies.allowsRebroadcasting`, which `ObservableQuery.isRebroadcastSafe` checks before any cache-driven re-emission. Finally, polling is incompatible with `cacheFirst` and `cacheOnly`, and subscriptions assert that `cacheOnly` is not used.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L196-L227), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L494-L506), [fetch_more.dart](packages/graphql_plus/lib/src/core/fetch_more.dart#L41-L51), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L173-L175), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L160-L163), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L361-L364), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L92-L97)

## Where to Go Next

Policies only make sense once you have seen the data structures they act on, so continue with [Options and QueryResult Data Model](11-options-and-queryresult-data-model) for the full option surface and result shape. The streaming consequences of `cacheAndNetwork` and `allowsRebroadcasting` are covered in [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design), while the cache side of `noCache`, `cacheOnly`, and optimistic merging is detailed in [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject) and [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling). For the exception objects that `ErrorPolicy` gates, see [Exception Model and OperationException Wrapping](22-exception-model-and-operationexception-wrapping).