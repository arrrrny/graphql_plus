The `GraphQLDataProxy` API is the escape hatch between your application logic and the normalized store. Rather than forcing every cache interaction through a network round trip, it exposes four primitives — `readQuery`, `writeQuery`, `readFragment`, and `writeFragment` — that let you read and write **denormalized data** in the shape your UI expects, while the library silently converts it to the normalized entity format underneath. This page explains the interface contract, the class hierarchy that implements it, the rebroadcast lifecycle that keeps watched queries in sync, and the failure modes you must handle. It is the foundation for the mutation `update` callback and for the [Fragment Read and Write Operations](17-fragment-read-and-write-operations) that build on it.

Sources: [data_proxy.dart](packages/graphql_plus/lib/src/cache/data_proxy.dart#L1-L150)

## The Four Primitives and Their Contracts

`GraphQLDataProxy` is an `abstract class` declaring exactly four methods, split symmetrically between reads and writes, and between whole-query and fragment scopes. Reads return `Map<String, dynamic>?` — nullable because a query whose data cannot be fully constructed from the cache yields `null` rather than a partial result. Writes return `void` and accept a required `data` map plus an optional `broadcast` flag. The interface is intentionally small; all normalization complexity lives in the implementations.

| Method | Scope | Input | Returns | Side Effect |
| --- | --- | --- | --- | --- |
| `readQuery` | Root query id | `Request`, `optimistic` | `Map<String, dynamic>?` | None |
| `readFragment` | Arbitrary entity id | `FragmentRequest`, `optimistic` | `Map<String, dynamic>?` | None |
| `writeQuery` | Root query id | `Request`, `data`, `broadcast` | `void` | Normalizes + flags rebroadcast |
| `writeFragment` | Arbitrary entity id | `FragmentRequest`, `data`, `broadcast` | `void` | Normalizes + flags rebroadcast |

The `optimistic` parameter on reads defaults to `true`, meaning optimistic layers written to the cache are folded into the result; passing `optimistic: false` reads only the committed base store. The `broadcast` parameter on writes defaults to `true`; setting it to `false` writes the data without requesting that active `ObservableQuery` instances be notified. The doc comments are explicit that a write will throw a `PartialDataException` when the `data` structure does not match the request's `operation.document`, or a `CacheMisconfigurationException` when the write fails for another reason.

Sources: [data_proxy.dart](packages/graphql_plus/lib/src/cache/data_proxy.dart#L99-L150)

## Class Hierarchy: From Abstract Contract to Concrete Store

The proxy is not a single class but a three-layer inheritance chain, each layer adding a specific responsibility. This separation is the key architectural insight: the **interface** defines *what* cache access means, the **normalizing layer** defines *how* denormalization/normalization works, and the **concrete classes** define *where* the bytes actually live and how optimistic reads are resolved.

```mermaid
classDiagram
    class GraphQLDataProxy {
        <<abstract>>
        +readQuery(Request, optimistic) Map?
        +readFragment(FragmentRequest, optimistic) Map?
        +writeQuery(Request, data, broadcast) void
        +writeFragment(FragmentRequest, data, broadcast) void
    }
    class NormalizingDataProxy {
        <<abstract>>
        +typePolicies
        +possibleTypes
        +dataIdFromObject
        +broadcastRequested
        #readNormalized(rootId, optimistic) Map?
        #writeNormalized(dataId, value) void
    }
    class GraphQLCache {
        +Store store
        +PartialDataCachePolicy partialDataPolicy
        +shouldBroadcast(claimExecution) bool
        +recordOptimisticTransaction(tx, id) void
    }
    class OptimisticProxy {
        +HashMap data
        +asPatch(id) OptimisticPatch
    }
    class GraphQLClient {
        +Link link
        +GraphQLCache cache
        +QueryManager queryManager
    }
    GraphQLDataProxy <|-- NormalizingDataProxy
    NormalizingDataProxy <|-- GraphQLCache
    NormalizingDataProxy <|-- OptimisticProxy
    GraphQLDataProxy <|-- GraphQLClient
```

`NormalizingDataProxy` implements all four public methods by delegating to the `normalize` package's `denormalizeOperation`, `denormalizeFragment`, `normalizeOperation`, and `normalizeFragment`. It leaves two abstract protected hooks — `readNormalized(rootId, {optimistic})` and `writeNormalized(dataId, value)` — for subclasses to supply the actual storage behavior. This is where the "key differentiating factor for an implementing cache or proxy is usually how they handle optimistic reads" comment applies. `GraphQLCache` provides those hooks against a `Store` (defaulting to `InMemoryStore`, with `HiveStore` recommended for persistence), while `OptimisticProxy` provides them against an in-memory `HashMap` patch.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L13-L120), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L30-L153), [_optimistic_transactions.dart](packages/graphql_plus/lib/src/cache/_optimistic_transactions.dart#L26-L88)

## How the Client Exposes the Proxy

`GraphQLClient` itself `implements GraphQLDataProxy`, so the client instance *is* a data proxy — there is no separate `client.proxy` getter to reach for. The four methods are thin pass-throughs to `cache`, with one critical addition: the write methods trigger an immediate rebroadcast, which the cache alone cannot do. As the source comments emphasize, "only `GraphQLClient` can immediately call for a query rebroadcast. if you request a rebroadcast directly from the cache, it still has to wait for the client to check in on it."

```dart
// The client is the proxy — call directly.
client.writeQuery(queryRequest, data: queryData, broadcast: false);
final data = client.readQuery(queryRequest, optimistic: false);

// Fragments use a FragmentRequest carrying idFields.
client.writeFragment(fragmentRequest, data: fragmentData);
final frag = client.readFragment(fragmentRequest);
```

The write methods call the cache and then `queryManager.maybeRebroadcastQueriesAsync()`. The read methods simply forward to the cache. This asymmetry is deliberate: reads are pure and cheap, while writes must reconcile the change with every active watcher.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L53), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L336-L368)

## The Rebroadcast Lifecycle

Understanding direct cache access requires understanding what happens *after* a write. Writes do not synchronously push data to watchers; they set a flag and let the `QueryManager` decide when to reconcile. The `broadcastRequested` flag lives on `NormalizingDataProxy` and is set to `true` by default on every `writeQuery`/`writeFragment`. The `GraphQLCache.shouldBroadcast` gate then only permits a broadcast when there are no in-flight optimistic transactions, preventing half-applied optimistic patches from leaking to the UI.

```mermaid
sequenceDiagram
    participant App
    participant Client as GraphQLClient
    participant Cache as GraphQLCache
    participant QM as QueryManager
    participant OQ as ObservableQuery

    App->>Client: writeQuery(request, data)
    Client->>Cache: writeQuery(request, data)
    Cache->>Cache: normalizeOperation → writeNormalized
    Cache->>Cache: broadcastRequested = true
    Client->>QM: maybeRebroadcastQueriesAsync()
    QM->>Cache: shouldBroadcast(claimExecution: true)
    alt no inflight optimistic txns
        Cache-->>QM: true (clears flag)
        QM->>Cache: readQuery(asRequest, optimistic)
        QM->>OQ: addQueryResult (if data changed)
        OQ-->>App: new streamed result
    else blocked
        Cache-->>QM: false
    end
```

The `shouldBroadcast` method returns `true` only when `inflightOptimisticTransactions == 0 && broadcastRequested`, and when `claimExecution: true` it resets the flag. `maybeRebroadcastQueriesAsync` then denormalizes each safe, non-excluded query via `cache.readQuery`, diffs against the last result, and emits only to queries whose data actually changed. The `force` parameter and `alwaysRebroadcast` client flag can bypass the diff check for legacy behavior.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L54-L59), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L84-L97), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L593-L640)

## Building Requests: Request, Fragment, and idFields

The direct cache API speaks in `gql_link` `Request` and `FragmentRequest` objects rather than `Options`. This keeps the API decoupled from the query/mutation option types while remaining familiar. A `Request` wraps an `Operation(document, operationName)` plus `variables`; it can be built manually or obtained from any options object via `options.asRequest`, or from an `Operation` via the `asRequest()` extension. A `FragmentRequest` bundles a `Fragment(document, fragmentName)` with `idFields` — the identity map (usually `{__typename, id}`) that tells normalization *which* entity to target — and optional `variables`.

| Type | Purpose | Key Fields | Helper |
| --- | --- | --- | --- |
| `Request` | Query read/write target | `operation`, `variables` | `options.asRequest`, `Operation.asRequest()` |
| `Fragment` | Reusable selection set | `document`, `fragmentName?` | `Fragment.asRequest(idFields)` |
| `FragmentRequest` | Fragment read/write target | `fragment`, `idFields`, `variables` | `Fragment.asRequest(...)` |

When a `document` contains more than one fragment definition, `fragmentName` must be set on the `Fragment` to disambiguate. Both `Request` and `FragmentRequest` expose a `validatesStructureOf(data)` extension used internally to decide whether a `PartialDataException` should be rethrown as-is (a genuine data mismatch) or wrapped as a `CacheMisconfigurationException` (the structure is valid, so the fault is in cache configuration).

Sources: [fragment.dart](packages/graphql_plus/lib/src/cache/fragment.dart#L10-L145), [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L74-L83)

## Optimistic Reads and the OptimisticProxy

The `optimistic` flag on reads is not cosmetic — it changes which layer is consulted. `GraphQLCache.readNormalized` starts from `store.get(rootId)` and, when `optimistic` is `true`, folds in every recorded `OptimisticPatch` via `deeplyMergeLeft`, so the caller sees pending optimistic mutations as if already applied. `OptimisticProxy`, used inside `recordOptimisticTransaction`, does the inverse: it reads its own patch `data` first and falls back to the cache, and writes into its own `HashMap` rather than the store. This is why the mutation `update` callback receives a `GraphQLDataProxy` — it is actually an `OptimisticProxy` scoped to the current transaction, and any `writeQuery`/`writeFragment` performed there becomes an optimistic patch identified by the mutation's layer id.

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L108-L199), [_optimistic_transactions.dart](packages/graphql_plus/lib/src/cache/_optimistic_transactions.dart#L14-L88), [mutation_options.dart](packages/graphql_plus/lib/src/core/mutation_options.dart#L10-L15)

## Failure Modes and Exception Handling

Writes are validated against the request's document structure through the `normalize` package. If normalization throws a `PartialDataException`, the proxy checks `request.validatesStructureOf(data)`: when the structure *is* valid, the exception is wrapped in a `CacheMisconfigurationException` (carrying the original exception, stack trace, request/fragmentRequest, and data); when the structure is invalid, the original `PartialDataException` is rethrown. This bifurcation lets you distinguish "you passed the wrong shape" from "your type policies / dataIdFromObject are misconfigured." Reads, by contrast, return `null` rather than throwing when partial data cannot be assembled, because `handleException: true` is passed to denormalization with the intent of returning `null` on incomplete data.

| Exception | Trigger | Meaning |
| --- | --- | --- |
| `PartialDataException` | `data` structure mismatches the document | You supplied the wrong shape |
| `CacheMisconfigurationException` | Structure valid but write still failed | Type policies / cache setup fault |
| `null` read result | Query cannot be fully denormalized | Data absent or incomplete (not an error) |

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L122-L197), [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L44-L110), [fragment.dart](packages/graphql_plus/lib/src/cache/fragment.dart#L116-L144)

## Where This API Is Used

Beyond manual application code, the `GraphQLDataProxy` contract is the seam through which the library performs cache-side effects. The mutation `update` callback (`OnMutationUpdate`) receives a `GraphQLDataProxy` so you can apply server results to the cache by hand. The optimistic transaction machinery (`CacheTransaction = GraphQLDataProxy Function(GraphQLDataProxy proxy)`) is defined entirely in terms of this interface. And the [Fragment Read and Write Operations](17-fragment-read-and-write-operations) page builds directly on `readFragment`/`writeFragment` for entity-scoped updates. For the surrounding normalization model, see [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject); for the optimistic layer lifecycle, see [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling).