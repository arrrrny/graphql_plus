The `CancellableHttpLink` is the network workhorse of `graphql_plus`: it translates GraphQL operations into HTTP requests, encodes file uploads with the **GraphQL multipart request specification**, and — uniquely among Dart GraphQL HTTP links — supports **true network-level cancellation** of in-flight requests. This page dissects how the link is constructed, how a `CancellationToken` propagates from the client down to the socket and back up as a `CancelledException`, and how multipart uploads are assembled. It is scoped strictly to the HTTP transport layer; for the surrounding link composition see [The Link System and gql_links Composition](18-the-link-system-and-gql_links-composition), and for the exception hierarchy see [Exception Model and OperationException Wrapping](22-exception-model-and-operationexception-wrapping).

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L20-L64)

## Why a Fork of HttpLink Exists
Upstream `gql_http_link.HttpLink` has no mechanism to abort an in-flight request; once bytes are on the wire, the request runs to completion. `graphql_plus` addresses this with a deliberate fork that mirrors upstream behavior — header handling, GET-for-queries encoding, multipart mapping, and response parsing — while threading an `abortTrigger` into every outgoing request. The class documents this intent explicitly, noting it should be retired once `abortTrigger` support lands upstream. The link relies on `http.AbortableRequest` and `http.AbortableMultipartRequest` from the `http` package (pinned at `^1.6.0`), which complete an internal trigger future to tear down the underlying connection on any platform. Because the fork tracks upstream so closely, any behavioral fix in `gql_http_link.HttpLink` must be mirrored here.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L53-L65), [pubspec.yaml](packages/graphql_plus/pubspec.yaml#L19-L19)

The following diagram shows the link's position: the client hands a `Request` to the link chain, `CancellableHttpLink` performs the actual HTTP exchange (optionally abortable), and the parsed `Response` travels back up to the `QueryManager`.

```mermaid
flowchart LR
    Client[GraphQLClient] --> QM[QueryManager]
    QM -->|link.request| Chain[Link Chain]
    Chain --> CH[CancellableHttpLink]
    CH -->|AbortableRequest| Net[(HTTP Server)]
    Net -->|Response| CH
    CH -->|Parsed Response| QM
    Token[CancellationToken] -.abortTrigger.-> CH
```

## Construction and Configuration
`CancellableHttpLink` extends `Link` and is constructed with a required endpoint URI plus a set of optional parameters that mirror the upstream `HttpLink` surface. The constructor eagerly creates a single reusable `http.Client`, which is closed when the link is disposed — this enables connection reuse across requests. All configuration is captured in the table below.

| Parameter | Type | Default | Purpose |
|---|---|---|---|
| `uri` (positional) | `String` | — | GraphQL endpoint, parsed into a `Uri`. |
| `defaultHeaders` | `Map<String, String>` | `{}` | Headers merged into every request. |
| `useGETForQueries` | `bool` | `false` | Send queries via HTTP GET (never mutations or uploads). |
| `serializer` | `RequestSerializer` | `const RequestSerializer()` | GraphQL request → HTTP body. |
| `parser` | `ResponseParser` | `const ResponseParser()` | HTTP body → GraphQL response. |
| `httpResponseDecoder` | `HttpResponseDecoder` | UTF-8 + JSON decode | Bytes → `Map<String, dynamic>`. |
| `followRedirects` | `bool` | `false` | Whether to follow HTTP redirects. |

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L65-L122)

The `httpResponseDecoder` is a `typedef` allowing callers to override how raw response bytes are decoded, defaulting to a fused `Utf8Decoder` + `JsonDecoder`. The link also re-exports `HttpLinkServerException` and `HttpLinkParserException` so consumers can catch transport errors without importing `gql_http_link` directly.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L13-L18), [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L89-L95)

## The Cancellation Token Model
Cancellation is built on three small primitives in `cancellation_token.dart`. A **`CancellationToken`** holds a boolean flag and a broadcast `StreamController<void>`; calling `cancel()` flips the flag and emits once, and repeated calls are no-ops. A **`CancellableOperation<T>`** bundles a result `Future` with its token, auto-disposing the token when the future completes, and exposes a convenience `cancel()`. A **`CancellationContextEntry`** is a `ContextEntry` that carries the token through the gql request context so downstream links can retrieve it.

Sources: [cancellation_token.dart](packages/graphql_plus/lib/src/core/cancellation_token.dart#L30-L94)

```mermaid
flowchart TD
    Create[CancellationToken created] --> Opts[Stored in BaseOptions.cancellationToken]
    Opts --> QM[QueryManager adds CancellationContextEntry to Request]
    QM --> Link[CancellableHttpLink reads entry]
    Link --> Trigger[_createAbortTrigger builds Future]
    Trigger --> Abort[http.AbortableRequest aborts socket]
    Abort --> Err[CancelledException surfaces]
```

The token is carried on `BaseOptions`, meaning both `QueryOptions` and `MutationOptions` accept a `cancellationToken` and propagate it through their `copyWith` variants. This makes cancellation a first-class option rather than a link-specific concern.

Sources: [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L27-L95)

## Request Preparation and the Abort Trigger
The heart of the link is `_prepareRequest`, which converts a gql `Request` into an `http.BaseRequest`. It first builds an **abort trigger** via `_createAbortTrigger`: if no token is present it returns `null`; if the token is already cancelled it returns an already-completed future; otherwise it returns a `Completer` future that completes only when the token fires. Critically, when the token is disposed normally (its broadcast controller closes without emitting), the completer is deliberately left uncompleted so the happy path produces no dangling error — a never-completing trigger simply means the request is never aborted, which is the desired default.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L224-L330)

The method then serializes the body, merges headers (`Content-Type: application/json`, `Accept: */*`, then `defaultHeaders`, then per-request context headers from `HttpLinkHeaders`), and extracts any flattened file map. Three outcomes are possible, each returning an **abortable** request variant carrying the same trigger:

| Condition | Request Type | Body Encoding |
|---|---|---|
| No files, `useGETForQueries`, operation is a query | `AbortableRequest('GET', …)` | Query params via `_encodeAsUriParams`. |
| Files present | `AbortableMultipartRequest('POST', …)` | `operations` + `map` fields + file parts. |
| Otherwise | `AbortableRequest('POST', …)` | JSON body (MultipartFiles encoded as `null`). |

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L235-L303)

The `request()` method wraps execution in `runZonedGuarded` so that cancellation race conditions — errors thrown after the stream has closed — are swallowed rather than escaping as uncaught async errors. It also normalizes both `http.RequestAbortedException` and (when the token is cancelled) `http.ClientException` into a `CancelledException('HTTP request was cancelled')`, ensuring callers see a single, predictable cancellation type regardless of which layer detected the abort.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L124-L184)

## Client Integration: queryCancellable and mutateCancellable
While a token can be supplied manually through options, the client offers `queryCancellable` and `mutateCancellable` convenience methods that create a token, inject it into the options, and return a `CancellableOperation`. The caller invokes `operation.cancel()` (or awaits `operation.result`) and inspects the resulting `QueryResult.exception?.linkException` for a `CancelledException`. `mutateCancellable` additionally applies the default mutation policies before dispatching through the `QueryManager`.

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L219-L269)

Inside `QueryManager._resolveQueryOnNetwork`, the token is attached to the request context as a `CancellationContextEntry`. The manager also subscribes to the token directly: a pre-cancelled token short-circuits with an immediate `CancelledException` before any request is sent, and a token that fires mid-flight settles the response `Completer` with a `CancelledException` and cancels the response subscription. This dual wiring guarantees the awaiting future always completes even if a particular link fails to surface the abort as an error.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L272-L316)

## GraphQL Uploads via the Multipart Specification
File uploads follow the **GraphQL multipart request specification**. When variables contain `http.MultipartFile` instances, `_extractFlattenedFileMap` recursively walks the request body — descending through maps and lists while tracking the dotted path of each file — and produces a normalized `{path: MultipartFile}` map. If that map is non-empty, `_prepareRequest` builds an `AbortableMultipartRequest` with three parts: an `operations` field holding the JSON-encoded request (files nulled out), a `map` field encoding the `{index: [path]}` mapping, and one file part per entry indexed by position. This is exactly the structure the upload test asserts against — `operations`, `map`, and a numbered file part.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L270-L298), [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L418-L454)

```mermaid
flowchart TD
    Vars[Variables contain MultipartFile] --> Flatten[_extractFlattenedFileMap walks body]
    Flatten --> Map["{ 'variables.file': MultipartFile }"]
    Map --> Build[Build AbortableMultipartRequest]
    Build --> Ops["field operations = JSON (files nulled)"]
    Build --> M["field map = { '0': ['variables.file'] }"]
    Build --> Files["file part '0' = finalize() stream"]
    Ops --> Send[POST multipart/form-data]
    M --> Send
    Files --> Send
```

One important caveat is documented in the code: `_prepareRequest` calls `MultipartFile.finalize()`, and a finalized file cannot be reused. If a retry link sits in the chain, the retry must re-invoke `request()` (which rebuilds the request with fresh file objects) rather than replaying the same `http.BaseRequest` instance. Uploads can be cancelled exactly like any other request because the multipart request is itself abortable — the test suite confirms a mid-upload cancellation surfaces a `CancelledException` (or a cancelled `ClientException`).

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L213-L223), [cancellable_http_link_test.dart](packages/graphql_plus/test/cancellable_http_link_test.dart#L532-L601)

## Response Parsing and Error Surfacing
After the HTTP exchange, `_executeRequest` builds an `http.Response` from the streamed body, decodes it with `httpResponseDecoder`, and parses it via the configured `ResponseParser`. A status code ≥ 300, or a response with neither data nor errors, raises an `HttpLinkServerException`; decode/parse failures raise an `HttpLinkParserException`. Successful responses are wrapped in a gql `Response` whose context is enriched with an `HttpLinkResponseContext` (status code and headers) via `_updateResponseContext`.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L186-L211), [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L332-L362)

Cancellation ultimately reaches the caller as a `CancelledException`, a `LinkException` subclass carrying a message and no wrapped cause. Because `OperationException` exposes the underlying `linkException`, callers detect cancellation with `result.exception?.linkException is CancelledException`. This keeps cancellation distinct from genuine server errors — the test suite verifies that a server error passes through untransformed and is *not* misclassified as a cancellation.

Sources: [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L10-L19), [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L169-L195), [cancellable_http_link_test.dart](packages/graphql_plus/test/cancellable_http_link_test.dart#L273-L305)

## Verified Behavior from the Test Suite
The link's guarantees are pinned by `cancellable_http_link_test.dart`, which exercises cancellation, uploads, and connection reuse against real local `HttpServer` instances. The most rigorous test proves the abort is genuinely at the network layer: the server delays its response, the client cancels, and the server's subsequent write fails because the socket was torn down — confirming the request never delivered data. Additional coverage includes pre-cancelled tokens, concurrent requests where only one is cancelled, and reuse of the same `HttpClient` across multiple requests.

Sources: [cancellable_http_link_test.dart](packages/graphql_plus/test/cancellable_http_link_test.dart#L606-L719)

| Test Group | Guarantee |
|---|---|
| Core cancellation | Cancelling aborts the connection and surfaces `CancelledException`. |
| `queryCancellable` | Client convenience method truly cancels the HTTP request. |
| Pre-cancelled token | Fails immediately without a network round-trip. |
| File Upload | Multipart request contains `operations`, `map`, and file parts. |
| Upload cancellation | In-flight uploads abort cleanly. |
| Underlying abort | Server-side write fails ⇒ socket genuinely closed. |
| Connection reuse | Multiple requests share one `HttpClient`. |

Sources: [cancellable_http_link_test.dart](packages/graphql_plus/test/cancellable_http_link_test.dart#L12-L745)

## Next Steps
To understand how this link fits into the broader transport composition and header injection, continue to [The Link System and gql_links Composition](18-the-link-system-and-gql_links-composition) and [AuthLink and Header Injection](19-authlink-and-header-injection). For the WebSocket counterpart used by subscriptions, see [WebSocketLink and Subscription Transport](20-websocketlink-and-subscription-transport). To see how cancellation-related errors are wrapped for the UI, read [Exception Model and OperationException Wrapping](22-exception-model-and-operationexception-wrapping), and for the pagination/cancellation interplay at the query layer, consult [Operation Cancellation and fetchMore Pagination](12-operation-cancellation-and-fetchmore-pagination).