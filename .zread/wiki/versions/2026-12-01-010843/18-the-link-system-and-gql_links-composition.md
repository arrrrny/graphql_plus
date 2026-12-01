Every network operation in `graphql_plus` flows through a single abstraction: the **Link**. Rather than hard-wiring HTTP, WebSocket, or authentication logic into the client, the library adopts the [`gql_link`](https://github.com/gql-dart/gql/tree/master/links/gql_link) middleware model, where each concern is a composable unit that receives a `Request`, optionally transforms it, and forwards it down a chain until a terminal link resolves it into a `Response`. This page explains how the link layer is structured, which links `graphql_plus` re-exports versus defines itself, and how those links are composed to build a complete transport pipeline. The goal is to give you the mental model needed to assemble your own link chain confidently, while the dedicated pages that follow zoom into each concrete link.

Sources: [gql_links.dart](packages/graphql_plus/lib/src/links/gql_links.dart#L1-L7), [links.dart](packages/graphql_plus/lib/src/links/links.dart#L1-L5)

## The Link Contract and the Request/Response Pipeline

At the foundation sits the `Link` abstract class, re-exported directly from `gql_link`. A link implements a single method, `Stream<Response> request(Request request, [NextLink? forward])`, where `forward` is the continuation to the next link in the chain. This signature is what makes links composable: a link can inspect or mutate the incoming `Request`, then `yield*` the stream produced by `forward(request)`, or it can act as a terminal node that produces a `Response` without forwarding at all. Because the return type is a `Stream`, a single request can yield zero, one, or many responses over time — the mechanism that makes subscriptions and rebroadcasts possible. The `GraphQLClient` stores exactly one composed `Link` and hands it, unchanged, to the `QueryManager`, which invokes `link.request(request)` as the sole network entrypoint for queries, mutations, and subscriptions alike.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L9-L48), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L280-L289)

The following diagram illustrates how a request travels through a composed chain. Each middleware link transforms and forwards, until a terminal link (HTTP or WebSocket) resolves the request into a response stream that flows back up to the `QueryManager`.

```mermaid
flowchart LR
    QM[QueryManager] -->|request| L1[AuthLink]
    L1 -->|forward transformed req| L2[DedupeLink]
    L2 -->|forward| L3[ErrorLink]
    L3 -->|forward| SPLIT{Link.split}
    SPLIT -->|subscription| WS[WebSocketLink terminal]
    SPLIT -->|query / mutation| HTTP[CancellableHttpLink terminal]
    WS -->|Stream of Response| QM
    HTTP -->|Stream of Response| QM
```

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L121-L123), [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L55-L63)

## What graphql_plus Re-exports vs. Defines

The library deliberately leans on the mature `gql` ecosystem for most links, re-exporting them through a barrel file so that consumers only need to import `graphql_plus`. The `gql_links.dart` file surfaces the core `Link` type from `gql_link`, the terminal `HttpLink` from `gql_http_link`, plus the `ErrorLink` and `DedupeLink` middleware. Alongside these, it re-exports the library's own `CancellableHttpLink`, hiding the upstream `HttpResponseDecoder` symbol to avoid a naming collision with the fork's own decoder typedef. The table below summarizes the composition of the link surface.

| Link | Origin | Role | Terminal? |
|------|--------|------|-----------|
| `Link` / `NextLink` | `gql_link` | Base abstraction and continuation type | N/A |
| `HttpLink` | `gql_http_link` | Standard HTTP transport | Yes |
| `ErrorLink` | `gql_error_link` | Error interception / recovery middleware | No |
| `DedupeLink` | `gql_dedupe_link` | In-flight request deduplication | No |
| `CancellableHttpLink` | `graphql_plus` (fork) | HTTP transport with cancellation | Yes |
| `AuthLink` | `graphql_plus` | Async header injection middleware | No |
| `WebSocketLink` | `graphql_plus` | Subscription / WS transport | Yes |

Sources: [gql_links.dart](packages/graphql_plus/lib/src/links/gql_links.dart#L1-L7), [links.dart](packages/graphql_plus/lib/src/links/links.dart#L1-L5), [pubspec.yaml](packages/graphql_plus/pubspec.yaml#L10-L16)

The top-level `links.dart` barrel composes `gql_links.dart` with the two library-authored links, `AuthLink` and `WebSocketLink`. This barrel is then re-exported by the package's main entrypoint, meaning a single `import 'package:graphql_plus/graphql_plus.dart'` gives you the entire link vocabulary. The maintainers note that much of the HTTP link code originally came from `graphql/client.dart`, and that a long-term goal is to break more client features into links and link compositions — a direction that reinforces the centrality of this layer.

Sources: [links.dart](packages/graphql_plus/lib/src/links/links.dart#L1-L5), [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L10-L10), [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L98-L106)

## Composing Links: split, concat, and route

Composition is where the model pays off. The `gql_link` API provides combinator constructors — `Link.split`, `Link.concat`, `Link.route`, and `Link.from` — that build a single `Link` out of several. The most common pattern, shown in the Star Wars example, uses `Link.split` to route subscription operations to a `WebSocketLink` while sending everything else to an HTTP link. The predicate `request.isSubscription` inspects the operation type, and the two branch links are supplied as arguments; the resulting composite is a plain `Link` that the client treats like any other. Because `AuthLink` and `DedupeLink` are middleware (they always forward), they are typically placed *before* the split so that authentication and deduplication apply uniformly across both transports.

Sources: [graphql_provider.dart](examples/starwars/lib/utils/graphql_provider.dart#L15-L34)

```dart
// A representative composite chain (illustrative composition of the
// re-exported and library-authored links).
Link buildLink(String httpUri, String wsUri) {
  final httpLink = HttpLink(httpUri);
  final wsLink = WebSocketLink(wsUri);

  // Route subscriptions to the socket, everything else to HTTP.
  final transport = Link.split(
    (request) => request.isSubscription,
    wsLink,
    httpLink,
  );

  // Middleware wraps the transport so it applies to both branches.
  return Link.concat([
    AuthLink(getToken: () => 'Bearer $token'),
    DedupeLink(),
    transport,
  ]);
}
```

The ordering matters and follows a clear rule: **middleware first, terminal last**. A link that transforms the request (like `AuthLink`) must precede the terminal link so its mutations are visible when the request is serialized. A link that needs to observe the final response (like `ErrorLink`) can be placed to wrap the terminal. Because each combinator returns another `Link`, chains nest arbitrarily, giving you a declarative transport pipeline assembled entirely from small, single-purpose units.

Sources: [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L18-L45), [gql_links.dart](packages/graphql_plus/lib/src/links/gql_links.dart#L1-L7)

## Middleware Links Authored by graphql_plus

Two links are defined in-tree because the upstream `gql` set did not cover the need. `AuthLink` is an asynchronous request-transforming middleware: it extends a private `_AsyncReqTransformLink` base that awaits a `getToken()` callback and writes the result into the request context as an `HttpLinkHeaders` entry under a configurable `headerKey` (defaulting to `Authorization`). Because the base's `request` method awaits the transformer before calling `forward!(req)`, the token can be fetched lazily and asynchronously on every request without blocking chain construction. This is the idiomatic place to inject bearer tokens, and it is intentionally minimal — the documentation points users needing lazy or exception-driven auth toward the upstream reference implementation.

Sources: [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L12-L64)

`CancellableHttpLink` is a fork of the upstream `HttpLink` that adds true network-level cancellation. It mirrors upstream header handling, GET-for-queries encoding, multipart upload mapping, and response parsing, but constructs `http.AbortableRequest` (or `AbortableMultipartRequest`) instances wired to an `abortTrigger` future derived from a `CancellationToken` in the request context. When the token fires, the underlying connection is aborted and the link surfaces a `CancelledException`. The class docstring explicitly frames it as a temporary fork to be removed once `abortTrigger` support lands upstream, and instructs maintainers to keep it in sync with `gql_http_link.HttpLink`. The header-merge order — defaults, then `Content-Type`/`Accept`, then context headers — is preserved precisely so the fork is a drop-in replacement.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L20-L122), [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L224-L303)

The third in-tree link, `WebSocketLink`, is a terminal transport supporting subscriptions, queries, and mutations over a socket. It lazily establishes the connection on the first handled `Request`, delegating to a `SocketClient` and yielding its `subscribe` stream. Its full protocol and message-handling detail is covered separately in [WebSocketLink and Subscription Transport](20-websocketlink-and-subscription-transport).

Sources: [websocket_link.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_link.dart#L9-L56)

## How the QueryManager Consumes the Chain

The composition ultimately serves one consumer. The `QueryManager` holds the composed `Link` and, for network resolution, calls `link.request(request)` to obtain a `Stream<Response>`. It then applies an optional request timeout, listens for the first response or error via a `Completer`, and maps each `Response` into a `QueryResult` while writing to and rereading from the cache. Errors raised anywhere in the chain — including a `CancelledException` from `CancellableHttpLink` or a `linkException` from a terminal — are caught and wrapped into an `OperationException`, so the manager itself never throws. This is why the link layer can be swapped or extended without touching the execution engine: the manager depends only on the `Link` contract, not on any concrete transport.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L38-L60), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L279-L382)

## Where to Go Next

Having established the link model and composition rules, the natural progression is to examine each concrete link in depth. Continue with [AuthLink and Header Injection](19-authlink-and-header-injection) for the token-injection middleware, then [WebSocketLink and Subscription Transport](20-websocketlink-and-subscription-transport) for the socket protocol, and finally [Cancellable HTTP Link and GraphQL Uploads](21-cancellable-http-link-and-graphql-uploads) for the cancellable HTTP fork and multipart uploads. To understand how the `Request` objects that links consume are constructed, see [Options and QueryResult Data Model](11-options-and-queryresult-data-model); for how link-raised errors become user-facing exceptions, see [Exception Model and OperationException Wrapping](22-exception-model-and-operationexception-wrapping).