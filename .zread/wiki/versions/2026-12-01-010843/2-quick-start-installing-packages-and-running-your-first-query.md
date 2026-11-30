This page walks you through installing the `graphql_plus` monorepo packages, constructing a `GraphQLClient`, and executing your first query — both in pure Dart and in a Flutter app. By the end, you will have a working client connected to any GraphQL server, with a normalized in-memory cache ready to go.

## Choosing the Right Package

The monorepo ships **two packages** that share the same core execution engine. Your choice depends on whether you need Flutter widgets and hooks or just the headless Dart client.

| Package | Import Path | Use Case | Key Exports |
|:--------|:------------|:---------|:------------|
| `graphql_plus` | `package:graphql_plus/graphql_plus.dart` | Pure Dart applications, CLI tools, backend services | `GraphQLClient`, `QueryOptions`, `GraphQLCache`, `HttpLink`, `AuthLink`, `WebSocketLink`, `gql()` |
| `graphql_flutter` | `package:graphql_flutter/graphql_flutter.dart` | Flutter apps needing `Query`/`Mutation`/`Subscription` widgets, hooks, and `GraphQLProvider` | Everything from `graphql_plus` **plus** `GraphQLProvider`, `Query`, `Mutation`, `Subscription`, `useQuery`, `useMutation`, `initHiveForFlutter` |

The `graphql_flutter` package re-exports the entire `graphql_plus` public API via `export 'package:graphql/client.dart'`, so importing `graphql_flutter` gives you access to both layers without a second import.

Sources: [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L1-L14), [graphql_flutter.dart](packages/graphql_flutter/lib/graphql_flutter.dart#L1-L20)

## Installation

### For Pure Dart (`graphql_plus`)

Add the dependency to your `pubspec.yaml`:

```yaml
dependencies:
  graphql_plus: ^5.2.5
```

Or use the Dart CLI:

```console
$ dart pub add graphql_plus
```

Then import the library in your Dart file:

```dart
import 'package:graphql_plus/graphql_plus.dart';
```

The package requires **Dart SDK `>=3.0.0 <4.0.0`**. Its transitive dependencies include `gql`, `gql_link`, `gql_http_link`, `normalize`, `hive_ce`, `rxdart`, and `web_socket_channel` — all resolved automatically by pub.

Sources: [pubspec.yaml](packages/graphql_plus/pubspec.yaml#L1-L36), [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L1-L14)

### For Flutter (`graphql_flutter`)

Add the dependency to your `pubspec.yaml`:

```yaml
dependencies:
  graphql_flutter: ^5.3.0
```

Or use the Flutter CLI:

```console
$ flutter pub add graphql_flutter
```

Then import it:

```dart
import 'package:graphql_flutter/graphql_flutter.dart';
```

The Flutter package requires **Dart SDK `>=3.0.0 <4.0.0`** and **Flutter `>=2.11.0`**. It supports Android, iOS, Linux, macOS, Web, and Windows. On Android, **Java 17** and **Gradle 8.4** are required for compatibility.

Sources: [pubspec.yaml](packages/graphql_flutter/pubspec.yaml#L1-L42), [README.md](packages/graphql_flutter/README.md#L68-L121)

## Project Structure at a Glance

Understanding where things live accelerates debugging and contribution. The diagram below shows the top-level layout of the monorepo and the internal structure of the core `graphql_plus` package.

```mermaid
graph TD
    ROOT["graphql_plus (Monorepo Root)"]
    ROOT --> PKG_PLUS["packages/graphql_plus"]
    ROOT --> PKG_FLUTTER["packages/graphql_flutter"]
    ROOT --> EXAMPLES["examples/starwars"]
    ROOT --> EXAMPLE["example/"]

    PKG_PLUS --> LIB_PLUS["lib/graphql_plus.dart (barrel export)"]
    LIB_PLUS --> CORE["src/core/ — QueryManager, Options, QueryResult"]
    LIB_PLUS --> CACHE["src/cache/ — GraphQLCache, Store, HiveStore"]
    LIB_PLUS --> LINKS["src/links/ — HttpLink, AuthLink, WebSocketLink"]
    LIB_PLUS --> EXC["src/exceptions/ — OperationException"]

    PKG_FLUTTER --> LIB_FL["lib/graphql_flutter.dart (barrel export)"]
    LIB_FL --> WIDGETS["src/widgets/ — Query, Mutation, Subscription, Provider"]
    LIB_FL --> HOOKS["src/widgets/hooks/ — useQuery, useMutation"]
    LIB_FL --> HIVE["src/hive_init.dart — initHiveForFlutter()"]
```

The `graphql_plus` barrel file (`graphql_plus.dart`) re-exports from five sub-modules: `cache`, `core`, `exceptions`, `graphql_client`, and `links`, plus the `gql()` helper from `utilities`.

Sources: [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L1-L14), [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L10-L33), [graphql_flutter.dart](packages/graphql_flutter/lib/graphql_flutter.dart#L1-L20)

## Your First Query — Pure Dart

A `GraphQLClient` requires exactly two things: a **`Link`** (the network transport chain) and a **`GraphQLCache`** (the normalized data store). The diagram below traces the execution path from your code to the server and back.

```mermaid
sequenceDiagram
    participant App as Your Dart Code
    participant Client as GraphQLClient
    participant QM as QueryManager
    participant Link as HttpLink
    participant Server as GraphQL Server
    participant Cache as GraphQLCache

    App->>Client: client.query(options)
    Client->>QM: query(options)
    QM->>Cache: readNormalized (cacheFirst check)
    alt Cache miss
        QM->>Link: execute(Request)
        Link->>Server: HTTP POST
        Server-->>Link: Response (JSON)
        Link-->>QM: Response
        QM->>Cache: writeNormalized (store data)
    end
    QM-->>Client: QueryResult
    Client-->>App: QueryResult (data + exception)
```

### Step 1: Build the Link

The `HttpLink` is the simplest terminating link — it sends GraphQL documents over HTTP POST:

```dart
final HttpLink httpLink = HttpLink(
  'https://api.github.com/graphql',
);
```

If your server requires authentication, compose an `AuthLink` before the `HttpLink` using `.concat()`:

```dart
final AuthLink authLink = AuthLink(
  getToken: () async => 'Bearer YOUR_PERSONAL_ACCESS_TOKEN',
);

final Link link = authLink.concat(httpLink);
```

For subscriptions, split the link so WebSocket traffic bypasses the HTTP link:

```dart
final WebSocketLink wsLink = WebSocketLink('ws://your-server/subscriptions');
link = Link.split((request) => request.isSubscription, wsLink, link);
```

Sources: [gql_links.dart](packages/graphql_plus/lib/src/links/gql_links.dart#L1-L7), [README.md](packages/graphql_plus/README.md#L97-L123)

### Step 2: Create the Cache

The default `GraphQLCache` uses an `InMemoryStore` that does **not** persist to disk:

```dart
final GraphQLClient client = GraphQLClient(
  cache: GraphQLCache(),
  link: link,
);
```

For disk persistence, wrap a `HiveStore`:

```dart
final store = await HiveStore.open(path: 'my/cache/path');
final GraphQLClient client = GraphQLClient(
  cache: GraphQLCache(store: store),
  link: link,
);
```

Sources: [cache.dart](packages/graphql_plus/lib/src/cache/cache.dart#L30-L40), [README.md](packages/graphql_plus/README.md#L125-L144)

### Step 3: Write and Execute the Query

Use the `gql()` helper to parse a query string into a `DocumentNode`. It automatically injects `__typename` fields required for cache normalization:

```dart
const String readRepositories = r'''
  query ReadRepositories($nRepositories: Int!) {
    viewer {
      repositories(last: $nRepositories) {
        nodes {
          __typename
          id
          name
          viewerHasStarred
        }
      }
    }
  }
''';

final QueryOptions options = QueryOptions(
  document: gql(readRepositories),
  variables: <String, dynamic>{
    'nRepositories': 50,
  },
);

final QueryResult result = await client.query(options);

if (result.hasException) {
  print(result.exception.toString());
}

final List<dynamic> repositories =
    result.data!['viewer']['repositories']['nodes'] as List<dynamic>;
```

Sources: [helpers.dart](packages/graphql_plus/lib/src/utilities/helpers.dart#L54-L63), [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L18-L46), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L139-L184)

### Step 4: Run a Mutation

Mutations follow the same pattern with `MutationOptions` and `client.mutate()`:

```dart
const String addStar = r'''
  mutation AddStar($starrableId: ID!) {
    action: addStar(input: {starrableId: $starrableId}) {
      starrable {
        viewerHasStarred
      }
    }
  }
''';

final MutationOptions options = MutationOptions(
  document: gql(addStar),
  variables: <String, dynamic>{'starrableId': repositoryID},
);

final QueryResult result = await client.mutate(options);
```

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L186-L192), [README.md](packages/graphql_plus/README.md#L211-L263)

## Your First Query — Flutter

Flutter adds a thin widget layer on top of the same client. The `GraphQLProvider` is an `InheritedWidget` that makes the `GraphQLClient` accessible to all descendant widgets.

### Step 1: Initialize Hive (for Persistence)

Call `initHiveForFlutter()` before `runApp()` to set up the Hive storage path:

```dart
void main() async {
  await initHiveForFlutter();
  runApp(MyApp());
}
```

Sources: [hive_init.dart](packages/graphql_flutter/lib/src/hive_init.dart#L17-L32)

### Step 2: Create and Provide the Client

Wrap your `MaterialApp` with `GraphQLProvider`, passing a `ValueNotifier<GraphQLClient>`:

```dart
final HttpLink httpLink = HttpLink('https://api.github.com/graphql');
final AuthLink authLink = AuthLink(
  getToken: () async => 'Bearer YOUR_TOKEN',
);
final Link link = authLink.concat(httpLink);

final client = ValueNotifier<GraphQLClient>(
  GraphQLClient(
    link: link,
    cache: GraphQLCache(store: HiveStore()),
  ),
);

return GraphQLProvider(
  client: client,
  child: MaterialApp(
    title: 'My GraphQL App',
    home: MyHomePage(),
  ),
);
```

Sources: [graphql_provider.dart](examples/starwars/lib/utils/graphql_provider.dart#L15-L34), [graphql_view.dart](examples/starwars/lib/view/client/graphql_view.dart#L7-L27), [README.md](packages/graphql_flutter/README.md#L133-L188)

### Step 3: Use the `Query` Widget

The `Query` widget takes `QueryOptions` and a `builder` callback that receives a `QueryResult` with `refetch` and `fetchMore` helpers:

```dart
Query(
  options: QueryOptions(
    document: gql(r'''
      query HeroForEpisode($ep: Episode!) {
        hero(episode: $ep) {
          __typename
          name
        }
      }
    '''),
    variables: <String, String>{'ep': 'NEWHOPE'},
  ),
  builder: (QueryResult result, {refetch, fetchMore}) {
    if (result.hasException) {
      return Text(result.exception.toString());
    }
    if (result.isLoading) {
      return const CircularProgressIndicator();
    }
    return Text(result.data!['hero']['name']);
  },
)
```

Sources: [hero_query.dart](examples/starwars/lib/view/episode/hero_query.dart#L1-L69), [README.md](packages/graphql_flutter/README.md#L190-L200)

## Configuration Reference

The `GraphQLClient` constructor accepts several optional parameters that control execution behavior:

| Parameter | Type | Default | Purpose |
|:----------|:-----|:--------|:--------|
| `link` | `Link` | *(required)* | Network transport chain (HTTP, WebSocket, etc.) |
| `cache` | `GraphQLCache` | *(required)* | Normalized data store with optional persistence |
| `defaultPolicies` | `DefaultPolicies?` | `DefaultPolicies()` | Per-operation fetch/error/cacheReread defaults |
| `alwaysRebroadcast` | `bool` | `false` | Skip data comparison on cache rebroadcasts |
| `queryRequestTimeout` | `Duration?` | `5 seconds` | Timeout for individual query execution |
| `deduplicatePollers` | `bool` | `false` | Deduplicate concurrent polling queries |

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L42)

### Default Fetch Policies by Operation

| Operation | Default `FetchPolicy` | Default `CacheRereadPolicy` |
|:----------|:---------------------|:----------------------------|
| `watchQuery` | `cacheAndNetwork` | `mergeOptimistic` |
| `query` | `cacheFirst` | `mergeOptimistic` |
| `mutate` | `networkOnly` | `ignoreAll` |
| `subscribe` | `networkOnly` | `mergeOptimistic` |

Sources: [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L13-L19), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L184-L200)

## Troubleshooting Common Setup Issues

| Symptom | Likely Cause | Fix |
|:--------|:-------------|:----|
| `Bad state: Future already completed` | QueryManager timeout race condition | Upgrade to `graphql_plus ^5.2.5` which includes the completer hardening |
| Cache not persisting across restarts | Using default `InMemoryStore` | Pass `GraphQLCache(store: await HiveStore.open(...))` |
| Subscriptions hang or return HTTP errors | `HttpLink` swallowing subscription operations | Use `Link.split((req) => req.isSubscription, wsLink, httpLink)` |
| `MissingPluginException` on Flutter | Hive not initialized before `runApp` | Call `await initHiveForFlutter()` in `main()` |
| Android build fails | Java version mismatch | Set JDK to 17 and Gradle to 8.4 |

Sources: [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L1-L14), [pubspec.yaml](packages/graphql_plus/pubspec.yaml#L1-L5), [README.md](packages/graphql_flutter/README.md#L82-L121)

## Where to Go Next

Now that you have a working client, follow this reading path to deepen your understanding:

1. **[Monorepo Layout and Melos Tooling](3-monorepo-layout-and-melos-tooling)** — Understand how the packages are organized and built with Melos.
2. **[Running the Star Wars Example App](4-running-the-star-wars-example-app)** — Launch the bundled example to see queries, mutations, and subscriptions in action.
3. **[Wrapping the App with GraphQLProvider and the InheritedWidget Lookup](5-wrapping-the-app-with-graphqlprovider-and-the-inheritedwidget-lookup)** — Learn how `GraphQLProvider` propagates the client through the widget tree.
4. **[Query, Mutation, and Subscription Widgets at a Glance](6-query-mutation-and-subscription-widgets-at-a-glance)** — Get a quick reference for all three widget types.
5. **[Client Architecture and Apollo Client Lineage](7-client-architecture-and-apollo-client-lineage)** — Dive into the architectural foundations and Apollo-inspired design.