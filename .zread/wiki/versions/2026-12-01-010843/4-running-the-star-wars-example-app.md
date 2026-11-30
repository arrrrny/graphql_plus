The Star Wars demo is the fastest way to see `graphql_flutter` do real work: it boots a local GraphQL server, connects a Flutter client over both HTTP and WebSocket, and renders three tabs that exercise the three core operations — **query**, **subscription**, and **paginated query with `fetchMore`**. This page walks you from a clean checkout to a running app on a simulator, a physical device, or Chrome, and explains what each moving part is doing so the demo stops being magic.

Everything described here lives under `examples/starwars`, which is a standalone Flutter project rather than part of the Melos workspace (Melos only globs `packages/**`).

Sources: [melos.yaml](melos.yaml#L1-L10), [pubspec.yaml](examples/starwars/pubspec.yaml#L1-L19)

## What You Are Actually Running

Two processes are involved, and confusing them is the single most common beginner mistake. The **server** is a pure Dart package that publishes a GraphQL endpoint on port `3000`; the **client** is the Flutter app that talks to it. The `Makefile` in the example encodes exactly this split, with `CC=dart` for server-side commands and `CC_UI=flutter` for everything client-side.

```mermaid
flowchart TD
    A["make (default target)"] --> B["fmt: flutter format . / flutter analyze ."]
    A --> C["dep: dart pub get in server/ + flutter pub get"]
    C --> D["make server !&"]
    D --> E["dart pub run graphql_starwars_test_server"]
    E --> F["GraphQL HTTP :3000/graphql"]
    E --> G["WebSocket :3000/subscriptions"]
    F --> H["flutter run  (iOS / Android)"]
    G --> H
    F --> I["flutter run -d chrome"]
    G --> I
```

The default target does not start anything on its own — it formats, analyzes, fetches dependencies, and then prints the instruction to run the server yourself in the background. That is why the README's canonical command is `make && make server !&`, where `!&` backgrounds the process so your terminal is free for the client.

Sources: [Makefile](examples/starwars/Makefile#L1-L22), [README.md](examples/starwars/README.md#L1-L19)

## Prerequisites

| Requirement | Why it is needed | Where it is used |
| --- | --- | --- |
| Dart SDK | Runs the test GraphQL server | `dart pub run graphql_starwars_test_server` |
| Flutter SDK | Builds and runs the client | `flutter pub get`, `flutter run` |
| `make` | Wraps the format/get/server steps | `examples/starwars/Makefile` |
| Android emulator or iOS simulator (optional) | Target for `flutter run` | `host` selection in `main.dart` |
| Chrome (optional) | Web target via `flutter run -d chrome` | `web/index.html` |

The client pins `sdk: ">=2.13.0 <4.0.0"` and pulls `graphql_flutter` from the local monorepo by relative path, so you must run the example from inside the cloned repository — the path dependency `../../packages/graphql_flutter` will not resolve from a standalone copy.

Sources: [pubspec.yaml](examples/starwars/pubspec.yaml#L6-L16), [Makefile](examples/starwars/Makefile#L1-L18)

## Step 1 — Install Dependencies

Run the default target once. It formats and analyzes the project, then resolves packages for both the server and the Flutter app:

```bash
cd examples/starwars
make
```

Under the hood this executes `flutter format .`, `flutter analyze .`, `cd server; dart pub get`, and `flutter pub get`. The server has its own `pubspec.yaml` with `graphql_starwars_test_server: ^0.1.0` plus git `dependency_overrides` pointing at a fork of the Angel GraphQL packages, which is why the server directory needs its own resolution step rather than sharing the app's.

Sources: [Makefile](examples/starwars/Makefile#L5-L11), [server/pubspec.yaml](examples/starwars/server/pubspec.yaml#L1-L21)

## Step 2 — Start the Server in the Background

```bash
make server !&
```

This runs `dart pub run graphql_starwars_test_server`, which exposes two endpoints on port `3000`: `/graphql` for queries and mutations, and `/subscriptions` for the live review feed. Leave this running; if the port is occupied the client will fail with a connection error rather than a GraphQL error, which is a useful diagnostic signal.

Sources: [Makefile](examples/starwars/Makefile#L13-L14), [main.dart](examples/starwars/lib/main.dart#L19-L20)

## Step 3 — Point the Client at the Right Host

The app computes its host dynamically because Android's emulator cannot reach the host machine through `127.0.0.1`:

```dart
String get host {
  if (UniversalPlatform.isAndroid) {
    return '10.0.2.2';
  } else {
    return '127.0.0.1';
  }
}

final graphqlEndpoint = 'http://$host:3000/graphql';
final subscriptionEndpoint = 'ws://$host:3000/subscriptions';
```

`10.0.2.2` is the emulator's alias for the host loopback interface; iOS simulators and Chrome share the host network stack and therefore use `127.0.0.1`. If you run on a **physical device**, neither address works — substitute your machine's LAN IP.

Sources: [main.dart](examples/starwars/lib/main.dart#L10-L20)

## Step 4 — Run the Client

Pick one target:

| Command | Target | Notes |
| --- | --- | --- |
| `flutter run` | Default (usually iOS simulator) | Uses `127.0.0.1` |
| `flutter run -d chrome` | Web | Screenshot in `for_web.png` |
| `flutter run -d <android-id>` | Android emulator | Switches host to `10.0.2.2` |

Before `runApp`, the entrypoint awaits `initHiveForFlutter()`, which initializes the Hive-backed local cache so normalized data persists across hot restarts. Forgetting this call is the classic cause of a Hive initialization exception at startup.

Sources: [main.dart](examples/starwars/lib/main.dart#L22-L25), [README.md](examples/starwars/README.md#L10-L19)

## Anatomy of the Running App

`MyApp` wraps `MaterialApp` in a `ClientProvider`, and `MyHomePage` swaps between three tabs through a `BottomNavigationBar`. Each tab maps to one GraphQL operation type, which makes the demo a compact reference for the widget API.

```mermaid
flowchart LR
    subgraph Root["main.dart"]
      CP["ClientProvider(uri, subscriptionUri)"]
      MP["MaterialApp"]
      HB["_MyHomePageState: _selectedIndex"]
    end
    CP --> MP --> HB
    HB -->|0| EP["EpisodePage -> HeroForEpisode (Query)"]
    HB -->|1| RP["ReviewsPage -> ReviewFeed (Subscription)"]
    HB -->|2| PR["PagingReviews (Query + fetchMore)"]
```

| Tab | Widget | Operation | Concept demonstrated |
| --- | --- | --- | --- |
| Episodes | `HeroForEpisode` | `Query` with variables and inline fragments | Loading state, `refetch`, polymorphic results |
| Reviews | `ReviewFeed` | `Subscription` | WebSocket streaming, `ResultAccumulator.appendUniqueEntries` |
| Paging | `PagingReviews` | `Query` with `FetchPolicy.cacheFirst` | `fetchMore` with `updateQuery` merging pages |

Sources: [main.dart](examples/starwars/lib/main.dart#L27-L80), [graphql_view.dart](examples/starwars/lib/view/client/graphql_view.dart#L1-L28)

## How the Client Is Wired

`ClientProvider` is a thin `StatelessWidget` that builds the client once via `clientFor(...)` and hands it to `GraphQLProvider`. The factory composes a `Link` chain: an `HttpLink` for queries and mutations, and — when a subscription URI is supplied — a `WebSocketLink` joined with `Link.split` on `request.isSubscription`. The cache is a `GraphQLCache` backed by `HiveStore`, and the client is held in a `ValueNotifier<GraphQLClient>` so it can be swapped reactively.

`clientFor` also defines `uuidFromObject`, a `dataIdFromObject` function that builds cache keys as `typeName/id` (for example `Human/1000`). The demo does not pass it into the cache, but it is the canonical illustration of how normalization identifiers are derived.

Sources: [graphql_provider.dart](examples/starwars/lib/utils/graphql_provider.dart#L4-L34), [graphql_view.dart](examples/starwars/lib/view/client/graphql_view.dart#L7-L27)

## The Three Tabs in Detail

**Episodes (query).** `HeroForEpisode` issues `query HeroForEpisode($ep: Episode!)` with `variables: {'ep': episodeToJson(episode)}` and uses inline fragments (`... on Droid`, `... on Human`) to select type-specific fields. The builder handles `result.hasException`, shows a `CircularProgressIndicator` while `result.isLoading`, pretty-prints `result.data` via `getPrettyJSONString`, and enables a **REFETCH** button wired to the `refetch` callback.

Sources: [hero_query.dart](examples/starwars/lib/view/episode/hero_query.dart#L13-L67), [episode.dart](examples/starwars/lib/model/episode/episode.dart#L10-L51)

**Reviews (subscription).** `ReviewFeed` declares `subscription reviewAdded` and renders through `ResultAccumulator.appendUniqueEntries`, which de-duplicates streamed payloads and passes the accumulated list to `DisplayReviews` in reverse order so the newest review appears first.

Sources: [review_subscription.dart](examples/starwars/lib/view/review/review_subscription.dart#L8-L37), [review_view.dart](examples/starwars/lib/view/review/review_view.dart#L4-L56)

**Paging (query + fetchMore).** `PagingReviews` starts at `page: 0` with `FetchPolicy.cacheFirst`, computes `nextPage` from the response, and on button press calls `fetchMore(FetchMoreOptions.partial(...))` with an `updateQuery` that concatenates the existing and incoming review arrays. Note the guard `result.isLoading && result.data == null` for the first load only — subsequent page loads keep the current list visible while the spinner shows.

Sources: [review_page_list.dart](examples/starwars/lib/view/review/review_page_list.dart#L13-L83)

## Project Layout

```
examples/starwars/
├── Makefile                     # fmt / dep / server / clean targets
├── README.md                    # canonical run instructions
├── pubspec.yaml                 # starwars_app, path-dep on graphql_flutter
├── for_web.png                  # web screenshot
├── server/pubspec.yaml          # graphql_starwars_test_server
├── android/  ios/  web/         # platform runners
└── lib/
    ├── main.dart                # host selection, initHiveForFlutter, tabs
    ├── generated_plugin_registrant.dart
    ├── model/
    │   ├── episode/episode.dart # Episode enum + JSON helpers
    │   └── review/review.dart   # Review model + displayReview
    ├── utils/graphql_provider.dart  # clientFor + uuidFromObject
    └── view/
        ├── client/graphql_view.dart # ClientProvider
        ├── episode/                 # episode_page, hero_query
        └── review/                  # review_page, review_page_list,
                                     # review_subscription, review_view
```

Sources: [pubspec.yaml](examples/starwars/pubspec.yaml#L1-L19), [main.dart](examples/starwars/lib/main.dart#L1-L25)

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `SocketException` / connection refused | Server not running, or still resolving git overrides | Re-run `make server !&` and watch its output |
| App hangs on spinner forever | Wrong host for the target | Android → `10.0.2.2`; physical device → LAN IP |
| Hive-related exception at launch | `initHiveForFlutter()` not awaited | Keep the `await` in `main` before `runApp` |
| `flutter pub get` fails resolving `graphql_flutter` | Run from outside the monorepo | `cd` into the cloned repo first |
| Subscription tab shows nothing | WebSocket endpoint blocked or server down | Verify `ws://$host:3000/subscriptions` |
| Analyze/format errors block `make` | Unformatted Dart | `flutter format .` then retry |

Sources: [main.dart](examples/starwars/lib/main.dart#L10-L25), [Makefile](examples/starwars/Makefile#L5-L18), [server/pubspec.yaml](examples/starwars/server/pubspec.yaml#L11-L21)

## Where to Go Next

Now that the demo is running, the natural progression is to understand the pieces you just saw in action. Continue with [Wrapping the App with GraphQLProvider and the InheritedWidget Lookup](5-wrapping-the-app-with-graphqlprovider-and-the-inheritedwidget-lookup) to see how `ClientProvider` propagates the client down the tree, then [Query, Mutation, and Subscription Widgets at a Glance](6-query-mutation-and-subscription-widgets-at-a-glance) for the full widget catalogue. For the broader workspace context behind the `make`/`melos` split, see [Monorepo Layout and Melos Tooling](3-monorepo-layout-and-melos-tooling), and for the underlying streaming behaviour that makes the Reviews tab tick, read [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design).