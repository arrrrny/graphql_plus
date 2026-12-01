Fragments are the mechanism by which `graphql_plus` lets you read and write **a subset of a single normalized entity** — rather than a whole operation rooted at `Query` — directly against the cache. Because a fragment is anchored to an entity identity instead of an operation root, the client exposes a dedicated `FragmentRequest` type and a pair of methods, `readFragment` and `writeFragment`, that mirror the query-based direct cache API while sidestepping network execution entirely. This page dissects that data model, the denormalize/normalize paths that power it, the rebroadcast semantics that distinguish client-level from cache-level calls, and the error behavior you can expect when the data you supply does not match the fragment's structure.

Sources: [fragment.dart](packages/graphql_plus/lib/src/cache/fragment.dart#L10-L24), [data_proxy.dart](packages/graphql_plus/lib/src/cache/data_proxy.dart#L99-L150)

## The Fragment and FragmentRequest Data Model

Two immutable value types anchor the entire fragment API. A **`Fragment`** wraps a `DocumentNode` that must contain at least one `FragmentDefinitionNode`, plus an optional `fragmentName` used to disambiguate documents that declare more than one fragment. A **`FragmentRequest`** then binds that fragment to the concrete cache entity it addresses through `idFields` (typically `{'__typename': ..., 'id': ...}`) and an optional `variables` map. Both types implement deep structural equality via `gqlDeepEquals`, which makes them safe to use as cache keys or in assertions.

| Type | Field | Purpose |
| --- | --- | --- |
| `Fragment` | `document` | Parsed GraphQL document containing the fragment definition(s) |
| `Fragment` | `fragmentName` | Selects one fragment when the document declares several |
| `FragmentRequest` | `fragment` | The `Fragment` to read or write |
| `FragmentRequest` | `idFields` | Identity of the target entity in the normalized store |
| `FragmentRequest` | `variables` | Variable values substituted into the fragment document |

Rather than constructing a `FragmentRequest` by hand, the `Fragment.asRequest` convenience method (marked `@experimental`) builds one from a fragment plus `idFields`, mirroring the `Operation.asRequest` helper available for queries. A companion extension, `FragmentDataValid.validatesStructureOf`, wraps `validateFragmentDataStructure` so you can cheaply check whether a `Map<String, dynamic>` conforms to the fragment's shape before attempting a write.

Sources: [fragment.dart](packages/graphql_plus/lib/src/cache/fragment.dart#L26-L59), [fragment.dart](packages/graphql_plus/lib/src/cache/fragment.dart#L116-L128)

## How Fragment I/O Differs from Query I/O

The `GraphQLDataProxy` interface defines four direct-cache methods — `readQuery`, `writeQuery`, `readFragment`, and `writeFragment` — and the fragment pair differs from the query pair in three structural ways. First, fragments are **never executed**: the API exists purely for consistency with the `gql_link` request style, so there is no network round trip. Second, a fragment cannot be derived from an `Options` object; you must supply `idFields` explicitly so the normalizer can locate the entity. Third, every read automatically injects `__typename` into the returned map, which means the data you read back is a superset of the fields you selected.

```mermaid
flowchart LR
    subgraph Query API
        QO[QueryOptions] -->|asRequest| QR[Request]
        QR --> RQ[readQuery / writeQuery]
    end
    subgraph Fragment API
        F[Fragment] -->|asRequest + idFields| FR[FragmentRequest]
        FR --> RF[readFragment / writeFragment]
    end
    RQ -->|root id: Query| Store[(Normalized Store)]
    RF -->|root id: entity idFields| Store
```

The practical consequence is that writing a fragment mutates the same normalized entity that a query may reference, so a subsequent `readQuery` reflects the change without any additional wiring — a property the test suite verifies explicitly by updating a nested `C` entity through a fragment and observing the top-level query result change.

Sources: [data_proxy.dart](packages/graphql_plus/lib/src/cache/data_proxy.dart#L99-L149), [graphql_cache_test.dart](packages/graphql_plus/test/cache/graphql_cache_test.dart#L68-L94)

## The Read Path: denormalizeFragment

`readFragment` is implemented once, in `NormalizingDataProxy`, and delegates to the `normalize` package's `denormalizeFragment`. The proxy supplies a `read` callback that fetches each normalized entity by `rootId` (honoring the `optimistic` flag), the cache's `typePolicies`, `possibleTypes`, and `dataIdFromObject`, and — crucially — the `idFields` and `fragmentName` from the request. The `handleException: true` argument ensures that a structurally incomplete read returns `null` rather than a partial map, unless `returnPartialData` is enabled (which it is not, by design, in production caches).

```mermaid
sequenceDiagram
    participant Caller
    participant Client as GraphQLClient
    participant Proxy as NormalizingDataProxy
    participant Cache as GraphQLCache
    Caller->>Client: readFragment(request, optimistic: true)
    Client->>Proxy: cache.readFragment(request)
    Proxy->>Proxy: denormalizeFragment(document, idFields, fragmentName)
    loop each entity id
        Proxy->>Cache: readNormalized(rootId, optimistic)
        Cache-->>Proxy: normalized entity (+ optimistic patches)
    end
    Proxy-->>Caller: denormalized Map (with __typename)
```

The `optimistic` flag defaults to `true`, meaning reads transparently fold in any recorded `OptimisticPatch` layers before returning. Setting `optimistic: false` bypasses those layers and reads the committed store directly, which is useful when you need the canonical server state mid-mutation.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L101-L120), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L108-L137)

## The Write Path: normalizeFragment and Rebroadcast

`writeFragment` mirrors the read path but calls `normalizeFragment`, passing the request's `data` alongside the same identity and policy arguments. On success it sets the internal `broadcastRequested` flag to `true` unless the caller passed `broadcast: false`. That flag is the hinge of the entire rebroadcast design: the cache itself never pushes updates; it merely records intent, and the `QueryManager` later calls `cache.shouldBroadcast(claimExecution: true)` to decide whether to rebroadcast to active `ObservableQuery` instances.

```mermaid
flowchart TD
    A[client.writeFragment] --> B[cache.writeFragment]
    B --> C[normalizeFragment]
    C -->|success| D[broadcastRequested = true]
    C -->|PartialDataException| E{validatesStructureOf?}
    E -->|yes| F[throw CacheMisconfigurationException]
    E -->|no| G[rethrow PartialDataException]
    D --> H[queryManager.maybeRebroadcastQueriesAsync]
    H --> I[cache.shouldBroadcast claimExecution]
    I --> J[rebroadcast to ObservableQuery watchers]
```

This two-phase design explains a subtle but important distinction: calling `writeFragment` **on the cache directly** sets the flag but does not trigger the rebroadcast, because only `GraphQLClient.writeFragment` follows up with `maybeRebroadcastQueriesAsync`. The client method is therefore the preferred entry point whenever you want watchers to update immediately.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L160-L197), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L356-L368), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L84-L97)

## Fragment Operations Inside Optimistic Transactions

The same `readFragment` and `writeFragment` methods are available on the `OptimisticProxy` handed to your `CacheTransaction` callback. Because `OptimisticProxy` extends `NormalizingDataProxy`, it reuses the identical denormalize/normalize logic; only `readNormalized` and `writeNormalized` are overridden to read from and merge into the pending patch map instead of the committed store. This means you can stage a fragment-scoped optimistic update — for example, marking a single entity's field as changed — and have it composed with the base cache data on read, then discarded or committed as a unit.

| Aspect | `GraphQLCache` | `OptimisticProxy` |
| --- | --- | --- |
| `readNormalized` source | store + committed patches | patch data, falling back to cache |
| `writeNormalized` target | store (deep merge) | in-memory patch map |
| Broadcast effect | sets `broadcastRequested` | folded into parent patch's flag |
| Typical use | direct cache edits | `recordOptimisticTransaction` callbacks |

The test suite confirms that a `readFragment` issued inside a transaction observes the same data as the base cache when no edits have been made, and that the proxy's `broadcastRequested` remains untouched until an actual write occurs.

Sources: [_optimistic_transactions.dart](packages/graphql_plus/lib/src/cache/_optimistic_transactions.dart#L26-L88), [graphql_cache_test.dart](packages/graphql_plus/test/cache/graphql_cache_test.dart#L142-L181)

## Error Handling and Partial Data

When `normalizeFragment` cannot construct the requested shape, it throws a `PartialDataException`. `writeFragment` intercepts this and performs a second check: if the supplied `data` is structurally valid for the fragment (`request.validatesStructureOf(data)`), the exception is re-thrown as a **`CacheMisconfigurationException`** carrying the offending `fragmentRequest` and `data`; otherwise the original `PartialDataException` propagates. This bifurcation lets you distinguish "your data is fine but a type policy or missing entity is misconfigured" from "your data itself is malformed."

| Exception | Trigger | Carries |
| --- | --- | --- |
| `PartialDataException` | data does not match fragment structure | path to first missing subfield |
| `CacheMisconfigurationException` | data is structurally valid but write still fails | `fragmentRequest`, `data`, original exception |

Whether partial writes are tolerated at all is governed by the cache's `PartialDataCachePolicy`, surfaced through the `acceptPartialData` getter that is passed into `normalizeFragment`. The default policy accepts partial data only for optimistic writes, striking a balance between safety and ergonomics.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L186-L196), [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L80-L110), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L47-L59)

## A Worked Example

The canonical end-to-end demonstration lives in the client test suite and doubles as executable documentation. It writes a query containing an entity `MyType:1`, then writes a fragment that updates only `myField` and adds `someNewField` on that same entity. Reading the fragment back yields the updated fields plus an auto-injected `__typename`, while reading the original query shows `myField` changed but no `someNewField` — precisely because the query never selected it.

```dart
final idFields = {'__typename': 'MyType', 'id': 1};

final fragmentRequest = FragmentRequest(
  fragment: Fragment(
    document: gql(r'''
      fragment mySmallSubset on MyType {
        myField,
        someNewField
      }
    '''),
  ),
  idFields: idFields,
);

client.writeFragment(fragmentRequest, data: {
  'myField': 'updatedValue',
  'someNewField': [{'newData': false}],
});

expect(client.readFragment(fragmentRequest), equals({
  '__typename': 'MyType',
  'myField': 'updatedValue',
  'someNewField': [{'newData': false}],
}));
```

The same pattern, applied to a nested entity, is what the cache-level test uses to prove that a fragment write propagates upward into any query that references the mutated entity.

Sources: [graphql_client_test.dart](packages/graphql_plus/test/graphql_client_test.dart#L1331-L1376), [cache_data.dart](packages/graphql_plus/test/cache/cache_data.dart#L134-L169)

## Where to Go Next

Fragments are one half of the direct cache access story; the query-based half — `readQuery` / `writeQuery` against a `Request` — is covered in [Direct Cache Access via the GraphQLDataProxy API](16-direct-cache-access-via-the-graphqldataproxy-api). To understand the identity resolution that makes `idFields` sufficient to locate an entity, see [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject). The optimistic layer that fragment writes participate in is detailed in [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling), and the rebroadcast machinery that ultimately delivers fragment-driven updates to widgets is explained in [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design).