Authentication in a GraphQL client is rarely a single concern bolted onto one request — it is a cross-cutting requirement that must apply uniformly to every query, mutation, and subscription flowing through the link chain. `graphql_plus` solves this with **`AuthLink`**, a compact link that injects an authentication header into the request context before the request reaches the transport. This page dissects how `AuthLink` works, how the injected header travels through the request `Context`, how it is ultimately merged into the outgoing HTTP headers, and how to extend the pattern when your auth needs are more sophisticated than a simple synchronous token lookup. We focus exclusively on the header-injection mechanism; the broader link composition model lives in [The Link System and gql_links Composition](18-the-link-system-and-gql_links-composition), and the transport that consumes these headers is detailed in [Cancellable HTTP Link and GraphQL Uploads](21-cancellable-http-link-and-graphql-uploads).

Sources: [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L12-L28)

## The Role of AuthLink in the Execution Chain
`AuthLink` is a specialized `Link` — the same abstraction used for every stage of request processing. Its single responsibility is to invoke a user-supplied token callback and write the result into the request's `Context` under an `HttpLinkHeaders` entry. It does not perform I/O, does not touch the network, and does not parse responses; it simply transforms the outgoing `Request` and forwards it downstream. This narrow focus is what makes it composable: you place it first in your link chain, and every subsequent link (deduplication, error handling, the HTTP transport) receives a request that already carries the authentication header. Because it extends a private `_AsyncReqTransformLink` base rather than the synchronous `TransformLink` from `gql`, it can `await` an asynchronous token source — essential when tokens are fetched from secure storage or refreshed on demand.

Sources: [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L18-L64)

```mermaid
flowchart LR
    A[QueryOptions.asRequest] --> B[AuthLink]
    B -->|getToken awaited| C[Context += HttpLinkHeaders]
    C --> D[Downstream Links]
    D --> E[CancellableHttpLink]
    E -->|merge headers| F[HTTP Request]
```

## Configuration Surface
`AuthLink` exposes exactly two constructor parameters, keeping its API deliberately minimal. The `getToken` callback is the injection point for your credential logic, and `headerKey` determines which HTTP header the token populates. The callback returns a `FutureOr<String?>`, meaning it may be synchronous or asynchronous, and — critically — it may return `null`, in which case no header is added at all. This null-tolerance is what allows the same client to serve both authenticated and anonymous requests without conditional link wiring.

| Parameter | Type | Default | Purpose |
| --- | --- | --- | --- |
| `getToken` | `FutureOr<String?> Function()` | required | Supplies the header value; must include any prefix such as `'Bearer '` |
| `headerKey` | `String` | `'Authorization'` | The HTTP header name the token is written to |

Sources: [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L19-L28)

A crucial contract is embedded in the `getToken` documentation: the callback **must include any prefix** (for example `'Bearer $token'`). `AuthLink` performs no formatting — it writes the returned string verbatim into the header. This keeps the link agnostic to your auth scheme, whether it is `Bearer`, `Basic`, an API key, or a custom scheme.

Sources: [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L24-L25)

## The Injection Mechanism: Context and HttpLinkHeaders
The heart of `AuthLink` is the static `transform` function, which returns a `_RequestTransformer` closure. When invoked, it awaits `getToken()`, then calls `request.updateContextEntry<HttpLinkHeaders>` to merge the token into the request's context. The merge is non-destructive: it spreads any pre-existing `headers` map and conditionally adds the `headerKey: token` pair only when the token is non-null. This means headers already present in the context (for instance, per-operation headers set via `QueryOptions.context`) are preserved, and the auth header is layered on top.

Sources: [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L30-L44)

The `HttpLinkHeaders` type and the `Context` it lives in come from the re-exported `gql` ecosystem, surfaced through `gql_links.dart`. Because the header lives in the request `Context` rather than being passed as a direct argument, it can be set by any link upstream of the transport and read by any link downstream — a clean decoupling that mirrors Apollo's context-based design.

Sources: [gql_links.dart](packages/graphql_plus/lib/src/links/gql_links.dart#L1-L6)

## Header Merge Order and Precedence
The injected context headers are ultimately consumed by `CancellableHttpLink` (and the standard `HttpLink` it mirrors) when it builds the physical HTTP request. The transport reads the `HttpLinkHeaders` entry via `_getHttpLinkHeaders` and merges it into the final header map with a well-defined precedence. The base headers (`Content-Type`, `Accept`) are laid down first, followed by the link's `defaultHeaders`, and finally the context headers — meaning **context-injected auth headers override any conflicting `defaultHeaders`**. This ordering guarantees that a token supplied by `AuthLink` always wins over a static default of the same name.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L235-L241)

| Layer | Source | Wins ties? |
| --- | --- | --- |
| 1 | `Content-Type`, `Accept` (hardcoded) | lowest |
| 2 | `defaultHeaders` (link constructor) | middle |
| 3 | `HttpLinkHeaders` from context (`AuthLink`) | highest |

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L380-L392)

## Wiring AuthLink into the Client
There is no special constructor argument for authentication on `GraphQLClient`; instead you compose `AuthLink` with your transport link using `Link.from` (or the `Link` concatenation helpers) and pass the resulting chain as the client's `link`. The canonical pattern places `AuthLink` first so the token is resolved before the request reaches `CancellableHttpLink`. Because the client stores and forwards the composed `link` unchanged to the `QueryManager`, every operation — including polling and `fetchMore` pagination — automatically inherits the injected header.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L22-L48)

```dart
final link = Link.from([
  AuthLink(getToken: () => 'Bearer $myToken'),
  CancellableHttpLink('https://api.example.com/graphql'),
]);

final client = GraphQLClient(link: link, cache: GraphQLCache());
```

## Per-Operation Headers vs. Global Auth
`AuthLink` handles the *global, dynamic* credential, but individual operations may still need their own headers. Those are supplied through `QueryOptions.context` as an `HttpLinkHeaders` entry, which flows into the `Request` via `BaseOptions.asRequest`. Since both the per-operation context headers and the `AuthLink`-injected header share the same `HttpLinkHeaders` slot, the ordering of link execution determines the final value — a subtlety worth understanding when a per-operation header shares a key with the auth header. The test suite confirms that `HttpLinkHeaders` placed on options survive intact through `asRequest`.

Sources: [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L60-L83), [query_options_test.dart](packages/graphql_plus/test/query_options_test.dart#L54-L71)

## Extending Beyond the Built-in Link
The `AuthLink` documentation explicitly notes that if you need **lazy or exception-based authentication** — for example, refreshing an expired token only after a `401` response — you should implement your own link, using the upstream `gql` reference auth link as a starting point. The built-in link is intentionally a simple, eager, header-based injector; it does not inspect responses or retry. Building a custom link means subclassing `Link` and either transforming the request (like `AuthLink` does) or intercepting the response stream to detect auth failures and re-issue the request with a fresh token.

Sources: [auth_link.dart](packages/graphql_plus/lib/src/links/auth_link.dart#L12-L17)

| Scenario | Approach |
| --- | --- |
| Static or eagerly-fetched token | Built-in `AuthLink` |
| Token from async/secure storage | Built-in `AuthLink` with async `getToken` |
| Refresh-on-401 / retry | Custom `Link` subclass inspecting the response stream |
| Per-operation header override | `QueryOptions.context` with `HttpLinkHeaders` |

## Troubleshooting Guide

| Symptom | Likely Cause | Resolution |
| --- | --- | --- |
| Server sees no auth header | `getToken` returned `null` | Ensure the callback returns a non-null string when a token exists |
| Header value malformed (e.g., missing `Bearer`) | Prefix not included in `getToken` | Return `'Bearer $token'`, since `AuthLink` adds no prefix |
| Auth header not overriding a default | Link order wrong | Place `AuthLink` before the transport link so context headers win |
| Per-operation header ignored | Wrong context key | Use `HttpLinkHeaders` in `QueryOptions.context` |

## Where to Go Next
Having seen how `AuthLink` injects headers into the request context and how the transport merges them, continue to [WebSocketLink and Subscription Transport](20-websocketlink-and-subscription-transport) to understand how auth headers translate to the subscription transport, or return to [The Link System and gql_links Composition](18-the-link-system-and-gql_links-composition) for the full composition model. For the mechanics of the transport that consumes these headers — including GET-for-queries and multipart uploads — see [Cancellable HTTP Link and GraphQL Uploads](21-cancellable-http-link-and-graphql-uploads).