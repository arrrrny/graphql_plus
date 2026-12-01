Testing in this monorepo rests on a single architectural insight: a GraphQL client is only as trustworthy as its ability to simulate the network. Because the client's entire value proposition is mediating between application code and an unpredictable remote, the test suite is built to **replace the network with deterministic, controllable fakes** at every layer — from a mocked `Link` in pure-Dart unit tests, to a real WebSocket echo server, to a delayed `HttpServer` for cancellation. This page documents how those fakes are constructed, how the two packages (`graphql_plus` and `graphql_flutter`) organize their tests, and how coverage is measured and enforced in CI. It is scoped to the *testing apparatus itself*; the production behaviors being verified are covered in the Deep Dive pages, and the CI workflow topology is detailed in [Contributing Guide and CI Build Workflow](26-contributing-guide-and-ci-build-workflow).

## The Testing Philosophy: Substitute the Boundary

The foundational principle is stated plainly in the maintainers' guide: **all features or bug fixes must be tested by one or more specs (unit-tests)**. Rather than standing up a full GraphQL backend, the suite substitutes the client's *outward boundary* — the `Link` — with test doubles. This keeps tests fast, hermetic, and free of external dependencies while still exercising the real cache, query manager, and observable query machinery that sit *above* the link. The result is a layered strategy where each layer isolates a different concern: pure logic is tested with no I/O, protocol behavior is tested against a loopback socket, and widget integration is tested with Flutter's `WidgetTester`.

Sources: [MAINTAINERS.md](docs/dev/MAINTAINERS.md#L19-L25), [CONTRIBUTING.md](CONTRIBUTING.md#L84-L85)

The following diagram maps the testing layers to the runtime layers they exercise. Each test tier targets a progressively "lower" boundary of the client stack, so that a failure localizes quickly to a specific concern.

```mermaid
graph TD
    A["Widget Tests<br/>graphql_flutter/test/widgets"] -->|renders widgets with| B["GraphQLClient + Cache"]
    C["Client Unit Tests<br/>graphql_plus/test/*_test.dart"] -->|drives directly| B
    C -->|mocks the boundary via| D["MockLink (mockito)"]
    E["WebSocket Tests<br/>websocket_test.dart"] -->|real socket to| F["ws_echo_server.dart<br/>loopback WS server"]
    G["Cancellable HTTP Tests<br/>cancellable_http_link_test.dart"] -->|real socket to| H["dart:io HttpServer<br/>delayed response"]
    B --> D
    B -.->|in socket tests| F
    B -.->|in http tests| H
```

Sources: [helpers.dart](packages/graphql_plus/test/helpers.dart#L7-L16), [ws_echo_server.dart](packages/graphql_plus/test/mock_server/ws_echo_server.dart#L12-L17), [cancellable_http_link_test.dart](packages/graphql_plus/test/cancellable_http_link_test.dart#L11-L34)

## Test Tooling and Dependencies

Both packages rely on a small, standard toolchain. The pure-Dart package `graphql_plus` uses `test`, `mockito`, and `coverage`, while the Flutter package `graphql_flutter` swaps `coverage` for the SDK-provided `flutter_test` and adds `http` and `mockito` for widget-level fakes. The table below summarizes the roles.

| Package | Test runner | Mocking | Coverage | Notable extras |
| --- | --- | --- | --- | --- |
| `graphql_plus` | `test: ^1.16.0` | `mockito: ^5.0.0` | `coverage: ^1.0.3` | `async`, `http_parser` |
| `graphql_flutter` | `flutter_test` (SDK) | `mockito: ^5.0.0` | `flutter test --coverage` | `http: ^1.0.0` |

Sources: [pubspec.yaml](packages/graphql_plus/pubspec.yaml#L26-L32), [pubspec.yaml](packages/graphql_flutter/pubspec.yaml#L23-L29)

A `dart_test.yaml` file configures the test runner for the core package. It declares an `integration` tag (used to separate long-running tests) and defines a custom `chromium` platform with `--no-sandbox`, enabling browser-based test execution on Linux CI.

Sources: [dart_test.yaml](packages/graphql_plus/dart_test.yaml#L1-L12)

## Test Suite Anatomy

The `graphql_plus` test directory is organized by the subsystem under test rather than by file type, which keeps related specs discoverable. The cache has its own subdirectory, and mock infrastructure lives under `mock_server/`. The Flutter package mirrors its widget structure under `widgets/`.

```
packages/graphql_plus/test/
├── helpers.dart                 # MockLink, TestCache, overridePrint
├── test_helpers.dart            # unit tests for deeplyMergeLeft
├── coverage.dart                # aggregate entrypoint for coverage runs
├── graphql_client_test.dart     # end-to-end client behavior (1552 lines)
├── fetch_policy_test.dart       # FetchPolicy matrix
├── cancellation_test.dart       # CancellationToken behavior
├── cancellable_http_link_test.dart
├── observable_query_test.dart
├── query_manager_test.dart
├── query_options_test.dart
├── query_result_test.dart
├── anonymous_operations_test.dart
├── websocket_test.dart          # SocketClient + echo server (996 lines)
├── cache/
│   ├── cache_data.dart          # shared fixtures
│   ├── graphql_cache_test.dart
│   └── store_test.dart
└── mock_server/
    └── ws_echo_server.dart      # loopback WebSocket server

packages/graphql_flutter/test/
├── graphql_consumer_test.dart
└── widgets/
    ├── query_test.dart
    └── subscription_test.dart
```

Sources: [helpers.dart](packages/graphql_plus/test/helpers.dart#L1-L35), [graphql_consumer_test.dart](packages/graphql_flutter/test/graphql_consumer_test.dart#L1-L18)

## The MockLink Pattern

The single most important test utility is `MockLink`, a Mockito mock of the `Link` abstract class. Its `request` method is overridden with `noSuchMethod` to return an empty `Stream<Response>` by default, which individual tests then re-stub with `when(link.request(any)).thenAnswer(...)`. This lets a test feed a scripted sequence of `Response` objects into the client and assert on the resulting `QueryResult`, all without any network. The same `helpers.dart` file also provides `getTestCache()`, which returns a `TestCache` configured to **reject** partial data — a deliberate choice that makes cache tests fail loudly on incomplete writes rather than silently returning partial results.

Sources: [helpers.dart](packages/graphql_plus/test/helpers.dart#L7-L34)

The `overridePrint` helper is a subtle but essential utility built on Dart's `Zone` API. It forks the current zone with a custom `print` handler that captures log output into a list, allowing tests to suppress or inspect debug logging — critical for the WebSocket tests, which would otherwise flood output during rapid reconnect cycles.

Sources: [helpers.dart](packages/graphql_plus/test/helpers.dart#L20-L26)

A representative client test wires the mock into a real `GraphQLClient`, stubs a streamed response with an HTTP context, and drives a query. This is the canonical shape reused across `graphql_client_test.dart`, `fetch_policy_test.dart`, and `observable_query_test.dart`.

```dart
link = MockLink();
client = GraphQLClient(cache: getTestCache(), link: link);

when(link.request(any)).thenAnswer(
  (_) => Stream.fromIterable([
    Response(
      data: repoData,
      context: Context().withEntry(
        HttpLinkResponseContext(statusCode: 200, headers: {'foo': 'bar'}),
      ),
    ),
  ]),
);
```

Sources: [graphql_client_test.dart](packages/graphql_plus/test/graphql_client_test.dart#L88-L120), [fetch_policy_test.dart](packages/graphql_plus/test/fetch_policy_test.dart#L53-L60)

## Mock Servers: Real Sockets for Protocol Fidelity

Some behaviors cannot be faithfully tested against a mocked link — reconnection, subprotocol negotiation, and connection teardown require an actual socket. For these, the suite spins up **loopback servers** bound to `127.0.0.1`, giving real transport semantics without external services.

The WebSocket mock is an echo server built on `dart:io`'s `HttpServer` transformed via `WebSocketTransformer`. It understands the `graphql-transport-ws` subprotocol handshake (responding to `connection_init` with `connection_ack`) and, crucially, recognizes two **sentinel commands** — `___force_disconnect___` and `___force_auth_disconnect___` — that trigger a normal closure or a `4001 Unauthorized` closure respectively. Tests inject these sentinels into the socket sink to deterministically exercise reconnection and auth-failure paths.

Sources: [ws_echo_server.dart](packages/graphql_plus/test/mock_server/ws_echo_server.dart#L8-L39)

The table below maps each sentinel to the behavior it verifies in `websocket_test.dart`.

| Sentinel command | Server action | Verified behavior |
| --- | --- | --- |
| `___force_disconnect___` | `close(normalClosure)` | Auto-reconnect after clean drop |
| `___force_auth_disconnect___` | `close(4001, 'Unauthorized')` | Auth-failure handling / no-reconnect |

Sources: [ws_echo_server.dart](packages/graphql_plus/test/mock_server/ws_echo_server.dart#L22-L25), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L375-L375), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L969-L969)

The `websocket_test.dart` `main` is `async`: it awaits `runWebSocketServer()` once, then shares the resulting `ws://` URL across all groups. A `getTestClient` factory builds a `SocketClient` with a fixed `randomBytesForUuid`, making generated operation IDs deterministic and therefore assertable against exact serialized frames.

Sources: [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L15-L42)

For HTTP cancellation, `cancellable_http_link_test.dart` binds a `dart:io` `HttpServer` on an ephemeral port (`0`) that **delays its response by two seconds**. The test cancels the operation after 100 ms and asserts the client surfaces a cancellation rather than the eventual data — proving the abort actually tears down the underlying connection. The server is force-closed in `tearDown`.

Sources: [cancellable_http_link_test.dart](packages/graphql_plus/test/cancellable_http_link_test.dart#L16-L56)

## Flutter Widget Testing

The Flutter package tests widgets with `testWidgets` and `WidgetTester`, but must first neutralize platform plugins. Both `query_test.dart` and `subscription_test.dart` define a `MockHttpClient` (returning a `500` streamed response) and a `mockApplicationDocumentsDirectory()` helper that overrides the `path_provider` `MethodChannel` — including the macOS channel — to point at a temporary directory. This lets Hive-backed cache initialization run in the test environment without touching real device storage. The `graphql_consumer_test.dart` spec verifies the `GraphQLConsumer` throws an `AssertionError` when no `GraphQLProvider` is present, confirming the inherited-widget contract.

Sources: [query_test.dart](packages/graphql_flutter/test/widgets/query_test.dart#L12-L51), [subscription_test.dart](packages/graphql_flutter/test/widgets/subscription_test.dart#L11-L51), [graphql_consumer_test.dart](packages/graphql_flutter/test/graphql_consumer_test.dart#L7-L15)

## Coverage: Collection, Formatting, and Aggregation

Coverage is collected per-package through Melos scripts. The core package runs `dart run test --coverage=coverage` and then pipes the raw output through `coverage:format_coverage` to produce an LCOV file, using the package config to resolve sources and restricting reporting to `lib`. The Flutter package simply uses `flutter test --coverage`. Both scripts set `MELOS_TEST: true` in the environment.

Sources: [melos.yaml](melos.yaml#L52-L60), [melos.yaml](melos.yaml#L42-L50)

The `Makefile` exposes these as `ci_coverage_client` and `ci_coverage_flutter` targets, which delegate to the corresponding Melos scripts. The plain test targets (`ci_check_client`, `ci_check_flutter`) run the suites without coverage for faster feedback.

Sources: [Makefile](Makefile#L25-L41)

The coverage pipeline flows from local `make` targets, through Melos, into per-package LCOV artifacts, and finally up to Codecov where the two packages are tracked as separate flags.

```mermaid
graph LR
    A["make ci_coverage_client"] --> B["melos: client_test_coverage"]
    A2["make ci_coverage_flutter"] --> B2["melos: flutter_test_coverage"]
    B --> C["dart test --coverage<br/>+ format_coverage → coverage.lcov"]
    B2 --> D["flutter test --coverage"]
    C --> E["Codecov upload<br/>flag: graphql"]
    D --> F["Codecov upload<br/>flag: graphql_flutter"]
```

Sources: [Makefile](Makefile#L37-L41), [codcoverage.yml](.github/workflows/codcoverage.yml#L20-L33)

A dedicated `coverage.dart` entrypoint exists because the `test_coverage` package that once generated it is unmaintained. It imports each spec with an alias and invokes their `main()` functions in sequence, producing a single aggregated coverage run. Note that not every spec is registered here — the WebSocket and HTTP-server specs are intentionally excluded from this aggregate, consistent with the `integration` tag concept.

Sources: [coverage.dart](packages/graphql_plus/test/coverage.dart#L1-L20)

## Coverage Enforcement and CI Reporting

Coverage is uploaded to Codecov by the `codcoverage.yml` workflow, which runs on every push and pull request to `main`. It installs dependencies via `make dep`, runs the Dart coverage target and uploads with the `graphql` flag, then runs the Flutter coverage target and uploads with the `graphql_flutter` flag — keeping the two packages' metrics distinct.

Sources: [codcoverage.yml](.github/workflows/codcoverage.yml#L1-L33)

The `.codecov.yml` configuration defines the pass/fail policy: a project may drop by up to **1%** before the status check fails, patch coverage is disabled, and comments are only posted when coverage changes. Generated files (`*.g.dart`) and example code are excluded from the score.

Sources: [.codecov.yml](.codecov.yml#L1-L15)

The table below contrasts the three GitHub workflows that gate a change, clarifying which one owns testing versus coverage versus formatting.

| Workflow | Trigger | Responsibility |
| --- | --- | --- |
| `test.yml` | push / PR to `main` | Run both test suites (no coverage) |
| `codcoverage.yml` | push / PR to `main` | Run coverage + upload to Codecov |
| `build.yml` | push / PR to `main` | Formatting & analyzer checks |

Sources: [test.yml](.github/workflows/test.yml#L1-L22), [codcoverage.yml](.github/workflows/codcoverage.yml#L1-L33), [build.yml](.github/workflows/build.yml#L1-L27)

## Running Tests Locally

Local execution mirrors CI through the same `make` targets. Install dependencies once with `make dep` (which activates Melos and bootstraps the workspace), then run `make check` for the full analyze-and-test pass, or the narrower `make client` / `make flutter` targets per package. Coverage is opt-in via `make ci_coverage_client` and `make ci_coverage_flutter`.

Sources: [Makefile](Makefile#L5-L45)

## Where to Go Next

Having established how the suite is structured and measured, the natural next step is to understand the automation that runs it: [Contributing Guide and CI Build Workflow](26-contributing-guide-and-ci-build-workflow) details the release and build pipelines. To see the production code these tests protect, return to the core execution engine with [QueryManager: The Central Execution Entrypoint](8-querymanager-the-central-execution-entrypoint) and [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design), or explore the transport layer in [WebSocketLink and Subscription Transport](20-websocketlink-and-subscription-transport) and [Cancellable HTTP Link and GraphQL Uploads](21-cancellable-http-link-and-graphql-uploads).