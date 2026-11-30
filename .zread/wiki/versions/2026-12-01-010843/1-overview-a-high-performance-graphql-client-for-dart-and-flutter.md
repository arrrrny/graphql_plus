This page is your **orientation point** — a first-principles map of what this project is, how its pieces fit together, and where to go next. It deliberately stays at the "what and why" level; the "how" lives in the deeper pages of this wiki. By the end you should understand the two-package split, the layered execution model, and the reading path that turns a blank Dart file into a working GraphQL client.

## What This Project Is

GraphQL brings a simple bargain: the client asks for exactly the data it needs, in the shape it needs, and the server answers in that same shape. This project pairs that idea with Dart's **`Stream`** primitive to deliver a client that does not just fetch data once, but *streams* it — pushing fresh results whenever the underlying cache changes. The design is explicitly modeled on the [Apollo GraphQL client](https://github.com/apollographql/apollo-client), which serves as the reference point for the cache, the execution "link" layer, and type policies.

The repository is a **monorepo** containing two publishable packages. The first, `graphql_plus`, is the stand-alone engine that talks to any GraphQL server. The second, `graphql_flutter`, is a thin idiomatic wrapper that exposes that engine as Flutter widgets and hooks. `graphql_plus` is itself a fork of `package:graphql` 5.2.4, created specifically to ship an unreleased hardening of the `QueryManager` so that request timeouts can no longer double-complete a future and crash consumers.

Sources: [README.md](README.md#L30-L36), [pubspec.yaml](packages/graphql_plus/pubspec.yaml#L1-L4), [README.md](packages/graphql_plus/README.md#L30-L36)

## The Two Packages at a Glance

The split is clean and intentional: one package is pure Dart and network-agnostic, the other depends on Flutter and adds the widget layer. `graphql_flutter` re-exports the entire `graphql` client API, so importing `graphql_flutter` gives you everything from the core plus the Flutter bindings.

| Package | Version | Depends On | Responsibility |
|:--------|:--------|:-----------|:---------------|
| `graphql_plus` | 5.2.5 | Pure Dart (`gql`, `normalize`, `hive_ce`, `rxdart`) | Core client: query/mutate/subscribe, cache, links, policies |
| `graphql_flutter` | 5.3.0 | `graphql`, `flutter`, `flutter_hooks`, `path_provider` | Widgets (`Query`, `Mutation`, `Subscription`), hooks, `GraphQLProvider`, Hive init |

Sources: [pubspec.yaml](packages/graphql_plus/pubspec.yaml#L1-L24), [pubspec.yaml](packages/graphql_flutter/pubspec.yaml#L1-L21), [graphql_flutter.dart](packages/graphql_flutter/lib/graphql_flutter.dart#L1-L20)

## Architecture at a Glance

Before reading the diagram, one prerequisite concept: a **`Link`** is a composable unit of work that turns a GraphQL document into a `Response`. Links chain together like middleware — an `AuthLink` can inject a token, then hand off to an `HttpLink` that performs the network call. The client itself never touches the network directly; it delegates to a link chain and to a cache.

The diagram below shows the **layered flow** of a single operation, from a Flutter widget at the top, down through the client and its central `QueryManager`, and out to either the normalized cache or the network via links.

```mermaid
flowchart TD
    subgraph Flutter["graphql_flutter (Flutter layer)"]
        W["Query / Mutation / Subscription widgets"]
        H["Hooks: useQuery / useMutation / useSubscription"]
        P["GraphQLProvider (InheritedWidget)"]
    end

    subgraph Core["graphql_plus (Core engine)"]
        C["GraphQLClient"]
        QM["QueryManager (central execution entrypoint)"]
        OQ["ObservableQuery (streaming + rebroadcast)"]
        POL["Policies (fetch / error / cacheReread)"]
    end

    subgraph Data["Data layer"]
        CACHE["GraphQLCache (normalized, optimistic layers)"]
        STORE["Store (InMemoryStore / HiveStore)"]
    end

    subgraph Net["Link chain (gql_links)"]
        AUTH["AuthLink"]
        HTTP["HttpLink / CancellableHttpLink"]
        WS["WebSocketLink"]
    end

    W --> H --> C
    P --> C
    C --> QM
    QM --> OQ
    QM --> POL
    QM --> CACHE
    CACHE --> STORE
    QM --> AUTH
    AUTH --> HTTP
    QM --> WS
```

The key takeaway for a beginner: **`GraphQLClient` is a facade** over a `QueryManager`, and the `QueryManager` is where every `query`, `mutate`, and `subscribe` call actually lands. The `ObservableQuery` is the "overpowered workhorse" that makes streaming and rebroadcasting possible, and it is reused for mutations too.

Sources: [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L1-L8), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L53), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L38-L58)

## Feature Summary

The project advertises a focused, production-oriented feature set. The table below anchors each capability to the subsystem that implements it, so you know where to look when you go deeper.

| Capability | What It Means | Where It Lives |
|:-----------|:--------------|:---------------|
| Queries, Mutations, Subscriptions | The three GraphQL operation types | `core/query_manager.dart` |
| Polling & rebroadcasting | Watched queries re-emit when cache data changes | `core/observable_query.dart` |
| In-memory & persistent caching | Normalized cache with pluggable `Store` | `cache/cache.dart`, `cache/hive_store.dart` |
| GraphQL Upload | Multipart file uploads over HTTP | `links/cancellable_http_link` |
| Optimistic results | Snappy UI updates before server confirms | `cache/_optimistic_transactions.dart` |
| Modularity via links | Composable network middleware | `links/` (re-exported `gql_links`) |
| Client-state management | Direct cache reads/writes | `cache/data_proxy.dart` |
| Operation cancellation | Cancel in-flight queries/mutations | `core/cancellation_token.dart` |

Sources: [README.md](README.md#L61-L71), [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L34-L99)

## Visual Project Structure

The repository is organized as a Melos-managed monorepo. The `packages/` directory holds the two libraries, while `examples/` holds a runnable Star Wars demo. Within `graphql_plus`, the `lib/src` tree is divided by responsibility — `core` for execution, `cache` for storage, `links` for networking, plus `exceptions`, `scheduler`, and `utilities`.

```text
.
├── melos.yaml                     # monorepo tooling (analyze / test / coverage)
├── packages/
│   ├── graphql_plus/              # pure-Dart core engine
│   │   ├── ARCHITECTURE.md        # authoritative design notes
│   │   └── lib/src/
│   │       ├── core/              # QueryManager, ObservableQuery, policies, options
│   │       ├── cache/             # GraphQLCache, Store, HiveStore, data_proxy
│   │       ├── links/             # auth, websocket, cancellable http, gql re-exports
│   │       ├── exceptions/        # OperationException + link exception wrappers
│   │       ├── scheduler/         # polling support for ObservableQuery
│   │       └── utilities/         # gql helper, platform shims, response parsing
│   └── graphql_flutter/           # Flutter widget + hooks layer
│       └── lib/src/
│           ├── widgets/           # Query, Mutation, Subscription, GraphQLProvider
│           │   └── hooks/         # useQuery, useMutation, useSubscription
│           └── hive_init.dart     # initHiveForFlutter()
└── examples/starwars/             # end-to-end demo app
```

Sources: [melos.yaml](melos.yaml#L1-L7), [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L10-L32), [graphql_flutter.dart](packages/graphql_flutter/lib/graphql_flutter.dart#L1-L20)

## The Core Execution Model in One Breath

Every operation flows through the same spine. You build a `GraphQLClient` from a **`link`** (how to reach the server) and a **`cache`** (where to store results). Calling `client.query(...)`, `client.mutate(...)`, or `client.subscribe(...)` delegates to the `QueryManager`, which applies **policies**, consults the cache, and dispatches over the link chain. Results arrive as a **`QueryResult`**, tagged with a `source` — `loading`, `cache`, `optimisticResult`, or `network` — so your UI always knows whether data is eager (from cache/optimism) or fresh from the network.

Policies are the tuning knobs. The `FetchPolicy` enum alone offers five strategies — `cacheFirst`, `cacheAndNetwork`, `cacheOnly`, `noCache`, and `networkOnly` — each with a sensible default per method (for example, `watchQuery` defaults to `cacheAndNetwork`, while `mutation` defaults to `networkOnly`).

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L53), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L17-L40), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L5-L37)

## The Flutter Integration Layer

On top of the core, `graphql_flutter` provides two consumption styles. The **widget** style wraps operations in `Query`, `Mutation`, and `Subscription` widgets that stream `QueryResult`s into a builder. The **hooks** style offers `useQuery`, `useMutation`, and `useSubscription` for a more composable, `flutter_hooks`-based API. Both styles resolve the client from a `GraphQLProvider`, an `InheritedWidget` that makes the `GraphQLClient` available to the subtree. Persistence is bootstrapped by calling `initHiveForFlutter()` once in `main`, which points Hive at the app's documents directory.

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L5-L16), [query.dart](packages/graphql_flutter/lib/src/widgets/query.dart#L13-L34), [mutation.dart](packages/graphql_flutter/lib/src/widgets/mutation.dart#L12-L33), [subscription.dart](packages/graphql_flutter/lib/src/widgets/subscription.dart#L57-L79), [hive_init.dart](packages/graphql_flutter/lib/src/hive_init.dart#L17-L32)

## Where to Go Next

The catalog is sequenced to take you from zero to a running app, then into the engine. A logical progression for a beginner:

1. **[Quick Start: Installing Packages and Running Your First Query](2-quick-start-installing-packages-and-running-your-first-query)** — add the dependency and execute a real query.
2. **[Monorepo Layout and Melos Tooling](3-monorepo-layout-and-melos-tooling)** — understand how the two packages are built and tested together.
3. **[Running the Star Wars Example App](4-running-the-star-wars-example-app)** — see the whole stack in motion with a local server.
4. **[Wrapping the App with GraphQLProvider and the InheritedWidget Lookup](5-wrapping-the-app-with-graphqlprovider-and-the-inheritedwidget-lookup)** — wire the client into the widget tree.
5. **[Query, Mutation, and Subscription Widgets at a Glance](6-query-mutation-and-subscription-widgets-at-a-glance)** — the three widgets that cover almost every UI need.

Once comfortable, the **Deep Dive** section opens the engine: start with [Client Architecture and Apollo Client Lineage](7-client-architecture-and-apollo-client-lineage) and [QueryManager: The Central Execution Entrypoint](8-querymanager-the-central-execution-entrypoint), then branch into caching ([Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject)) or networking ([The Link System and gql_links Composition](18-the-link-system-and-gql_links-composition)).