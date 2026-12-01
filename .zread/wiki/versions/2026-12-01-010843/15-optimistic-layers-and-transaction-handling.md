Optimistic updates in `graphql_plus` are not a special case bolted onto the mutation path — they are a **read-time overlay** over the normalized store, implemented as an ordered list of immutable patches that are merged into every entity read and discarded wholesale when the authoritative network result lands. This page documents that subsystem end to end: the `OptimisticProxy`/`OptimisticPatch` data model, the merge semantics of `readNormalized`, the hierarchical patch-id scheme that makes cleanup race-safe, the broadcast gating that prevents UI thrash while transactions are in flight, and the policy surface (`CacheRereadPolicy`, `PartialDataCachePolicy`) that decides whether a consumer ever sees the overlay at all. The architectural intent is stated plainly in the repository's own notes: the cache "implements a layered optimism system similar to apollo, allowing for clean separation of the optimistic data from each mutation that is then merged at read time."
Sources: [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L67-L86)

## Two Mechanisms, One Overlay

Advanced readers consistently conflate two independent features that both produce `QueryResultSource.optimisticResult`. They share the same storage overlay but have different triggers, different patch ids, and different owners. The first is the **`optimisticResult` option**, declared once on `BaseOptions` as an eagerly injected result for the operation stream, and the second is the mutation **`update` callback**, typed as `OnMutationUpdate<TParsed>` and invoked with the `GraphQLDataProxy` that the user writes into. The former is resolved by the `QueryManager` and keyed by the operation's `queryId`; the latter is resolved by `MutationCallbackHandler` and keyed by the *child* id `'${queryId}.update'`. Both funnel into the identical entrypoint, `GraphQLCache.recordOptimisticTransaction`, which is the only way a patch is ever created.

Sources: [mutation_options.dart](packages/graphql_plus/lib/src/core/mutation_options.dart#L10-L16), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L549-L579), [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L48-L49)

The diagram below shows the overlay stack as it exists at read time. Read the bottom box as the durable truth (`Store`), and each box above it as a transient, id-tagged delta; a denormalizing read walks upward and merges every layer it encounters.

```mermaid
flowchart TD
    subgraph Read["readQuery / readFragment (optimistic: true)"]
        R["NormalizingDataProxy.denormalizeOperation"]
    end
    subgraph Overlay["optimisticPatches (ascending order)"]
        P1["OptimisticPatch('1')"]
        P2["OptimisticPatch('1.update')"]
        P3["OptimisticPatch('2')"]
    end
    S["Store (InMemoryStore / HiveStore)"]
    R --> P1 --> P2 --> P3 --> S
    P2 -. "removed with '1'" .-> P1
```

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L99-L137), [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L81-L99)

## The Patch Data Model

A patch is deliberately minimal: an `id` used for identity and hierarchical cleanup, and a `data` map from normalized `dataId` (for example `User:4`) to a nullable entity map. `OptimisticPatch` is `@immutable` and its `data` is a `HashMap`, so recording a patch captures the transaction's writes by reference at the moment the transaction returns — subsequent user mutations of the same map would be visible, which is why the proxy is handed to user code exactly once. The user never constructs a patch directly; the `CacheTransaction` typedef is `GraphQLDataProxy Function(GraphQLDataProxy proxy)`, and the proxy handed in is an `OptimisticProxy`.

Sources: [_optimistic_transactions.dart](packages/graphql_plus/lib/src/cache/_optimistic_transactions.dart#L14-L24)

`OptimisticProxy` extends `NormalizingDataProxy`, which means it inherits the full denormalization/normalization machinery — `readQuery`, `readFragment`, `writeQuery`, `writeFragment` — and only overrides the two primitives that differ: where normalized entities are read from, and where they are written to. Its `data` field is a private-by-convention `HashMap<String, Map<String, dynamic>?>`, entirely separate from the cache's `Store`; a `TODO` in the source flags the possibility of backing patches with a `Store` instead. Every normalization input (`typePolicies`, `possibleTypes`, `dataIdFromObject`, `sanitizeVariables`) is proxied from the owning cache, so an optimistic write normalizes with exactly the same identity rules as a real one.

Sources: [_optimistic_transactions.dart](packages/graphql_plus/lib/src/cache/_optimistic_transactions.dart#L26-L58), [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L13-L52)

| Dimension | `GraphQLCache` | `OptimisticProxy` |
| --- | --- | --- |
| Backing storage | `Store` (`InMemoryStore` default, `HiveStore` recommended) | In-memory `HashMap` held by the patch |
| Lifetime | Client lifetime | Until `removeOptimisticPatch` for its id (or parent id) |
| `readNormalized` | Store value, then merge all patches | Own `data[rootId]`, falling through to the cache's optimistic read |
| `writeNormalized` | Deep-merges into the store | Deep-merges into the patch map |
| `acceptPartialData` | `partialDataPolicy == accept` | `partialDataPolicy != reject` |
| Broadcast intent | `broadcastRequested` flag | Same flag, OR-ed into the cache on record |

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L41-L59), [_optimistic_transactions.dart](packages/graphql_plus/lib/src/cache/_optimistic_transactions.dart#L41-L85)

The fall-through in `OptimisticProxy.readNormalized` is subtle and worth reading twice: when `optimistic` is `false` it delegates straight to the cache with `optimistic: false`, and when it is `true` it prefers its own entity and only then consults `cache.readNormalized(rootId, optimistic: true)`. The comment in the source notes that this is not an infinite recursion, because the cache's merge loop tests `patch.data.containsKey(rootId)` before touching the patch.

Sources: [_optimistic_transactions.dart](packages/graphql_plus/lib/src/cache/_optimistic_transactions.dart#L60-L69)

## Read-Time Merge Semantics

`GraphQLCache.readNormalized` is the single place where optimism becomes visible. It seeds `value` from the store, returns immediately if `optimistic` is `false`, and otherwise iterates `optimisticPatches` in insertion order, deep-merging each patch's entity with `deeplyMergeLeft` when both sides are maps and overwriting outright when they are not mergeable. Because iteration is ascending, **later patches win conflicts**, which is documented on the field itself: "data in `last` will overwrite that in `first` if there is a conflict." `deeplyMergeLeft` recurses into nested maps and replaces lists and scalars wholesale, so list-shaped optimistic edits are always a full replacement rather than an element-wise merge.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L99-L137), [helpers.dart](packages/graphql_plus/lib/src/utilities/helpers.dart#L38-L52)

The consequence is that optimism is expressed at the **entity** granularity, not the operation granularity. A patch that touches `C:6` is visible to every watched query whose selection set reaches `C:6`, and a patch that writes a subset query is merged field-by-field into a superset query's denormalized output. The cache test suite pins both behaviors: a nested normalized fragment update changes the top-level operation result, and a subset query "partially overrides" the superset query while leaving untouched fields intact.

Sources: [graphql_cache_test.dart](packages/graphql_plus/test/cache/graphql_cache_test.dart#L236-L281)

Note also that a *write* through any proxy reads optimistically during normalization: `writeQuery` and `writeFragment` pass `read: (dataId) => readNormalized(dataId)` with the default `optimistic: true`. Custom `TypePolicy` reads therefore observe the overlay, which is exactly what makes optimistic patches composable with read-modify-write type policies.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L122-L143)

## Recording a Transaction

`recordOptimisticTransaction` is four steps long and the ordering matters. It increments `inflightOptimisticTransactions`, invokes the user transaction with a fresh `OptimisticProxy`, **casts the return value to `OptimisticProxy`**, conditionally appends the resulting patch, propagates the proxy's broadcast intent, and finally decrements the counter. The cast is a hard contract: a transaction shaped `(proxy) => proxy..writeQuery(...)` satisfies it, while one that returns the outer cache (or `null`) throws a `TypeError` at the boundary rather than silently recording nothing.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L178-L199)

Two properties follow directly from that sequence. First, the counter brackets the transaction synchronously, so a transaction that only *reads* leaves `inflightOptimisticTransactions` back at zero and — because nothing set `broadcastRequested` — requests no rebroadcast; the test suite asserts precisely this, expecting an empty patch (`{}`) and `broadcastRequested == false` after a read-only transaction. Second, there is **no `try`/`finally`**: if the user's transaction throws, the exception escapes `recordOptimisticTransaction`, the patch is never appended, and the inflight counter is left incremented, which would stall all future broadcasts until the counter is otherwise corrected. Treat transaction bodies as must-not-throw.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L188-L199), [graphql_cache_test.dart](packages/graphql_plus/test/cache/graphql_cache_test.dart#L142-L181)

Broadcast intent is not automatic. `writeQuery` and `writeFragment` set `broadcastRequested = true` only when their `broadcast` argument is not `false`, and `recordOptimisticTransaction` ORs that into the cache flag at record time. A transaction that mutates nothing, or that explicitly suppresses broadcast, produces a patch that is invisible to the rebroadcast scheduler until some *other* cache write requests one.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L54-L59), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L194-L197)

## Hierarchical Patch Ids and Race Safety

Patch ids are strings, and a single `.` in the id encodes a parent/child relationship. `_parentPatchId` splits on `'.'` and returns the first segment when more than one exists; `_patchExistsFor` does a linear scan; `_safeToAdd` returns `true` when the id has no parent **or** the parent patch is still present. The documented contract is one level of hierarchy: a patch with id `$queryId.child` is removed together with `$queryId`, and — critically — "if the update somehow fails to complete before the root response is removed, it will still be called, but the result will not be added." That is the race guard: a slow optimistic update arriving after the server already answered is executed for its side effects but **discarded** rather than resurrected on top of authoritative data.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L155-L199)

| Patch id | Created by | Removed when |
| --- | --- | --- |
| `'1'` | `_getOptimisticQueryResult` for the `ObservableQuery` with `queryId == '1'` | `removeOptimisticPatch('1')` on that query's network result |
| `'1.update'` | `MutationCallbackHandler._optimisticUpdate` for the same query | Same call — `_parentPatchId('1.update') == '1'` |
| `'0'` | One-off `client.mutate` / `client.query` (`_oneOffOpId`) | `removeOptimisticPatch('0')` in `_resolveQueryOnNetwork` |

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L70-L71), [mutation_options.dart](packages/graphql_plus/lib/src/core/mutation_options.dart#L176-L192)

The `update` handler is explicit that it does not own its own cleanup: "optimistic patches will be cleaned up by the query_manager … because our patch id is prefixed with `'${observableQuery.queryId}.'`, it will be discarded along with the `observableQuery.queryId` patch," with a `TODO` acknowledging the implicit coupling to the patch-id system. This is what allows a mutation to layer an `update` on top of an `optimisticResult` without either the widget or the user having to sequence two removals.

Sources: [mutation_options.dart](packages/graphql_plus/lib/src/core/mutation_options.dart#L181-L198)

## Removal Is the Rollback

There is no inverse-operation log and no explicit rollback API. `removeOptimisticPatch` collects every patch whose id equals `removeId` **or** whose parent equals `removeId`, returns early when the set is empty, removes them with `removeWhere`, and sets `broadcastRequested = true`. The early return is a deliberate optimization — the comment states it exists "to prevent unnecessary rebroadcasts" when nothing was actually removed. Because removal only shrinks the overlay, the next optimistic read naturally resolves to the next-lower layer, which is the entire rollback semantics; the test named `.removeOptimisticPatch results in data from lower layers on readQuery` asserts that removing two child patches restores the base operation data exactly.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L201-L227), [graphql_cache_test.dart](packages/graphql_plus/test/cache/graphql_cache_test.dart#L283-L296)

The single production call site is in `_resolveQueryOnNetwork`, placed **after** the try/catch that wraps the network round trip and **before** the cache reread and `addQueryResult`. Placement is the whole point: whether the request succeeded, failed, timed out, or was cancelled, the optimistic layer for that `queryId` is torn down, the authoritative (or empty) result is written to the store, and the concrete result is pushed to the stream. A failed mutation therefore does not leave phantom data behind — it leaves the pre-mutation cache state, rebroadcast to observers.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L262-L398)

## Broadcast Gating

Recording and removing patches only *request* a broadcast; the `QueryManager` decides when to execute one. `GraphQLCache` tracks `inflightOptimisticTransactions` (documented as "does not track network calls") and exposes `shouldBroadcast({bool claimExecution = false})`, which returns `true` only when the counter is zero **and** `broadcastRequested` is set, optionally clearing the flag as it claims the work. `maybeRebroadcastQueriesAsync` is the consumer: it bails on `rebroadcastLocked` unless forced, claims the broadcast, snapshots the query registry, skips queries that are excluded or not `isRebroadcastSafe`, denormalizes each remaining query with `optimistic: query.options.policies.mergeOptimisticData`, and emits only those whose data actually changed according to `gqlAsyncDeepEquals`.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L77-L97), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L581-L672)

The scheduler hooks in as the **last** `onData` callback on every `ObservableQuery`, appended after user callbacks so that cache edits made by those callbacks are visible to the diff, and skipped entirely when `fromRebroadcast` is set to avoid recursive broadcast loops. It also short-circuits when a result carries an exception and no data and there are no callbacks, on the grounds that there is nothing to rebroadcast.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L93-L108), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L317-L331)

The sequence below traces a single optimistic mutation issued through a watched mutation, which is the configuration `graphql_flutter` uses. The prerequisite for reading it is the patch-id table above: the eager result creates `'1'`, the user `update` creates `'1.update'`, and one removal clears both.

```mermaid
sequenceDiagram
    participant U as User code
    participant OQ as ObservableQuery('1')
    participant QM as QueryManager
    participant C as GraphQLCache
    participant L as Link
    U->>OQ: runMutation(vars, optimisticResult: data)
    OQ->>QM: fetchResults()
    QM->>C: recordOptimisticTransaction(write, '1')
    C-->>QM: patch '1' + broadcastRequested
    QM->>OQ: addResult(optimistic)
    OQ->>U: onData → update → record '1.update'
    OQ->>QM: maybeRebroadcastQueriesAsync (excluded)
    QM->>L: request
    L-->>QM: response or failure
    QM->>C: writeQuery(network data)
    QM->>C: removeOptimisticPatch('1') clears '1' and '1.update'
    QM->>OQ: addResult(concrete)
    OQ->>QM: maybeRebroadcastQueriesAsync
    QM->>C: readQuery(optimistic per policy)
    QM-->>U: updated watchers
```

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L402-L480), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L384-L397), [mutation_options.dart](packages/graphql_plus/lib/src/core/mutation_options.dart#L199-L217)

Two guards protect result ordering under this concurrency. `ObservableQuery.addResult` drops any result whose timestamp predates `latestResult`, with the comment "don't overwrite results due to some async/optimism issue," and `_cachedDataHasChangedForAsync` returns `false` when either the cached data or the latest result is null, suppressing spurious emissions.

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L263-L288), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L660-L672)

## Policy Surface

Whether the overlay is ever observed is a policy question, answered by `CacheRereadPolicy`. `mergeOptimistic` merges optimistic data before returning, `ignoreOptimisitic` (spelling as in the source) ignores the overlay but still permits non-optimistic rebroadcasts, and `ignoreAll` ignores cache data entirely and never rebroadcasts. `Policies.mergeOptimisticData` is the single derived boolean the execution engine consults, and `Policies.allowsRebroadcasting` is `false` when either `FetchPolicy.noCache` or `CacheRereadPolicy.ignoreAll` is set.

Sources: [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L93-L138), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L173-L175)

| Action | Default `FetchPolicy` | Default `CacheRereadPolicy` | Sees optimistic overlay |
| --- | --- | --- | --- |
| `watchQuery` | `cacheAndNetwork` | `mergeOptimistic` | Yes |
| `query` | `cacheFirst` | `mergeOptimistic` | Yes |
| `subscribe` | `networkOnly` | `mergeOptimistic` | Yes (eager read only) |
| `watchMutation` | `networkOnly` | `ignoreAll` | No |
| `mutate` | `networkOnly` | `ignoreAll` | No |

Sources: [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L182-L281)

The mutation defaults are the interesting asymmetry: a mutation's own result must not be rewritten by subsequent mutations, a problem tracked upstream as issue #774 and described in the client source as a "stop-gap solution to the problems created by the reliance of `graphql_flutter` on `ObservableQuery` for mutations." The same `mergeOptimisticData` flag also gates the post-write reread: `attemptCacheWriteFromResponse` returns `true` only when the write succeeded **and** the policy merges optimistic data, which is what triggers `attempCacheRereadIntoResult` to re-denormalize the just-written entity set with the overlay applied.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L127-L137), [_query_write_handling.dart](packages/graphql_plus/lib/src/core/_query_write_handling.dart#L41-L114)

## Partial Data and Error Surfacing

Optimistic writes are the one place where structurally incomplete data is tolerated by default. `PartialDataCachePolicy.acceptForOptimisticData` is the default and is documented as "the best balance between safety and usability," and `OptimisticProxy.acceptPartialData` is more permissive than the cache's own getter (`!= reject` versus `== accept`), so a `reject` cache still accepts optimistic deltas. Under `acceptPartialData`, `normalize` fills missing fields of a structurally valid result with `null` instead of throwing; under `reject`, a malformed optimistic payload raises `PartialDataException`, which `_writeQueryOrSetExceptionOnQueryResult` converts to a `MismatchedDataStructureException` for client-supplied data and an `UnexpectedResponseStructureException` for server responses, merging it into the `QueryResult.exception` rather than throwing.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L47-L59), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L230-L244), [_optimistic_transactions.dart](packages/graphql_plus/lib/src/cache/_optimistic_transactions.dart#L37-L43), [_query_write_handling.dart](packages/graphql_plus/lib/src/core/_query_write_handling.dart#L17-L95)

Failures inside the user's `update` are not isolated: `_optimisticUpdate` calls `recordOptimisticTransaction` without a guard, and the `update` wrapper only branches on `result.isOptimistic` before delegating. An exception thrown by user `update` code therefore propagates out of the `onData` callback chain, and — per the missing `try`/`finally` noted earlier — leaves the inflight counter elevated. The defensive comment "this is also done in query_manager, but better safe than sorry" refers to patch creation, not to error containment.

Sources: [mutation_options.dart](packages/graphql_plus/lib/src/core/mutation_options.dart#L181-L217), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L321-L336)

## Inspecting and Testing the Overlay

Both `optimisticPatches` and `broadcastRequested` are annotated `@protected` plus `@visibleForTesting` (the latter also on `NormalizingDataProxy`), and `inflightOptimisticTransactions` is `@protected`. In practice this means tests assert on layer state directly — patch count, patch id, patch data — while production code must go through `recordOptimisticTransaction` / `removeOptimisticPatch` and the `shouldBroadcast` gate. The canonical suite is the `.recordOptimisticTransaction` group, which covers read pass-through, the write/read round trip, per-entity merge behavior against a non-optimistic baseline, nested-fragment propagation, subset-over-superset merging, and hierarchical removal.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L81-L106), [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L54-L59), [graphql_cache_test.dart](packages/graphql_plus/test/cache/graphql_cache_test.dart#L133-L298)

For application-level debugging, the client exposes `readQuery(request, optimistic: false)` and `readFragment(fragmentRequest, optimistic: false)` as pass-throughs, which is the cleanest way to answer "is this data real or optimistic?" without touching internals. `writeQuery` on the client additionally fires `maybeRebroadcastQueriesAsync` immediately, unlike a direct cache write, which must wait for the manager to check in.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L336-L354), [data_proxy.dart](packages/graphql_plus/lib/src/cache/data_proxy.dart#L44-L52)

## Where to Go Next

The overlay described here is the substrate that [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject) and [Direct Cache Access via the GraphQLDataProxy API](16-direct-cache-access-via-the-graphqldataproxy-api) build on; the rebroadcast loop that surfaces layer changes is dissected in [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design), and the policy matrix that decides overlay visibility is expanded in [Fetch Policies and Error Policies](10-fetch-policies-and-error-policies). For the widget-level wiring that turns `runMutation` into child patches, see [Hooks API: useQuery, useMutation, and useSubscription](23-hooks-api-usequery-usemutation-and-usesubscription).