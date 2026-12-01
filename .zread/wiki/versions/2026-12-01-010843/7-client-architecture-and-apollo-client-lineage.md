The `GraphQLClient` is the **composition root** of the entire library — the single object an application holds onto, and the surface through which every query, mutation, subscription, and cache operation flows. This page explains *why* the client is shaped the way it is (its deliberate lineage from Apollo Client), *what* it is composed of, and *how* those collaborators are wired together. It is the map you read before descending into the [QueryManager](8-querymanager-the-central-execution-entrypoint), [ObservableQuery](9-observablequery-and-the-streaming-rebroadcast-design), and [cache](13-normalized-cache-type-policies-and-dataidfromobject) pages that each zoom into a single collaborator.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L9-L22), [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L1-L8)

## The Apollo Client Lineage

The library does not merely borrow from Apollo — it declares Apollo its **reference architecture**. The project's own architecture notes state plainly that `graphql/client.dart` is "heavily modeled on the [Apollo Client]," and that Apollo is "the source of our cache design and API, the execution 'link' layer, and the type policies." This is not a loose inspiration; it is a direct structural port of Apollo's core concepts into Dart, with the newer or "fancier" Apollo features intentionally left out for bandwidth reasons.

Sources: [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L3-L8), [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L108-L108)

The lineage is even encoded in the **import surface**. Although the package is published as `graphql_plus` (version 5.2.5), the library declares itself as `library graphql;` and is imported as `package:graphql/client.dart`. This preserves drop-in familiarity for developers arriving from the original `graphql` package and mirrors Apollo's own `apollo-client` naming, so the migration cost is purely conceptual rather than syntactic.

Sources: [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L1-L14), [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L3-L3)

The `GraphQLClient` class documents this directly: its doc comment describes it as a "Universal GraphQL Client with configurable caching and link system... modelled after the `apollo-client`," linking to Apollo's `ApolloClient` API reference. The same doc comment names the two constructor collaborators — a `Link` over which documents resolve into a `Response`, and a `GraphQLCache` for caching and optimistic updates — which are precisely Apollo's two pillars of transport and normalized cache.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L9-L21)

## Composition: Three Collaborators, One Facade

The central architectural insight is that `GraphQLClient` is a **thin facade over three injected collaborators**. It holds almost no execution logic itself; instead it owns a `Link`, a `GraphQLCache`, and a `QueryManager` that it constructs from the first two in its initializer list. Every public method is a short delegation that merges default policies and forwards to the `QueryManager` or the `cache`.

```mermaid
graph TD
    App["Application / Flutter Widgets"] -->|holds| Client["GraphQLClient<br/>composition root + facade"]
    Client -->|delegates execution| QM["QueryManager<br/>central execution entrypoint"]
    Client -->|delegates cache reads/writes| Cache["GraphQLCache<br/>normalized + optimistic"]
    Client -->|implements| Proxy["GraphQLDataProxy<br/>readQuery / writeQuery / fragments"]
    QM -->|executes over| Link["Link<br/>gql_links composition"]
    QM -->|reads / writes| Cache
    QM -->|registers| OQ["ObservableQuery<br/>streaming + rebroadcast"]
    Cache -->|persists via| Store["Store<br/>InMemoryStore / HiveStore"]
    Client -.->|policy defaults| Policies["DefaultPolicies<br/>per-action defaults"]
```

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L53), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L38-L61)

The wiring happens entirely in the constructor. The `link` and `cache` are stored as `final` fields, while `queryManager` is built as a `late final` that receives the same `link` and `cache` plus tuning knobs like `alwaysRebroadcast`, `deepEquals`, and `queryRequestTimeout`. Because the manager is constructed *from* the client's own collaborators, there is exactly one `Link` and one `Cache` shared across the whole client — no accidental duplication of transport or cache state.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L24-L42)

The table below summarizes each collaborator's responsibility and where its deep-dive documentation lives.

| Collaborator | Type | Responsibility | Deep-dive |
|---|---|---|---|
| `link` | `Link` | Transport: resolves a `Request` into a `Stream<Response>` | [The Link System](18-the-link-system-and-gql_links-composition) |
| `cache` | `GraphQLCache` | Normalization, optimistic layers, persistence | [Normalized Cache](13-normalized-cache-type-policies-and-dataidfromobject) |
| `queryManager` | `QueryManager` | Orchestrates fetch, cache write/read, rebroadcast | [QueryManager](8-querymanager-the-central-execution-entrypoint) |
| `defaultPolicies` | `DefaultPolicies` | Per-action fetch/error/cacheReread defaults | [Fetch Policies](10-fetch-policies-and-error-policies) |

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L44-L53), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L182-L200)

## The Public API Surface and Apollo Parity

Each public method on `GraphQLClient` maps to a recognizable Apollo `ApolloClient` method, and each follows the same two-step rhythm: resolve the effective `Policies` by merging the client's `defaultPolicies` for that action with any per-call `options.policies` override, then delegate to the `QueryManager`. The `watchQuery` method, for instance, calls `defaultPolicies.watchQuery.withOverrides(options.policies)` before forwarding to `queryManager.watchQuery`.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L121-L125), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L152-L156)

| Client method | Returns | Apollo analog | Notes |
|---|---|---|---|
| `watchQuery` | `ObservableQuery<TParsed>` | `watchQuery` | Registers a streaming query in the manager |
| `watchMutation` | `ObservableQuery<TParsed>` | — | Stop-gap reusing `ObservableQuery` for mutations |
| `query` | `Future<QueryResult>` | `query` | One-shot request |
| `mutate` | `Future<QueryResult>` | `mutate` | One-shot mutation with callbacks |
| `queryCancellable` / `mutateCancellable` | `CancellableOperation` | — | Wraps result future with a `CancellationToken` |
| `subscribe` | `Stream<QueryResult>` | `subscribe` | GraphQL subscription stream |
| `fetchMore` | `Future<QueryResult>` | `fetchMore` | Pagination merge |
| `readQuery` / `writeQuery` | data / void | `readQuery` / `writeQuery` | Direct cache access |
| `readFragment` / `writeFragment` | data / void | `readFragment` / `writeFragment` | Fragment cache access |
| `resetStore` | `Future<List<QueryResult?>>?` | `resetStore` | Clears store, optionally refetches |

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L132-L192), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L219-L334), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L336-L379)

Two design details stand out. First, `watchMutation` is explicitly labeled a **stop-gap** — it exists because `graphql_flutter` historically relied on `ObservableQuery` for mutations, a conflation the architecture notes flag as a known problem. Second, the `*Cancellable` variants are **convenience wrappers**: they mint a `CancellationToken`, thread it into the options, and return a `CancellableOperation` bundling the future with the token, so callers can abort without managing the token themselves.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L127-L137), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L219-L269)

## The Client *Is* the Data Proxy

A subtle but important architectural fact: `GraphQLClient` **implements `GraphQLDataProxy`** directly. This means the same object you use for network operations also exposes the direct cache API — `readQuery`, `writeQuery`, `readFragment`, `writeFragment` — with no separate object to acquire. The `GraphQLDataProxy` interface is the abstract contract for reading and writing denormalized data that is silently normalized into the store in the background.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L22), [data_proxy.dart](packages/graphql_plus/lib/src/cache/data_proxy.dart#L99-L150)

The client's cache methods are pass-throughs with one crucial addition: writes trigger a **rebroadcast**. `writeQuery` delegates to `cache.writeQuery` and then calls `queryManager.maybeRebroadcastQueriesAsync()`, so any watched query whose underlying data changed is notified. This is the client acting as the *only* component permitted to immediately request a rebroadcast — the data proxy documentation notes that requesting a rebroadcast directly from the cache still has to wait for the client to check in.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L336-L368), [data_proxy.dart](packages/graphql_plus/lib/src/cache/data_proxy.dart#L44-L47)

## The Rebroadcast Contract

The client's signature behavior — the reason it is more than a request/response wrapper — is **automatic rebroadcasting**. The class doc states that the client "automatically rebroadcasts watched queries when their underlying data changes in the cache," with an `alwaysRebroadcast` flag to skip the deep-equality check for legacy behavior. This turns the cache into a reactive data source: mutate the cache once, and every dependent query stream updates.

```mermaid
sequenceDiagram
    participant Caller
    participant Client as GraphQLClient
    participant Cache as GraphQLCache
    participant QM as QueryManager
    participant OQ as ObservableQuery
    Caller->>Client: writeQuery(request, data)
    Client->>Cache: writeQuery (normalize + store)
    Client->>QM: maybeRebroadcastQueriesAsync()
    QM->>Cache: shouldBroadcast(claimExecution)
    loop each registered query
        QM->>Cache: readQuery(optimistic)
        QM->>QM: deepEquals(latestResult, cachedData)?
        alt data changed
            QM->>OQ: addQueryResult(fromRebroadcast: true)
            OQ-->>Caller: emit updated QueryResult on stream
        end
    end
```

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L350-L354), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L593-L658), [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L89-L97)

The gatekeeper is `cache.shouldBroadcast`, which only returns `true` when there are no in-flight optimistic transactions and a broadcast has been requested. The `QueryManager` then walks its registry of `ObservableQuery` instances, diffs each against its `latestResult` using a pluggable `deepEquals`, and pushes changed results downstream. The mechanics of that diff and the `ObservableQuery` stream are covered in depth in [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design).

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L77-L97), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L660-L672)

## Configuration and the Copyable, Notifiable Client

`GraphQLClient` is designed to be **reconfigured and observed**, which is what makes it ergonomic inside Flutter's reactive widget tree. The `copyWith` method produces a new client with any subset of `link`, `cache`, `defaultPolicies`, and rebroadcast settings replaced, carrying forward unspecified values from the current instance. This enables immutable, declarative reconfiguration rather than mutation of a shared singleton.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L55-L76)

On the Flutter side, the client is held inside a `ValueNotifier<GraphQLClient>` and exposed through an `InheritedWidget`. `GraphQLProvider` listens to the notifier and rebuilds on change, while `GraphQLProvider.of(context)` performs the inherited-widget lookup that descendants use to obtain the current client. Because the notifier's value is a `GraphQLClient` and `updateShouldNotify` compares client identity, a `copyWith` that produces a new instance propagates cleanly to the widget tree. The mechanics of that provider/lookup wiring are detailed in [Wrapping the App with GraphQLProvider](5-wrapping-the-app-with-graphqlprovider-and-the-inheritedwidget-lookup).

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L5-L16), [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L48-L68)

## Where the Collaborators Are Re-exported

The library's barrel file defines the public import surface, and it is organized along the same collaborator lines described above: cache, core, exceptions, the client itself, links, and a small set of utilities. Notably, `gql` and `optimizedDeepEquals` are the only utilities re-exported, keeping the surface minimal. The links barrel further composes the `gql_links` re-exports (the base `Link`, HTTP, error, and dedupe links) with the library's own `AuthLink` and `WebSocketLink`.

Sources: [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L1-L14), [links.dart](packages/graphql_plus/lib/src/links/links.dart#L1-L5), [gql_links.dart](packages/graphql_plus/lib/src/links/gql_links.dart#L1-L7)

## Reading Progression

Having established the client as the composition root, the natural next step is to descend into the collaborator that does the actual work. Continue with [QueryManager: The Central Execution Entrypoint](8-querymanager-the-central-execution-entrypoint) to see how `query`, `mutate`, and `subscribe` are executed, then follow the streaming path into [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design). For the policy-merging behavior introduced here, read [Fetch Policies and Error Policies](10-fetch-policies-and-error-policies); for the cache that the client wraps, read [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject).