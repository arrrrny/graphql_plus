Normalization is the mechanism that turns a deeply nested GraphQL response into a flat, deduplicated entity graph, and then reconstructs the nested shape on read. In `graphql_plus` this responsibility is not reimplemented in-tree: `GraphQLCache` extends `NormalizingDataProxy`, which is a thin adapter that forwards every read and write to the external [`normalize`](https://github.com/gql-dart/ferry/tree/master/normalize) package while supplying the store, the optimistic-layer semantics, and the configuration hooks (`typePolicies`, `dataIdFromObject`, `possibleTypes`). This page documents the identity-resolution algorithm at the heart of that system, the policy types that steer it, and the exact write/read code paths that stitch normalized entities back into query-shaped data. It is the conceptual prerequisite for [Store Abstraction and Persistence with HiveStore](14-store-abstraction-and-persistence-with-hivestore), [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling), and [Fragment Read and Write Operations](17-fragment-read-and-write-operations).

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L18-L39), [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L11-L24), [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L80-L86)

## The Layered Architecture of Normalization

Before examining identity resolution, it is worth internalizing the division of labor, because the single most common source of confusion is assuming `graphql_plus` "does" the normalization itself. It does not — it configures and hosts it. The `GraphQLCache` owns three concerns that are genuinely local: the backing `Store`, the optimistic patch layers, and the configuration objects. Everything about *how* an entity is keyed, split, and recombined lives in `normalize`, invoked through four proxy methods (`readQuery`, `readFragment`, `writeQuery`, `writeFragment`).

The diagram below shows the prerequisite structure: a request enters the proxy, is either normalized (write) or denormalized (read) by the `normalize` package, and the actual bytes land in or leave the `Store` through the `readNormalized`/`writeNormalized` callbacks that `GraphQLCache` supplies.

```mermaid
flowchart TD
    subgraph Local["graphql_plus (local)"]
        GC["GraphQLCache"]
        NDP["NormalizingDataProxy"]
        ST["Store (InMemoryStore / HiveStore)"]
        OP["Optimistic Patches"]
    end
    subgraph Ext["normalize package"]
        NO["normalizeOperation / normalizeFragment"]
        DO["denormalizeOperation / denormalizeFragment"]
        RID["resolveDataId (identity)"]
        NK["normalizeNode / denormalizeNode"]
    end
    GC --> NDP
    NDP -->|writeQuery/writeFragment| NO
    NDP -->|readQuery/readFragment| DO
    NO --> RID
    NO --> NK
    DO --> NK
    NO -->|write callback| GC
    DO -->|read callback| GC
    GC --> ST
    GC --> OP
```

`NormalizingDataProxy` declares the abstract read/write hooks and holds the pass-through configuration getters, while `GraphQLCache` provides the concrete store-backed implementations. The `readNormalized` method, for instance, dereferences an entity from the first valid optimistic layer before falling back to the base store map — a detail covered fully in [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling).

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L13-L79), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L108-L153)

## Entity Identity: The resolveDataId Algorithm

The linchpin of normalization is `resolveDataId`, which decides the canonical string key under which each entity object is stored. It is a strict, ordered cascade — the first matching rule wins, and a `null` result means "do not normalize this object; keep it inline within its parent." The four tiers, in priority order, are:

| Priority | Condition | Resulting dataId | Rationale |
|----------|-----------|------------------|-----------|
| 1 | A `TypePolicy.keyFields` map exists for the `__typename` | `'$typename:{...sorted key fields...}'`, or `null` if `keyFields` is empty | Explicit, schema-author-controlled identity |
| 2 | A `dataIdFromObject` function was supplied | Whatever the function returns (may be `null`) | User escape hatch for non-standard schemas |
| 3 | The `__typename` is a root operation type (`Query`/`Mutation`/`Subscription`) | The bare `typename` string | Root objects are singletons, never keyed by `id` |
| 4 | The object has an `id` or `_id` field | `'$typename:$id'` | Sensible default for conventional schemas |

The very first guard is that an object with no `__typename` is never normalized (`null` is returned immediately). This is precisely why `graphql_plus` leans on `gql`, whose `gql` helper injects `__typename` into every selection set via an `AddTypenameVisitor` — without it, the cache would silently inline everything and deduplication would collapse.

Sources: [resolve_data_id.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/utils/resolve_data_id.dart#L18-L47), [helpers.dart](packages/graphql_plus/lib/src/utilities/helpers.dart#L54-L63)

### keyFields and Canonical Ordering

When a `TypePolicy` supplies `keyFields`, the resolver builds the identity from a `SplayTreeMap`, which sorts keys deterministically so that logically identical objects always produce byte-identical ids regardless of field iteration order. Nested key fields are supported (a `Map` value recurses), and a missing required key field raises `MissingKeyFieldException`, which the resolver catches and converts to `null` — meaning the object simply is not normalized rather than crashing the write. Passing an **empty** `keyFields` map is the idiomatic way to say "never normalize this type."

Sources: [resolve_data_id.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/utils/resolve_data_id.dart#L28-L66), [type_policy.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/policies/type_policy.dart#L3-L23)

## dataIdFromObject: The Custom Resolver

`dataIdFromObject` is the user-supplied `DataIdResolver` — a `String? Function(Map<String, Object?> object)` — that fires at tier 2, after `keyFields` but before the `id`/`_id` fallback. It is the correct tool when a schema uses a non-standard primary key (e.g. `uuid`, `sku`, composite business keys) or when the default `'$typename:$id'` format is undesirable. Returning `null` from the resolver opts the object out of normalization, leaving it embedded in its parent. The test suite demonstrates a resolver that swaps the default `:` separator for `/`:

```dart
String? customDataIdFromObject(Object object) {
  if (object is Map<String, Object> &&
      object.containsKey('__typename') &&
      object.containsKey('id'))
    return "${object['__typename']}/${object['id']}";
  return null;
}

final cache = GraphQLCache(
  dataIdFromObject: customDataIdFromObject,
  partialDataPolicy: PartialDataCachePolicy.reject,
);
```

Because `dataIdFromObject` participates in *both* normalization and denormalization, the same resolver instance must be configured consistently; the proxy passes the identical `dataIdFromObject` getter into `normalizeOperation`, `denormalizeOperation`, and their fragment variants. A mismatch between write-time and read-time identity rules is the classic cause of "cache misses that should be hits."

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L11-L24), [graphql_cache_test.dart](packages/graphql_plus/test/cache/graphql_cache_test.dart#L314-L347)

## TypePolicy: Steering Normalization Per Type

`TypePolicy` is the per-type configuration object, keyed by `__typename` in the `typePolicies` map on `GraphQLCache`. It carries four distinct responsibilities beyond `keyFields`:

| Field | Type | Purpose |
|-------|------|---------|
| `keyFields` | `Map<String, dynamic>?` | Defines primary-key identity (tier 1 above); empty map disables normalization |
| `queryType` / `mutationType` / `subscriptionType` | `bool` | Marks which type is the operation root, overriding the default `Query`/`Mutation`/`Subscription` names |
| `fields` | `Map<String, FieldPolicy>` | Per-field read/merge/keyArgs customization |

The root-type flags matter for schemas whose root types are renamed. `resolveRootTypename` scans `typePolicies` for the entry whose `queryType`/`mutationType`/`subscriptionType` is `true`, falling back to the conventional names. `allRootTypenames` then feeds tier 3 of `resolveDataId`, ensuring those renamed roots are still treated as singletons rather than keyed by an `id`.

Sources: [type_policy.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/policies/type_policy.dart#L25-L43), [resolve_root_typename.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/utils/resolve_root_typename.dart#L11-L58)

## FieldPolicy: keyArgs, read, and merge

Within a `TypePolicy`, the `fields` map holds `FieldPolicy` objects that refine how an individual field is keyed, materialized, and combined. These are the tools that solve the two hardest normalization problems: **argument-sensitive fields** and **non-normalized / computed fields**.

- **`keyArgs`** controls which field arguments participate in the field's cache key. By default *all* arguments are folded into the key, so `users(limit: 10)` and `users(limit: 20)` occupy separate slots. An empty `keyArgs` list collapses all argument variants into a single key — appropriate for fields whose arguments do not change identity.
- **`read`** is a `FieldReadFunction` invoked during denormalization. It can synthesize a value for a field that was never written (a "virtualized" field), and its presence tells the denormalizer that a missing stored key is *not* a partial-data error.
- **`merge`** is a `FieldMergeFunction` invoked during normalization to combine an incoming value with the existing stored value, replacing the default deep-merge for that field (e.g. appending to a list).

The `FieldFunctionOptions` passed to `read`/`merge` exposes `isReference`/`toReference` helpers, plus the resolved `args` and `variables`, so a merge function can construct `$ref` links to other normalized entities.

Sources: [field_policy.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/policies/field_policy.dart#L58-L85), [normalize_node.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/normalize_node.dart#L59-L108)

### Field Keys and Argument Encoding

A field's storage key is produced by `FieldKey`, which stringifies the field name plus a deterministically ordered (`SplayTreeMap`) JSON encoding of the pertinent arguments — yielding `fieldName` when there are no args, or `fieldName({"arg":value})` otherwise. Variables are resolved to their concrete values before encoding, and `graphql_plus` runs variables through a `SanitizeVariables` step (default `sanitizeFilesForCache`) so that custom scalars such as `MultipartFile` become stable, JSON-encodable strings rather than object references that would break key stability.

Sources: [field_key.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/utils/field_key.dart#L12-L73), [helpers.dart](packages/graphql_plus/lib/src/utilities/helpers.dart#L65-L92)

## possibleTypes: Abstract Type Resolution

For interfaces and unions, the `possibleTypes` map (`Map<String, Set<String>>`) tells the fragment-expansion logic which concrete types can satisfy an abstract type condition. During `expandFragments`, a fragment declared `on SomeInterface` is only applied to an object whose `__typename` is contained in `possibleTypes['SomeInterface']`. Omitting this map for a schema that uses abstract types causes inline fragments to be skipped, producing incomplete reads. Like `typePolicies` and `dataIdFromObject`, it is threaded identically through read and write paths.

Sources: [expand_fragments.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/utils/expand_fragments.dart#L10-L52), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L61-L68)

## The Write Path: normalizeOperation and normalizeNode

A write begins when `writeQuery` (or `writeFragment`) calls `normalizeOperation`, supplying `write`/`read` callbacks that resolve to `GraphQLCache.writeNormalized`/`readNormalized`. `normalizeOperation` first resolves the root operation typename, computes the root `dataId` (falling back to the bare root typename), builds a `NormalizationConfig`, and then delegates the recursive AST walk to `normalizeNode`.

`normalizeNode` is where identity and merging actually happen. For each `Map` node it: (1) calls `resolveDataId`; (2) if an id exists, reads any existing normalized entity to merge against; (3) expands fragments and folds over each field, computing the `FieldKey`, honoring `merge` policies, and recursing into sub-selections; (4) deep-merges the freshly built `dataToMerge` onto the existing entity; and (5) either writes the merged entity and returns a `{'$ref': dataId}` pointer (for non-root entities) or returns the merged map inline (for the root). That `$ref` return value is the entire trick — the parent stores a lightweight reference instead of a duplicated nested copy, which is what makes cyclical object graphs representable.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L122-L158), [normalize_operation.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/normalize_operation.dart#L26-L84), [normalize_node.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/normalize_node.dart#L14-L129)

```mermaid
flowchart TD
    A["normalizeOperation(root data)"] --> B["resolveDataId(root)"]
    B --> C["normalizeNode(selectionSet, data)"]
    C --> D{"data is Map?"}
    D -->|yes| E["resolveDataId(node)"]
    E --> F["read existing entity"]
    F --> G["expandFragments + fold fields"]
    G --> H["deepMerge(existing, dataToMerge)"]
    H --> I{"root or has id?"}
    I -->|"non-root, has id"| J["write(dataId, merged)\nreturn {$ref: dataId}"]
    I -->|"root / no id"| K["return merged inline"]
    D -->|List| L["recurse per element"]
```

The merge itself is a right-biased recursive `deepMerge`: nested maps are combined key-by-key while scalars and lists from the incoming data overwrite existing values. `GraphQLCache.writeNormalized` layers an additional `deeplyMergeLeft` against the current store contents before `put`, so repeated writes accumulate rather than clobber — the behavior exercised by the "updating subset query only partially overrides superset query" test.

Sources: [deep_merge.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/utils/deep_merge.dart#L1-L16), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L139-L153), [graphql_cache_test.dart](packages/graphql_plus/test/cache/graphql_cache_test.dart#L96-L107)

## The Read Path: denormalizeOperation and denormalizeNode

Reading reverses the process. `readQuery`/`readFragment` invoke `denormalizeOperation`/`denormalizeFragment`, which resolve the root `dataId` (using the same `resolveDataId` cascade, hence the requirement for consistent configuration) and hand the root entity to `denormalizeNode`. For each node, `denormalizeNode` detects whether the stored value is a `$ref` pointer; if so it dereferences via the `read` callback, throwing `DanglingReferenceException` when the target is absent. It then walks the selection set, applying `read` field policies where present and recursing into nested selections, ultimately reconstructing the original query-shaped map. The `returnPartialData` flag (hard-wired to `false` in the proxy for safety) determines whether an incomplete entity yields `null` or a partial object.

Sources: [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L81-L120), [denormalize_operation.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/denormalize_operation.dart#L21-L70), [denormalize_node.dart](../../.pub-cache/hosted/pub.dev/normalize-0.10.0/lib/src/denormalize_node.dart#L13-L125)

## Partial-Data Policy and Configuration Summary

`GraphQLCache` exposes `partialDataPolicy` (a `PartialDataCachePolicy` enum) that maps onto `normalize`'s `acceptPartialData` flag. The default, `acceptForOptimisticData`, permits partial writes only for transient optimistic transactions; `accept` allows them everywhere; `reject` forbids them. When a structurally valid query produces a `PartialDataException`, the proxy upgrades it to a `CacheMisconfigurationException`, distinguishing "your server violated the schema" from "your cache is misconfigured."

| Constructor Parameter | Type | Default | Effect on normalize |
|-----------------------|------|---------|---------------------|
| `dataIdFromObject` | `DataIdResolver?` | `null` | Tier-2 custom identity |
| `typePolicies` | `Map<String, TypePolicy>` | `{}` | keyFields, root flags, per-field policies |
| `possibleTypes` | `Map<String, Set<String>>` | `{}` | Abstract-type fragment expansion |
| `partialDataPolicy` | `PartialDataCachePolicy` | `acceptForOptimisticData` | Maps to `acceptPartialData` |
| `store` | `Store?` | `InMemoryStore()` | Backing key-value persistence |
| `sanitizeVariables` | `Object?(Object?)?` | `sanitizeFilesForCache` | Stable cache keys for custom scalars |

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L30-L75), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L230-L245), [_normalizing_data_proxy.dart](packages/graphql_plus/lib/src/cache/_normalizing_data_proxy.dart#L122-L158)

## Where to Go Next

Normalization is only half the storage story. To understand the pluggable key-value layer that normalization writes into — including durable persistence — continue to [Store Abstraction and Persistence with HiveStore](14-store-abstraction-and-persistence-with-hivestore). To see how the `readNormalized` optimistic-layer merging introduced here is driven by mutations, read [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling). For the imperative, request-free CRUD surface built atop these primitives, see [Direct Cache Access via the GraphQLDataProxy API](16-direct-cache-access-via-the-graphqldataproxy-api) and [Fragment Read and Write Operations](17-fragment-read-and-write-operations). Finally, for the execution-side policies that decide *when* the cache is consulted versus the network, refer to [Fetch Policies and Error Policies](10-fetch-policies-and-error-policies).