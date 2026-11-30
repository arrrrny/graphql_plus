The Hooks API is the modern, composable entrypoint into `graphql_flutter`, built on top of `flutter_hooks`. Instead of nesting `Query`, `Mutation`, and `Subscription` widgets, you call `useQuery`, `useMutation`, and `useSubscription` directly inside any `HookWidget` (or `StatefulHookWidget`), receiving reactive results and imperative handles as plain Dart values. This page dissects the five hook files that make up the API, explains how they wrap the core execution engine, and documents the lifecycle contracts that govern reconnection and disposal. It assumes familiarity with the provider lookup described in [Wrapping the App with GraphQLProvider and the InheritedWidget Lookup](5-wrapping-the-app-with-graphqlprovider-and-the-inheritedwidget-lookup) and the widget equivalents in [Query, Mutation, and Subscription Widgets at a Glance](6-query-mutation-and-subscription-widgets-at-a-glance).

## Architecture: A Layered Hook Composition
The Hooks API is not five independent functions; it is a **layered composition** where a single low-level primitive (`useWatchQuery`) and a single provider lookup (`useGraphQLClient`) underpin everything else. `useQuery` and `useMutation` are thin orchestration layers that combine the client lookup, the watch primitive, a stream subscription, and a callback-registration effect. `useSubscription` is the outlier: it bypasses the watch primitive entirely and talks to `client.subscribe` directly, adding connectivity-aware reconnection. The diagram below shows the dependency direction — arrows point from a consumer to the primitive it builds upon.

```mermaid
graph TD
    A["useGraphQLClient()"] --> B["useWatchQuery / useWatchMutation"]
    A --> C["useQuery"]
    A --> D["useMutation"]
    A --> E["useSubscription"]
    B --> C
    B --> D
    C --> F["QueryHookResult{result, refetch, fetchMore}"]
    D --> G["MutationHookResult{runMutation, result}"]
    E --> H["QueryResult (stream snapshot)"]
    B -.-> I["ObservableQuery via QueryManager.watchQuery"]
    E -.-> J["Stream via GraphQLClient.subscribe"]
```

Every hook is exported from the package barrel, so a single `import 'package:graphql_flutter/graphql_flutter.dart';` exposes the entire surface alongside the core `client.dart` types. The five hook files are `graphql_client.dart`, `watch_query.dart`, `query.dart`, `mutation.dart`, and `subscription.dart`, all re-exported together.
Sources: [graphql_flutter.dart](packages/graphql_flutter/lib/graphql_flutter.dart#L13-L17)

## The Foundation: useGraphQLClient
All hooks resolve their `GraphQLClient` through `useGraphQLClient`, a two-line function that couples the InheritedWidget lookup with a `ValueListenable` subscription. It calls `useContext()` to obtain the current `BuildContext`, then `useValueListenable(GraphQLProvider.of(context))`. Because `GraphQLProvider.of` returns a `ValueNotifier<GraphQLClient>` pulled from the private `_InheritedGraphQLProvider`, the hook **rebuilds whenever the notifier's value changes** — for example after a client swap or a cache re-initialization. This is the reactive seam that lets an app replace its client at runtime without tearing down the widget tree.
Sources: [graphql_client.dart](packages/graphql_flutter/lib/src/widgets/hooks/graphql_client.dart#L5-L8), [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L15-L16)

The provider itself is a `StatefulWidget` that listens to the `ValueNotifier` and rebuilds an `_InheritedGraphQLProvider`, whose `updateShouldNotify` compares the resolved `clientValue` by identity. The practical consequence for hook authors is that the client is always a live, context-derived dependency — never a captured constant — which is why every downstream hook threads `client` through its dependency arrays.
Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L22-L68)

## The Watch Primitive: useWatchQuery and useWatchMutation
`useWatchQuery` is the keystone of the query and mutation hooks. It is implemented as a genuine `flutter_hooks` `Hook<ObservableQuery<TParsed>>` with a paired `HookState`, giving it explicit control over creation, updates, and disposal. On `initHook` it calls `_connect()`, which invokes `client.queryManager.watchQuery(options)` to obtain a long-lived `ObservableQuery`; on `dispose` it calls `_close()`, which closes that observable. The `build` method simply returns the observable, so the hook's "value" is the streaming query object itself.
Sources: [watch_query.dart](packages/graphql_flutter/lib/src/widgets/hooks/watch_query.dart#L6-L63)

The critical behavior lives in `didUpdateHook`: if either the `client` or the `options` changed since the previous hook, it calls `_reconnect()` (close the old observable, connect a new one); otherwise it returns early and preserves the existing stream. This is what makes option changes — a new document, new variables, or a new fetch policy — tear down and rebuild the underlying query cleanly rather than mutating it in place.
Sources: [watch_query.dart](packages/graphql_flutter/lib/src/widgets/hooks/watch_query.dart#L51-L58)

Before the hook is created, `useWatchQueryOnClient` memoizes an **overwritten options** object by merging the client's `defaultPolicies.watchQuery` with the caller's `options.policies` via `withOverrides`. `useWatchMutation` and `useWatchMutationOnClient` mirror this exactly but merge against `defaultPolicies.watchMutation`, reflecting the more mutation-appropriate defaults (for instance, avoiding cache-first reads). The table below summarizes the two primitives and the policy each one applies.

| Primitive | Returns | Policy merged | Underlying call |
|---|---|---|---|
| `useWatchQuery` / `useWatchQueryOnClient` | `ObservableQuery<TParsed>` | `defaultPolicies.watchQuery` | `queryManager.watchQuery` |
| `useWatchMutation` / `useWatchMutationOnClient` | `ObservableQuery<TParsed>` | `defaultPolicies.watchMutation` | `queryManager.watchQuery` |

Sources: [watch_query.dart](packages/graphql_flutter/lib/src/widgets/hooks/watch_query.dart#L72-L110)

## useQuery: Reactive Reads with Imperative Handles
`useQuery` is a two-stage delegation. The public `useQuery(options)` resolves the client via `useGraphQLClient()` and forwards to `useQueryOnClient(client, options)`, which is the variant you use when you already hold a client reference (for example, one injected for tests). Inside `useQueryOnClient`, the `QueryOptions` are converted to `WatchQueryOptions` through `options.asWatchQueryOptions()`, memoized on the identity of `options` so the conversion runs only when options change.
Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/hooks/query.dart#L25-L37)

The hook then composes three `flutter_hooks` primitives in sequence: `useWatchQueryOnClient` produces the `ObservableQuery`; `useStream(query.stream, initialData: query.latestResult)` subscribes to that observable's stream and seeds the first snapshot with the latest cached result; and `useEffect` registers a persistent data callback. The effect calls `query.onData(QueryCallbackHandler(options: options).callbacks, removeAfterInvocation: false)` and returns the cleanup function that `onData` provides, with `[options, query]` as its dependency list — so callbacks are re-registered exactly when the options or the observable change, and torn down otherwise.
Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/hooks/query.dart#L38-L50)

The return value is a `QueryHookResult<TParsed>` bundling the current `result` snapshot with two imperative handles lifted straight off the observable: `refetch` and `fetchMore`. The `removeAfterInvocation: false` flag is significant — it keeps the callbacks in the observable's non-removable set so that side effects survive across rebroadcasts, matching the semantics documented for `ObservableQuery.onData` in [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design).
Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/hooks/query.dart#L52-L56), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L301-L315)

```mermaid
flowchart LR
    O["QueryOptions"] -->|asWatchQueryOptions| W["WatchQueryOptions"]
    W --> WQ["useWatchQueryOnClient"]
    WQ --> OQ["ObservableQuery"]
    OQ --> S["useStream(query.stream)"]
    OQ --> E["useEffect: onData(callbacks)"]
    S --> R["QueryHookResult"]
    OQ -->|refetch / fetchMore| R
```

The two handles are typed by the `Refetch` and `FetchMore` typedefs. `Refetch<TParsed>` is `Future<QueryResult<TParsed>?> Function()` and `FetchMore<TParsed>` is `Future<QueryResult<TParsed>> Function(FetchMoreOptions options)`, so pagination is expressed by calling `fetchMore` with a `FetchMoreOptions` that carries an `updateQuery` merge function — the same contract detailed in [Operation Cancellation and fetchMore Pagination](12-operation-cancellation-and-fetchmore-pagination).
Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/hooks/query.dart#L6-L23)

## useMutation: Imperative Writes with a Watcher Behind Them
`useMutation` follows the same delegation shape as `useQuery` but inverts the interaction model: the hook itself does not execute anything, it exposes a `runMutation` function. The public `useMutation(options)` resolves the client and forwards to `useMutationOnClient`, which converts the `MutationOptions` to watch options via `options.asWatchQueryOptions()`, creates the observable with `useWatchMutationOnClient`, and subscribes with `useStream` seeded by `query.latestResult ?? QueryResult.unexecuted` — the `unexecuted` sentinel ensuring the first build has a well-defined, empty result before any run.
Sources: [mutation.dart](packages/graphql_flutter/lib/src/widgets/hooks/mutation.dart#L21-L40)

The `runMutation` callback is memoized with `useCallback` on `[client, query, options]`. When invoked with `variables` and an optional `optimisticResult`, it constructs a `MutationCallbackHandler(cache: client.cache, queryId: query.queryId, options: options)`, then mutates the observable's `variables` and `optimisticResult`, registers the handler's callbacks through `onData`, and finally calls `.fetchResults()` to execute. The returned `MultiSourceResult<TParsed>` reflects both the eager cache result and the network result, tying the mutation into the normalized cache and optimistic-layer machinery covered in [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling).
Sources: [mutation.dart](packages/graphql_flutter/lib/src/widgets/hooks/mutation.dart#L41-L60), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L202-L227)

The result is a `MutationHookResult<TParsed>` pairing `runMutation` with the live `result` snapshot. Because the mutation runs over a watched observable, cache updates triggered by the mutation automatically rebroadcast into `result`, so the UI reflects both the optimistic value and the reconciled server response without extra wiring.
Sources: [mutation.dart](packages/graphql_flutter/lib/src/widgets/hooks/mutation.dart#L6-L19)

## useSubscription: Streaming with Connectivity-Aware Reconnection
`useSubscription` is structurally distinct from the query and mutation hooks because subscriptions are inherently streaming and long-lived, so it does not use the watch primitive at all. The public `useSubscription(options, {onSubscriptionResult})` resolves the client and delegates to `useSubscriptionOnClient`, which creates the stream through a dedicated `_SubscriptionHook` and then wraps it with `useStream`. The initial snapshot is an optimistic `QueryResult.optimistic` when `options.optimisticResult` is provided, otherwise a `QueryResult.loading` — never a null or unexecuted state.
Sources: [subscription.dart](packages/graphql_flutter/lib/src/widgets/hooks/subscription.dart#L18-L50)

Inside `_SubscriptionHookState`, `_initSubscription()` calls `client.subscribe(options)` to open the stream, and — when an `onSubscriptionResult` callback is supplied — maps the stream so the callback fires with both the `QueryResult` and the `client` on every emission. This is the hook-level equivalent of the `Subscription` widget's `onSubscriptionResult`, and it delegates policy merging to `GraphQLClient.subscribe`, which applies `defaultPolicies.subscribe` before hitting the `QueryManager`.
Sources: [subscription.dart](packages/graphql_flutter/lib/src/widgets/hooks/subscription.dart#L77-L95), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L307-L313)

The distinguishing feature is **network resilience**. On `initHook` the state also subscribes to `Connectivity().onConnectivityChanged`, and `_onNetworkChange` re-initializes the subscription when the device transitions from offline (`ConnectivityResult.none`) to online (`mobile` or `wifi`). On Android, where the connectivity state is unreliable, it validates the transition with an `InternetAddress.lookup('google.com')` before reconnecting, falling back to the offline state on a `SocketException`. `didUpdateHook` re-initializes whenever the options or client change, and `dispose` cancels the connectivity listener. The transport beneath this — the WebSocket link that actually carries subscription frames — is documented in [WebSocketLink and Subscription Transport](20-websocketlink-and-subscription-transport).
Sources: [subscription.dart](packages/graphql_flutter/lib/src/widgets/hooks/subscription.dart#L89-L144)

## Lifecycle and Memory Management
Because hooks own resources across rebuilds, their lifecycle contracts are the most important correctness property of the API. The `_WatchQueryHook` and `_SubscriptionHook` both implement `dispose()` to release native resources, and both use `didUpdateHook` to decide between preservation and reconnection. The table below contrasts how each hook manages its underlying resource.

| Hook | Resource created | Reconnect trigger | Disposal |
|---|---|---|---|
| `useWatchQuery` / `useWatchMutation` | `ObservableQuery` via `watchQuery` | `client` or `options` identity change | `ObservableQuery.close()` |
| `useQuery` | stream snapshot + persistent `onData` callbacks | options/query change (via `useEffect`) | effect cleanup removes callbacks |
| `useMutation` | stream snapshot + per-run callbacks | options/client/query change (via `useCallback`) | callbacks scoped to each run |
| `useSubscription` | `Stream` via `client.subscribe` + connectivity listener | options/client change, or offline→online | cancel connectivity listener; stream GC'd with hook |

Sources: [watch_query.dart](packages/graphql_flutter/lib/src/widgets/hooks/watch_query.dart#L26-L58), [subscription.dart](packages/graphql_flutter/lib/src/widgets/hooks/subscription.dart#L89-L110)

The practical rule for intermediate developers is: **pass stable option objects** (or rely on the `useMemoized` conversions) so that identity-based `didUpdateHook` checks do not reconnect the underlying query on every build, and prefer the `*OnClient` variants when you manage the client yourself to avoid redundant provider lookups.
Sources: [watch_query.dart](packages/graphql_flutter/lib/src/widgets/hooks/watch_query.dart#L72-L86)

## The Widget Layer Is Built on These Hooks
A key architectural insight is that the classic `Query`, `Mutation`, and `Subscription` widgets are now **thin `HookWidget` wrappers** over these very hooks. `Query` extends `HookWidget`, calls `useGraphQLClient()`, and delegates to `QueryOnClient`, whose `build` calls `useQueryOnClient` and forwards `result`, `refetch`, and `fetchMore` into the builder. `Mutation` and `Subscription` follow the identical pattern through `useMutationOnClient` and `useSubscriptionOnClient`. This means the hooks are the true foundation of the Flutter integration layer, and the widgets are a compatibility facade — a fact that also explains why the widget files import from the `hooks/` directory.
Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/query.dart#L15-L59), [mutation.dart](packages/graphql_flutter/lib/src/widgets/mutation.dart#L14-L54), [subscription.dart](packages/graphql_flutter/lib/src/widgets/subscription.dart#L57-L106)

## API Summary
The complete hook surface, its return type, and the client-resolution variant are summarized below. Every hook has a context-based form and an `*OnClient` form for explicit client injection.

| Hook | Return type | On-client variant | Key handles / callbacks |
|---|---|---|---|
| `useGraphQLClient` | `GraphQLClient` | — | reactive client from provider |
| `useWatchQuery` | `ObservableQuery<TParsed>` | `useWatchQueryOnClient` | raw observable |
| `useWatchMutation` | `ObservableQuery<TParsed>` | `useWatchMutationOnClient` | raw observable |
| `useQuery` | `QueryHookResult<TParsed>` | `useQueryOnClient` | `result`, `refetch`, `fetchMore` |
| `useMutation` | `MutationHookResult<TParsed>` | `useMutationOnClient` | `runMutation`, `result` |
| `useSubscription` | `QueryResult<TParsed>` | `useSubscriptionOnClient` | `onSubscriptionResult` |

Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/hooks/query.dart#L13-L28), [mutation.dart](packages/graphql_flutter/lib/src/widgets/hooks/mutation.dart#L11-L28), [subscription.dart](packages/graphql_flutter/lib/src/widgets/hooks/subscription.dart#L10-L28)

## Where to Go Next
To understand what happens inside `client.queryManager.watchQuery` and `client.subscribe`, read [QueryManager: The Central Execution Entrypoint](8-querymanager-the-central-execution-entrypoint) and [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design). For the option objects these hooks consume — and the `QueryResult` factories (`unexecuted`, `loading`, `optimistic`) they seed snapshots with — see [Options and QueryResult Data Model](11-options-and-queryresult-data-model) and [Fetch Policies and Error Policies](10-fetch-policies-and-error-policies). To wire the provider that `useGraphQLClient` depends on, revisit [Wrapping the App with GraphQLProvider and the InheritedWidget Lookup](5-wrapping-the-app-with-graphqlprovider-and-the-inheritedwidget-lookup) and [CacheProvider and Hive Initialization](24-cacheprovider-and-hive-initialization). Finally, for the widget-based equivalents of everything on this page, continue to [Query, Mutation, and Subscription Widgets at a Glance](6-query-mutation-and-subscription-widgets-at-a-glance).