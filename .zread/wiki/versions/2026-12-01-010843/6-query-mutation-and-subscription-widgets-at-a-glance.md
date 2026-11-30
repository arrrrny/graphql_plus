In the previous step you wrapped your app in a `GraphQLProvider` so that a `GraphQLClient` becomes reachable from the widget tree. This page introduces the three purpose-built widgets that turn that client into reactive UI: **`Query`** for reading data, **`Mutation`** for changing data, and **`Subscription`** for live data streams. The goal here is orientation, not exhaustive depth — by the end you will recognize each widget's shape, know which builder callback it hands you, and understand how all three share the same underlying plumbing. The three widgets are small `HookWidget` wrappers that locate the client from context and delegate the real work to a matching hook, so everything you learn here transfers directly to the [Hooks API](23-hooks-api-usequery-usemutation-and-usesubscription).

Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/query.dart#L13-L34), [mutation.dart](packages/graphql_flutter/lib/src/widgets/mutation.dart#L12-L33), [subscription.dart](packages/graphql_flutter/lib/src/widgets/subscription.dart#L57-L79)

## The Shared Architecture Behind All Three Widgets
Before looking at each widget individually, it helps to see the single pattern they all follow. Every one of these widgets is a **`HookWidget`** that performs exactly two steps inside `build`: it fetches the `GraphQLClient` from the nearest `GraphQLProvider` using the `useGraphQLClient()` hook, and then it hands that client plus your `options` and `builder` to an `*OnClient` companion widget that does the actual streaming. This two-layer split exists so you can either let the widget discover the client automatically (the common case) or inject a specific client explicitly (useful for testing or multi-client setups). The diagram below traces that flow from the provider at the top of the tree down to the `builder` that paints your interface.

The diagram reads top-to-bottom: the `GraphQLProvider` (an `InheritedWidget`) publishes a `GraphQLClient`; each widget pulls it via `useGraphQLClient`; the widget then forwards to its `*OnClient` twin, which runs the corresponding hook and streams a `QueryResult` into your `builder`.

```mermaid
flowchart TD
    Provider["GraphQLProvider (InheritedWidget)"] -->|publishes| Client["GraphQLClient"]
    Client -->|useGraphQLClient| Q["Query"]
    Client -->|useGraphQLClient| M["Mutation"]
    Client -->|useGraphQLClient| S["Subscription"]
    Q --> QOC["QueryOnClient -> useQueryOnClient"]
    M --> MOC["MutationOnClient -> useMutationOnClient"]
    S --> SOC["SubscriptionOnClient -> useSubscriptionOnClient"]
    QOC -->|streams QueryResult + refetch/fetchMore| QB["QueryBuilder"]
    MOC -->|provides runMutation + result| MB["MutationBuilder"]
    SOC -->|streams latest QueryResult| SB["SubscriptionBuilder"]
```

Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/query.dart#L25-L59), [graphql_client.dart](packages/graphql_flutter/lib/src/widgets/hooks/graphql_client.dart#L5-L8), [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L15-L16)

## The Query Widget: Streaming Reads
The **`Query`** widget is the one you will reach for most often. You give it a `QueryOptions` object (which carries your `document`, `variables`, and optional settings like `pollInterval`) and a `builder`. The builder is invoked repeatedly as new results arrive on the query's stream, so your UI rebuilds automatically whenever the data changes — during loading, on success, and on error. The `QueryBuilder` signature hands you the current `QueryResult` plus two optional callbacks: **`refetch`** to manually re-run the query and **`fetchMore`** to load an additional page and merge it into the existing result. The example below, drawn from the Star Wars app, shows the canonical pattern of branching on the result's state flags before rendering.

```dart
Query(
  options: QueryOptions(
    document: gql(r'''
      query HeroForEpisode($ep: Episode!) {
        hero(episode: $ep) { __typename name }
      }
    '''),
    variables: <String, String>{'ep': episodeToJson(episode)},
  ),
  builder: (QueryResult result, {refetch, fetchMore}) {
    if (result.hasException) {
      return Text(result.exception.toString());
    }
    return Column(
      children: [
        if (result.isLoading) const Center(child: CircularProgressIndicator()),
        if (result.data != null) Text(getPrettyJSONString(result.data)),
        ElevatedButton(
          onPressed: result.isNotLoading ? refetch : null,
          child: const Text('REFETCH'),
        ),
      ],
    );
  },
)
```

The convenience flags you see here — `isLoading`, `isNotLoading`, and `hasException` — are defined directly on `QueryResult`, so the same branching style works uniformly across all three widgets. Pagination and refetching are covered in depth in [Operation Cancellation and fetchMore Pagination](12-operation-cancellation-and-fetchmore-pagination), while the meaning of the various result states is unpacked in [Options and QueryResult Data Model](11-options-and-queryresult-data-model).

Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/query.dart#L7-L34), [hero_query.dart](examples/starwars/lib/view/episode/hero_query.dart#L13-L67), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L132-L148)

## The Mutation Widget: Triggering Changes
The **`Mutation`** widget looks almost identical to `Query`, but with one crucial difference in the builder. Where `Query` streams results to you, `Mutation` hands you a **`runMutation`** function as the builder's first argument and a nullable `QueryResult` as the second. Nothing happens until you call `runMutation` with a map of variables — typically from a button's `onPressed` callback — which is why mutations are described as *imperative* while queries are *declarative*. When you invoke it, the widget's stream emits the result and the builder runs again so you can react to loading, success, or failure. You can also pass an `optimisticResult` to `runMutation` to update the cache immediately, before the server responds.

```dart
Mutation(
  options: MutationOptions(
    document: gql(addStar),
    update: (GraphQLDataProxy cache, QueryResult result) => cache,
    onCompleted: (dynamic resultData) => print(resultData),
  ),
  builder: (RunMutation runMutation, QueryResult result) {
    return FloatingActionButton(
      onPressed: () => runMutation({'starrableId': <A_STARTABLE_REPOSITORY_ID>}),
      tooltip: 'Star',
      child: const Icon(Icons.star),
    );
  },
)
```

The `RunMutation` typedef shows that the function accepts your variables map plus an optional `optimisticResult`. Cache updates via the `update` callback and optimistic layers are explained fully in [Optimistic Layers and Transaction Handling](15-optimistic-layers-and-transaction-handling) and [Direct Cache Access via the GraphQLDataProxy API](16-direct-cache-access-via-the-graphqldataproxy-api).

Sources: [mutation.dart](packages/graphql_flutter/lib/src/widgets/mutation.dart#L7-L54), [mutation.dart hooks](packages/graphql_flutter/lib/src/widgets/hooks/mutation.dart#L6-L9), [README.md](packages/graphql_flutter/README.md#L365-L395)

## The Subscription Widget: Live Streams
The **`Subscription`** widget maintains a long-lived connection to the server and rebuilds your UI every time a new event arrives. Its `SubscriptionBuilder` receives only the **most recent** `QueryResult`, which means the widget shows just the latest event rather than the full history. To accumulate events into a growing list — the typical pattern for a live feed — you wrap your content in the companion **`ResultAccumulator`** widget, which folds each new result into a list and only triggers a rebuild when the accumulator returns a non-null value. The widget also accepts an optional `onSubscriptionResult` callback that fires on every event and receives the `client`, letting you run side effects. The snippet below is the exact `ResultAccumulator.appendUniqueEntries` pattern used by the Star Wars review feed.

```dart
Subscription(
  options: SubscriptionOptions(
    document: gql(r'''
      subscription reviewAdded {
        reviewAdded { stars, commentary, episode }
      }
    '''),
  ),
  builder: (result) {
    if (result.hasException) return Text(result.exception.toString());
    if (result.isLoading) return const Center(child: CircularProgressIndicator());
    return ResultAccumulator.appendUniqueEntries(
      latest: result.data,
      builder: (context, {results}) =>
          DisplayReviews(reviews: results.reversed.toList()),
    );
  },
)
```

The `appendUniqueEntries` constructor uses an accumulator that skips duplicates by returning `null`, which prevents an unnecessary `setState`. Subscriptions require a link setup that routes subscription operations over a WebSocket, and the transport layer is detailed in [WebSocketLink and Subscription Transport](20-websocketlink-and-subscription-transport).

Sources: [subscription.dart](packages/graphql_flutter/lib/src/widgets/subscription.dart#L7-L106), [result_accumulator.dart](packages/graphql_flutter/lib/src/widgets/result_accumulator.dart#L13-L74), [review_subscription.dart](examples/starwars/lib/view/review/review_subscription.dart#L8-L37)

## Choosing the Right Widget
The three widgets deliberately mirror one another so that switching between them feels natural, yet each is tuned to a distinct kind of data flow. The table below summarizes the mental model: what triggers execution, what the builder receives, and when the builder re-runs.

| Widget | Purpose | Builder receives | What triggers a rebuild |
| --- | --- | --- | --- |
| `Query` | Read data (declarative) | `QueryResult` + `refetch` + `fetchMore` | Every emission on the query stream (loading, data, errors, poll) |
| `Mutation` | Change data (imperative) | `runMutation` + nullable `QueryResult` | When `runMutation` is called and when its result arrives |
| `Subscription` | Live event stream | Most recent `QueryResult` only | Every new event pushed from the server |

Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/query.dart#L7-L11), [mutation.dart](packages/graphql_flutter/lib/src/widgets/mutation.dart#L7-L10), [subscription.dart](packages/graphql_flutter/lib/src/widgets/subscription.dart#L15-L16)

## Two Variants and a Direct Escape Hatch
Every widget ships in two flavors that share the same name root. The plain form — `Query`, `Mutation`, `Subscription` — reads the client from context, while the **`...OnClient`** form (`QueryOnClient`, `MutationOnClient`, `SubscriptionOnClient`) takes an explicit `client` argument and skips the context lookup entirely. This is the seam you use in widget tests, where you construct a client with a mock link and pass it straight in. When you need the raw `GraphQLClient` itself — for example to call direct cache methods outside of any single operation — the **`GraphQLConsumer`** widget exposes it from any `context` beneath a `GraphQLProvider`. All of these are re-exported from the package's public entrypoint, so a single `import 'package:graphql_flutter/graphql_flutter.dart';` gives you everything on this page.

| Widget | Client source | Typical use |
| --- | --- | --- |
| `Query` / `Mutation` / `Subscription` | `useGraphQLClient()` from context | Production UI under a `GraphQLProvider` |
| `QueryOnClient` / `MutationOnClient` / `SubscriptionOnClient` | Explicit `client` parameter | Testing and multi-client scenarios |
| `GraphQLConsumer` | `GraphQLProvider.of(context)` | Direct client and cache access |

Sources: [query.dart](packages/graphql_flutter/lib/src/widgets/query.dart#L36-L59), [graphql_consumer.dart](packages/graphql_flutter/lib/src/widgets/graphql_consumer.dart#L7-L22), [graphql_flutter.dart](packages/graphql_flutter/lib/graphql_flutter.dart#L5-L17)

## Where to Go Next
You now recognize the three widgets and the shared pattern that powers them. To deepen your understanding, follow the catalog in this order. First, revisit [Wrapping the App with GraphQLProvider and the InheritedWidget Lookup](5-wrapping-the-app-with-graphqlprovider-and-the-inheritedwidget-lookup) to see exactly how the client these widgets consume is published. Then continue into the [Hooks API: useQuery, useMutation, and useSubscription](23-hooks-api-usequery-usemutation-and-usesubscription), which exposes the same capabilities imperatively for when widget nesting becomes awkward. From there, the [Core Execution Engine](7-client-architecture-and-apollo-client-lineage) pages explain how a `QueryOptions` becomes a running operation, and [Fetch Policies and Error Policies](10-fetch-policies-and-error-policies) clarifies the result states your builders branch on.