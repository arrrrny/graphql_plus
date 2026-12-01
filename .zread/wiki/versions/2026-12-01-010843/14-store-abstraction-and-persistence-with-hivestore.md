The `graphql_plus` cache separates *what* normalized data means from *where* that data physically lives. This page examines the **`Store`** abstraction — the minimal key-value contract that the `GraphQLCache` depends on — and its two concrete implementations: the ephemeral **`InMemoryStore`** and the disk-backed, production-recommended **`HiveStore`**. By the end you will understand how to swap persistence backends, how Hive's async initialization is decoupled from synchronous store usage, and how the Flutter layer wires it all together. This is a **Deep Dive** page; it assumes familiarity with the [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject) concepts.

## The Store Contract

At the foundation sits a deliberately tiny abstract class. `Store` exposes exactly six operations — `get`, `put`, `putAll`, `delete`, `reset`, and `toMap` — all keyed by a `String dataId` whose value is a nullable `Map<String, dynamic>`. This is the raw, un-normalized key-value layer: normalization, optimistic merging, and rebroadcast logic all live *above* it in `GraphQLCache`, never inside the store. The class is marked `@immutable` and carries a `TODO` acknowledging that persistence concerns like `save` are intentionally left to concrete implementations rather than the interface itself.

```mermaid
classDiagram
    class Store {
        <<abstract>>
        +get(String dataId) Map?
        +put(String dataId, Map? value)
        +putAll(Map data)
        +delete(String dataId)
        +reset()
        +toMap() Map
    }
    class InMemoryStore {
        +data Map
    }
    class HiveStore {
        +box Box
        +defaultBoxName
        +open() Future
        +init()
    }
    Store <|-- InMemoryStore
    Store <|-- HiveStore
```

The `GraphQLCache` constructor accepts an optional `Store` and defaults to `InMemoryStore()` when none is supplied, meaning a cache is always backed by *some* store even if you never think about it. The cache also re-exports both `store.dart` and `hive_store.dart`, so importing the library surfaces the entire store family to consumers.

Sources: [store.dart](packages/graphql_plus/lib/src/cache/store.dart#L5-L31), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L11-L14), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L31-L45)

## InMemoryStore: The Ephemeral Default

`InMemoryStore` is the "simplest possible `Map`-backed store." Its entire state is a single `Map<String, Map<String, dynamic>?>` field named `data`, which defaults to a `HashMap` when none is provided. Every interface method is a thin delegation to that map: `get` indexes it, `put` assigns, `putAll` calls `addAll`, and `delete` calls `remove`. The `toMap` method returns `Map.unmodifiable(data)`, giving callers a read-only snapshot, while `reset` clears the underlying map in place.

The critical property — stated explicitly in the `GraphQLCache` documentation — is that the default `InMemoryStore` **does not persist to disk**. Data vanishes when the process ends. This makes it ideal for tests, short-lived CLI tools, and any scenario where a fresh cache per session is acceptable. The store's `data` field is annotated `@protected` and `@visibleForTesting`, signaling that direct manipulation is a testing affordance rather than a public API.

Sources: [store.dart](packages/graphql_plus/lib/src/cache/store.dart#L33-L66), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L18-L22)

## HiveStore: Disk-Backed Persistence

`HiveStore` implements the same contract on top of a Hive `Box<dynamic>`, backed by the `hive_ce` package (`^2.11.0`). Where `InMemoryStore` holds a `Map`, `HiveStore` holds a `box` field and delegates `get`, `put`, `putAll`, and `delete` directly to the corresponding `Box` methods. The value of this design is that the identical `Store` interface is preserved while the durability characteristics change completely — a swap of one constructor argument converts an ephemeral cache into a persistent one.

The most subtle part of `HiveStore` is its **type normalization on read**. Hive may deserialize nested structures as `Map<dynamic, dynamic>` or `List<dynamic>` rather than the `Map<String, dynamic>` the cache expects. The private helpers `_transformMap`, `_transformAny`, and `_transformList` recursively walk any retrieved value, coercing every map key to `String` and every nested collection to the correct typed form. The `get` method returns `null` both when the key is absent *and* when a present value is not a `Map`, and `toMap` rebuilds an unmodifiable map by iterating `box.keys`, keeping only `String` keys and transforming each `Map` value.

```mermaid
flowchart TD
    A[cache.store.get dataId] --> B{box.get dataId}
    B -->|null| C[return null]
    B -->|not a Map| C
    B -->|Map dynamic,dynamic| D[_transformMap]
    D --> E[_transformAny per value]
    E --> F{Map or List?}
    F -->|Map| D
    F -->|List| G[_transformList]
    F -->|scalar| H[return as-is]
    G --> E
```

Sources: [hive_store.dart](packages/graphql_plus/lib/src/cache/hive_store.dart#L8-L29), [hive_store.dart](packages/graphql_plus/lib/src/cache/hive_store.dart#L71-L108), [pubspec.yaml](packages/graphql_plus/pubspec.yaml#L17)

## Decoupling Async Initialization from Synchronous Use

A recurring friction with disk-backed stores is that opening a box is `async`, yet the `Store` interface is entirely synchronous. `HiveStore` resolves this by requiring the box to be **already open** before the store is constructed. The constructor `HiveStore([Box? box])` defaults to `Hive.box(defaultBoxName)` — a synchronous lookup that only succeeds if the box was previously opened. To open a box, callers use the static helpers: `openBox` is a pass-through to `Hive.openBox`, `open` is a convenience factory that opens and wraps in one call, and `init` wraps `Hive.init(onPath)` for setting the storage directory. The default box name is the constant `graphqlClientStore`.

| Concern | `InMemoryStore` | `HiveStore` |
|---|---|---|
| Backing structure | `HashMap` | Hive `Box<dynamic>` |
| Persistence | None (process lifetime) | On-disk, survives restarts |
| Initialization | Synchronous, zero-config | Box must be opened first (`async`) |
| Read type coercion | Not needed | Recursive `_transform*` helpers |
| `reset` | `data.clear()` (sync) | `box.clear()` (returns `Future`) |
| Recommended use | Tests, ephemeral sessions | Production / persistent apps |

Sources: [hive_store.dart](packages/graphql_plus/lib/src/cache/hive_store.dart#L31-L69), [store.dart](packages/graphql_plus/lib/src/cache/store.dart#L44-L46)

## Wiring Persistence in Flutter

The Flutter package provides `initHiveForFlutter` to bridge the async gap at app startup. It calls `WidgetsFlutterBinding.ensureInitialized()`, and on non-web platforms resolves the application documents directory via `path_provider`, optionally appending a `subDir`, then calls `HiveStore.init(onPath: path)`. Finally it opens every requested box — defaulting to `HiveStore.defaultBoxName` — in parallel with `Future.wait`. On web (`kIsWeb`) it skips path setup and opens boxes directly, since Hive uses IndexedDB there. Once this completes, constructing `HiveStore()` synchronously resolves the already-open default box.

At runtime, resetting a persistent cache flows through the client: `resetStore()` calls `cache.store.reset()` and optionally refetches active queries. Because `HiveStore.reset` returns a `Future` while `InMemoryStore.reset` returns `void`, the client invokes it without awaiting — the box clear is fire-and-forget at that call site.

Sources: [hive_init.dart](packages/graphql_flutter/lib/src/hive_init.dart#L17-L32), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L370-L379)

## Verifying Behavior

The store test suite confirms the durability contract that distinguishes `HiveStore` from `InMemoryStore`. Tests open a box, write data, **close** the box, **re-open** it, and assert the data survives — including deeply nested `Map` and `List` structures that must round-trip as `Map<String, dynamic>` and `List<dynamic>`. A dedicated test verifies that `put("id", null)` persists a `null` value and that `toMap` still yields `{'id': null}`. These re-open scenarios are precisely what `InMemoryStore` cannot satisfy, making them the clearest demonstration of persistence.

Sources: [store_test.dart](packages/graphql_plus/test/cache/store_test.dart#L74-L166)

## Where to Go Next

The `Store` is only the substrate. To see how normalized entities are layered with optimistic mutations above it, continue to [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling). For the full Flutter bootstrap of the cache and Hive, read [CacheProvider and Hive Initialization](24-cacheprovider-and-hive-initialization). To understand how reads and writes are expressed against this store, see [Direct Cache Access via the GraphQLDataProxy API](16-direct-cache-access-via-the-graphqldataproxy-api).