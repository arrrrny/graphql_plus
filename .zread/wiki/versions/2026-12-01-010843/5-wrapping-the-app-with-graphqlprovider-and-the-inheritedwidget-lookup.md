In Flutter, passing a shared service object like a **`GraphQLClient`** down through dozens of nested widgets via constructor parameters—a pattern known as *prop-drilling*—makes widget trees brittle and difficult to refactor. The `graphql_flutter` package solves this dependency-injection problem using **`GraphQLProvider`**, a `StatefulWidget` backed by a private **`InheritedWidget`** (`_InheritedGraphQLProvider`) and a **`ValueNotifier<GraphQLClient>`**. This page explains how to construct a reactive client container, mount `GraphQLProvider` at the root of your Flutter application, and look up the `GraphQLClient` from any descendant `BuildContext`.

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L1-L16), [README.md](packages/graphql_flutter/README.md#L170-L188)

## Visual Project Structure of the Provider Layer
Within the `graphql_flutter` package, the provider and lookup layer lives inside `lib/src/widgets/` and is re-exported through the package's top-level barrel file `graphql_flutter.dart`. Understanding where these files reside helps you trace how the `InheritedWidget` lookup connects to both widget-based and hook-based consumers.

```text
packages/graphql_flutter/
├── lib/
│   ├── graphql_flutter.dart                       # Exports provider, consumer, widgets, and hooks
│   └── src/
│       └── widgets/
│           ├── graphql_provider.dart              # GraphQLProvider + _InheritedGraphQLProvider
│           ├── graphql_consumer.dart              # GraphQLConsumer builder widget
│           ├── cache_provider.dart                # CacheProvider lifecycle observer using GraphQLProvider.of
│           └── hooks/
│               └── graphql_client.dart            # useGraphQLClient() hook wrapping GraphQLProvider.of
├── test/
│   ├── graphql_consumer_test.dart                 # Verifies assertion when provider is missing
│   └── widgets/
│       ├── query_test.dart                        # Wraps test widgets in GraphQLProvider
│       └── subscription_test.dart                 # Wraps test widgets in GraphQLProvider
└── example/
    └── lib/
        └── graphql_widget/main.dart               # Standalone screen example wrapping CacheProvider
```

Sources: [graphql_flutter.dart](packages/graphql_flutter/lib/graphql_flutter.dart#L1-L20), [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L1-L70), [graphql_consumer.dart](packages/graphql_flutter/lib/src/widgets/graphql_consumer.dart#L1-L23)

## Why GraphQLProvider Uses InheritedWidget and ValueNotifier
Before examining the implementation, two prerequisite Flutter concepts are essential: **`InheritedWidget`** enables O(1) dependency lookup from any descendant `BuildContext` while automatically rebuilding dependents when configuration changes, and **`ValueNotifier<T>`** extends `ChangeNotifier` to hold a mutable value and broadcast change notifications to registered listeners. `GraphQLProvider` combines both so that a single `GraphQLClient` instance (or a replacement client swapped at runtime) is shared efficiently across the entire widget subtree without unnecessary root rebuilds.

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L22-L46), [hooks/graphql_client.dart](packages/graphql_flutter/lib/src/widgets/hooks/graphql_client.dart#L1-L9)

The diagram below illustrates the relationship between the public **`GraphQLProvider`**, its private **`_InheritedGraphQLProvider`**, and the widgets or hooks that consume the client from the element tree.

```mermaid
flowchart TD
    subgraph ProviderLayer["Provider Layer (graphql_provider.dart)"]
        GP["GraphQLProvider (StatefulWidget)"]
        GPS["_GraphQLProviderState"]
        IGP["_InheritedGraphQLProvider (InheritedWidget)"]
        VN["ValueNotifier&lt;GraphQLClient&gt;"]
        CV["clientValue (GraphQLClient snapshot)"]
    end

    subgraph Consumers["Descendant Widgets in Subtree"]
        GC["GraphQLConsumer"]
        HOOK["useGraphQLClient() Hook"]
        CP["CacheProvider"]
        OP["Query / Mutation / Subscription"]
    end

    GP -->|creates state| GPS
    GPS -->|listens to didValueChange| VN
    VN -->|holds instance| CV
    GPS -->|builds| IGP
    IGP -->|exposes| VN
    IGP -->|exposes for comparison| CV

    GC -->|GraphQLProvider.of(context).value| IGP
    HOOK -->|useValueListenable(GraphQLProvider.of(context))| IGP
    CP -->|GraphQLProvider.of(context).value| IGP
    OP -->|consumes client via hook| HOOK
```

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L5-L69), [graphql_consumer.dart](packages/graphql_flutter/lib/src/widgets/graphql_consumer.dart#L9-L22), [hooks/graphql_client.dart](packages/graphql_flutter/lib/src/widgets/hooks/graphql_client.dart#L5-L8)

## Step-by-Step Setup: Wrapping Your App with GraphQLProvider
Setting up `GraphQLProvider` in a Flutter application follows a deterministic sequence from client creation to tree mounting. The flowchart below maps the initialization and widget lookup flow from `main()` to a descendant operation widget.

```mermaid
flowchart LR
    A["main() async"] --> B["await initHiveForFlutter()"]
    B --> C["Create Link & GraphQLCache"]
    C --> D["Wrap GraphQLClient in ValueNotifier"]
    D --> E["runApp(MyApp())"]
    E --> F["Return GraphQLProvider(client, child: MaterialApp)"]
    F --> G["_GraphQLProviderState.initState() adds listener"]
    G --> H["_InheritedGraphQLProvider wraps child"]
    H --> I["Descendant widget calls GraphQLProvider.of(context)"]
    I --> J{"Client value changed?"}
    J -->|No| K["Return current client.value"]
    J -->|Yes| L["didValueChange triggers rebuild & updateShouldNotify"]
    L --> K
```

Sources: [main.dart](examples/starwars/lib/main.dart#L22-L42), [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L22-L68), [graphql_view.dart](examples/starwars/lib/view/client/graphql_view.dart#L7-L27)

### Step 1: Create the Client Inside a ValueNotifier
`GraphQLProvider` expects a **`ValueNotifier<GraphQLClient>`** rather than a raw `GraphQLClient`. Wrapping your client in a `ValueNotifier` allows the provider to listen for instance swaps—such as replacing an unauthenticated client with an authenticated one after user login—and notify the element tree when `notifier.value` changes. You can either construct the `ValueNotifier` directly in your root widget or encapsulate it inside a dedicated factory function like `clientFor` in the Star Wars example.

Sources: [utils/graphql_provider.dart](examples/starwars/lib/utils/graphql_provider.dart#L15-L34), [README.md](packages/graphql_flutter/README.md#L138-L168), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L42)

```dart
// Constructing the GraphQLClient inside a ValueNotifier
final HttpLink httpLink = HttpLink(
  'https://api.github.com/graphql',
);

final Link link = httpLink;

final ValueNotifier<GraphQLClient> client = ValueNotifier<GraphQLClient>(
  GraphQLClient(
    link: link,
    cache: GraphQLCache(),
  ),
);
```

### Step 2: Wrap MaterialApp with GraphQLProvider
At the root of your application, return **`GraphQLProvider`** and pass `client: client` along with `child: MaterialApp(...)`. Placing `GraphQLProvider` as an ancestor of `MaterialApp` (or inside `MaterialApp`'s `builder`) ensures that every route, dialog, bottom sheet, and screen pushed onto the Navigator stack sits underneath `_InheritedGraphQLProvider` and can access the same client instance.

Sources: [README.md](packages/graphql_flutter/README.md#L172-L188), [main.dart](examples/starwars/lib/main.dart#L27-L42), [graphql_view.dart](examples/starwars/lib/view/client/graphql_view.dart#L20-L27)

```dart
class MyApp extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return GraphQLProvider(
      client: client,
      child: MaterialApp(
        title: 'GraphQL Demo',
        home: MyHomePage(),
      ),
    );
  }
}
```

## Under the Hood: StatefulWidget and InheritedWidget Lookup
The implementation in `graphql_provider.dart` is compact (70 lines total) and separates public API surface (`GraphQLProvider`) from internal Flutter element mechanics (`_GraphQLProviderState` and `_InheritedGraphQLProvider`). Examining each component reveals how Flutter's `State` lifecycle and `InheritedWidget` dependency tracking cooperate.

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L1-L70)

| Class / Method | Type / Signature | Responsibility |
|:---|:---|:---|
| `GraphQLProvider` | `StatefulWidget` | Holds `ValueNotifier<GraphQLClient>? client` and `Widget? child`; exposes static lookup `GraphQLProvider.of(context)` |
| `_GraphQLProviderState.initState` | `void initState()` | Registers `didValueChange` as a listener on `widget.client` |
| `_GraphQLProviderState.didValueChange` | `void didValueChange()` | Calls `setState(() {})` when `client` notifies its listeners |
| `_GraphQLProviderState.dispose` | `void dispose()` | Removes `didValueChange` listener before state destruction |
| `_InheritedGraphQLProvider` | `InheritedWidget` | Stores both `ValueNotifier<GraphQLClient> client` and `GraphQLClient clientValue` |
| `_InheritedGraphQLProvider.of` | `factory _InheritedGraphQLProvider.of(BuildContext)` | Calls `context.dependOnInheritedWidgetOfExactType` and asserts non-null |
| `GraphQLProvider.of` | `static ValueNotifier<GraphQLClient> of(BuildContext)` | Public lookup method returning `_InheritedGraphQLProvider.of(context).client` |
| `updateShouldNotify` | `bool updateShouldNotify(oldWidget)` | Compares `clientValue != oldWidget.clientValue` to decide if dependents rebuild |

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L5-L69)

### Lifecycle Listener Management
When `_GraphQLProviderState` initializes, `initState()` attaches `didValueChange` to `widget.client!`. Whenever the `ValueNotifier` fires (because `client.value` was reassigned), `didValueChange` invokes `setState(() {})`, causing `GraphQLProvider` to rebuild `_InheritedGraphQLProvider` with the updated `client.value` snapshot. When the widget is removed from the tree, `dispose()` calls `widget.client?.removeListener(didValueChange)` to prevent memory leaks.

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L22-L45)

### Context Lookup and updateShouldNotify
Inside `_InheritedGraphQLProvider`, two fields are stored: `final ValueNotifier<GraphQLClient> client` (the notifier itself) and `final GraphQLClient clientValue` (captured at construction as `client.value`). When a descendant calls **`GraphQLProvider.of(context)`**, `_InheritedGraphQLProvider.of(context)` invokes `context.dependOnInheritedWidgetOfExactType<_InheritedGraphQLProvider>()` with an `assert(provider != null)` guard. That call both retrieves the provider and registers the calling element as a dependent. On subsequent provider rebuilds, Flutter invokes **`updateShouldNotify`**, which returns `true` only when `clientValue != oldWidget.clientValue`, ensuring dependent widgets are notified only when the active `GraphQLClient` instance actually changes.

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L48-L68), [graphql_consumer_test.dart](packages/graphql_flutter/test/graphql_consumer_test.dart#L7-L14)

## Retrieving the Client in Descendant Widgets
Once `GraphQLProvider` is mounted above your widgets, there are three primary ways to retrieve the `GraphQLClient` in descendant code: the **`GraphQLConsumer`** widget, the **`useGraphQLClient()`** hook, or a direct call to **`GraphQLProvider.of(context)`**.

Sources: [graphql_consumer.dart](packages/graphql_flutter/lib/src/widgets/graphql_consumer.dart#L7-L22), [hooks/graphql_client.dart](packages/graphql_flutter/lib/src/widgets/hooks/graphql_client.dart#L5-L9)

| Lookup Mechanism | Best Suited For | Return Value | Reactivity Behavior |
|:---|:---|:---|:---|
| `GraphQLConsumer` | `StatelessWidget` trees that need imperative access to `client.query()`, `client.mutate()`, or direct cache writes | `GraphQLClient` via `builder` callback | Rebuilds builder when `clientValue` changes |
| `useGraphQLClient()` | `HookWidget` or `StatefulWidget` using `flutter_hooks` | `GraphQLClient` | Listens to `ValueNotifier` via `useValueListenable` |
| `GraphQLProvider.of(context)` | Utility widgets or state classes needing the `ValueNotifier` directly | `ValueNotifier<GraphQLClient>` | Rebuilds when `dependOnInheritedWidget` detects change |

Sources: [graphql_consumer.dart](packages/graphql_flutter/lib/src/widgets/graphql_consumer.dart#L9-L21), [hooks/graphql_client.dart](packages/graphql_flutter/lib/src/widgets/hooks/graphql_client.dart#L5-L8), [cache_provider.dart](packages/graphql_flutter/lib/src/widgets/cache_provider.dart#L38-L47)

### Using GraphQLConsumer
**`GraphQLConsumer`** is a `StatelessWidget` that takes a `GraphQLConsumerBuilder` callback (`Widget Function(GraphQLClient client)`). Inside its `build` method, it calls `GraphQLProvider.of(context).value` and passes the resolved `GraphQLClient` directly to `builder`. This is ideal when you want to execute a one-off query, trigger a mutation callback, or interact with the normalized cache (`client.cache.readQuery(...)`) without relying on hooks.

Sources: [graphql_consumer.dart](packages/graphql_flutter/lib/src/widgets/graphql_consumer.dart#L7-L22), [README.md](packages/graphql_flutter/README.md#L632-L652)

```dart
GraphQLConsumer(
  builder: (GraphQLClient client) {
    // Use client directly for imperative queries or cache access
    return ElevatedButton(
      onPressed: () async {
        final result = await client.query(
          QueryOptions(document: gql(readRepositories)),
        );
        // handle result
      },
      child: const Text('Run Query'),
    );
  },
)
```

### Using the useGraphQLClient Hook
For `HookWidget` trees (including the built-in `Query`, `Mutation`, and `Subscription` widgets), **`useGraphQLClient()`** retrieves the `ValueNotifier<GraphQLClient>` from `GraphQLProvider.of(context)` and unwraps it reactively using `useValueListenable(...)`. Because `useValueListenable` subscribes directly to the `ValueNotifier`, the hook immediately returns the current `client.value` and automatically triggers a hook rebuild if the notifier's value is replaced.

Sources: [hooks/graphql_client.dart](packages/graphql_flutter/lib/src/widgets/hooks/graphql_client.dart#L1-L9), [query.dart](packages/graphql_flutter/lib/src/widgets/query.dart#L25-L33)

```dart
class MyCustomWidget extends HookWidget {
  @override
  Widget build(BuildContext context) {
    final GraphQLClient client = useGraphQLClient();
    return Text('Connected to ${client.link}');
  }
}
```

## Swapping Clients at Runtime
Because `GraphQLProvider` listens to the `ValueNotifier<GraphQLClient>`, you can swap the active GraphQL client at runtime—for example, when updating authentication headers or switching backend endpoints—simply by assigning a new `GraphQLClient` to `client.value`. Assigning `client.value` triggers `didValueChange` in `_GraphQLProviderState`, which rebuilds `_InheritedGraphQLProvider` with the new `clientValue` and causes `updateShouldNotify` to return `true` for all dependent widgets.

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L22-L68), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L55-L76)

```dart
// Reassigning client.value at runtime (e.g., after user sign-in)
client.value = client.value.copyWith(
  link: AuthLink(
    getToken: () async => 'Bearer $newAccessToken',
  ).concat(httpLink),
);
```

## Testing Your Provider Setup
In widget tests, wrapping the widget under test in **`GraphQLProvider`** is the standard way to supply a `GraphQLClient` backed by mock links or mock HTTP clients. The test suite in `packages/graphql_flutter/test/` demonstrates constructing a `ValueNotifier<GraphQLClient>` in `setUp` and passing it directly to `tester.pumpWidget(GraphQLProvider(...))`.

Sources: [widgets/query_test.dart](packages/graphql_flutter/test/widgets/query_test.dart#L131-L164), [widgets/subscription_test.dart](packages/graphql_flutter/test/widgets/subscription_test.dart#L76-L102)

```dart
testWidgets('renders with provided client', (WidgetTester tester) async {
  final client = ValueNotifier<GraphQLClient>(
    GraphQLClient(
      cache: GraphQLCache(),
      link: HttpLink('https://unused/graphql', httpClient: mockHttpClient),
    ),
  );

  await tester.pumpWidget(GraphQLProvider(
    client: client,
    child: MyPage(),
  ));

  // assertions against mockHttpClient
});
```

Conversely, if a descendant widget that calls `GraphQLProvider.of(context)` (such as `GraphQLConsumer` or `Query`) is pumped without a wrapping `GraphQLProvider`, `_InheritedGraphQLProvider.of(context)` returns `null` and the `assert(provider != null)` statement throws an **`AssertionError`**, as verified in `graphql_consumer_test.dart`.

Sources: [graphql_consumer_test.dart](packages/graphql_flutter/test/graphql_consumer_test.dart#L8-L15), [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L55-L60)

## Troubleshooting Common Provider Issues
Beginner developers integrating `GraphQLProvider` frequently encounter type mismatches, scope mistakes, or assertion failures. The table below catalogs common symptoms and their exact resolutions based on the library implementation.

| Symptom / Error | Root Cause | Solution |
|:---|:---|:---|
| `type 'GraphQLClient' is not a subtype of type 'ValueNotifier<GraphQLClient>'` | Passing a raw `GraphQLClient(...)` to `GraphQLProvider(client: ...)` | Wrap the client in `ValueNotifier<GraphQLClient>(...)` |
| `AssertionError` thrown by `_InheritedGraphQLProvider` | A widget calling `GraphQLProvider.of(context)` is not a descendant of `GraphQLProvider` (or `GraphQLProvider` is placed inside the route being accessed) | Place `GraphQLProvider` above `MaterialApp` or the widget subtree that consumes it |
| Dependent widgets do not update when client changes | Mutating internal fields on `GraphQLClient` in-place without calling `client.value = ...` or `client.notifyListeners()` | Create an updated client and assign it to `client.value` so `didValueChange` fires |
| Listeners not cleaned up / state leak warnings | Removing `GraphQLProvider` while `ValueNotifier` is still active outside the tree | Let `_GraphQLProviderState.dispose()` run naturally by unmounting `GraphQLProvider` via the widget tree |

Sources: [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L6-L16), [graphql_provider.dart](packages/graphql_flutter/lib/src/widgets/graphql_provider.dart#L55-L60), [graphql_consumer_test.dart](packages/graphql_flutter/test/graphql_consumer_test.dart#L9-L13)

## Where to Go Next
Now that you understand how **`GraphQLProvider`** and **`_InheritedGraphQLProvider`** distribute the **`GraphQLClient`** across your Flutter widget tree, continue your progression through the **Get Started** section:

1. **[Query, Mutation, and Subscription Widgets at a Glance](6-query-mutation-and-subscription-widgets-at-a-glance)** — See how `Query`, `Mutation`, and `Subscription` widgets automatically retrieve your client via `useGraphQLClient()` to execute GraphQL operations.
2. **[Monorepo Layout and Melos Tooling](3-monorepo-layout-and-melos-tooling)** — Review how `graphql_flutter` and `graphql_plus` are structured and built together in the monorepo.
3. **[Running the Star Wars Example App](4-running-the-star-wars-example-app)** — Observe `ClientProvider` and `GraphQLProvider` in action across a complete multi-tab Flutter application.

When you are ready to explore the internal mechanics of the Flutter layer, move to **[Hooks API: useQuery, useMutation, and useSubscription](23-hooks-api-usequery-usemutation-and-usesubscription)** and **[CacheProvider and Hive Initialization](24-cacheprovider-and-hive-initialization)** under **Deep Dive**.