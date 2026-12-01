In `graphql_plus`, failure is never thrown at the caller — it is **wrapped, channeled, and delivered as data**. Every error that occurs during the lifecycle of an operation, whether a GraphQL validation error returned by the server, a socket failure, a cache miss, or a user-initiated cancellation, converges into a single container: `OperationException`, attached to the `QueryResult` that flows through your streams and futures. This page dissects that model: the two error channels, the `LinkException` class family, the translation and coalescing pipeline that performs the wrapping, and the invariants that guarantee the `QueryManager` never throws. The design intent is stated plainly in the architecture notes: the `QueryManager` "wraps all requests in try/catch and should never throw itself, always wrapping errors in an `OperationException` for users to deal with as they see fit."

Sources: [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L88-L93)

## Two Channels of Failure: The OperationException Anatomy

`OperationException` is the universal error container, and it deliberately separates failure into **two orthogonal channels**. The first channel, `graphqlErrors`, is a `List<GraphQLError>` holding the structured errors a GraphQL server returns alongside (or instead of) `data` — each carrying a `message`, optional `locations`, `path`, and `extensions` per the GraphQL specification. The second channel, `linkException`, is a single nullable `LinkException` describing client-side, transport, or cache failures. Two auxiliary fields round out the container: `originalStackTrace` for the failure's origin, and `raw`, which preserves the unmodified `errors` JSON array from the wire for debugging. Notably, `graphqlErrors` is **non-nullable and defaults to an empty list**, so `exception.graphqlErrors` is always safe to iterate, while `linkException` is the discriminator you test for transport-level problems. The class also exposes `addError` for incremental accumulation, and implements `Exception` directly rather than extending `LinkException`, because it is a *container* of failures, not a failure itself.

Sources: [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L167-L195)

```mermaid
classDiagram
    class OperationException {
        List~GraphQLError~ graphqlErrors
        LinkException linkException
        StackTrace originalStackTrace
        List~dynamic~ raw
        addError(GraphQLError)
    }
    class LinkException {
        <<abstract>>
        Object originalException
        StackTrace originalStackTrace
    }
    class GraphQLError {
        String message
        List locations
        List path
        Map extensions
    }
    OperationException o-- LinkException : linkException channel
    OperationException o-- GraphQLError : graphqlErrors channel
    LinkException <|-- ServerException
    LinkException <|-- CancelledException
    LinkException <|-- CacheMissException
    LinkException <|-- UnknownException
    LinkException <|-- NetworkException
    LinkException <|-- MismatchedDataStructureException
```

The diagram above shows the composition: `OperationException` *has-a* `LinkException` (at most one) and *has-many* `GraphQLError`s. This asymmetry is intentional — a single operation encounters at most one terminal transport failure, but a server may report multiple GraphQL errors in one response.

Sources: [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L167-L195)

## The LinkException Family

All client-side exceptions inherit from `LinkException`, the abstract base re-exported from the `gql_link` package (surfaced locally through the core barrel export). The base class carries the two forensic fields every wrapper needs: `originalException` (the raw thrown object) and `originalStackTrace`. `gql_link` itself contributes the transport-tier subclasses — `ServerException`, `RequestFormatException`, `ResponseFormatException`, `ContextReadException`, and `ContextWriteException` — while `graphql_plus` adds its own domain-specific subclasses in `exceptions_next.dart`. The table below catalogs the full family with the precise trigger for each.

| Exception | Origin | Trigger |
|---|---|---|
| `ServerException` | `gql_link` | Network failure, or a parsed response missing both `data` and `errors`; optionally holds `parsedResponse` and `statusCode` |
| `RequestFormatException` | `gql_link` | A terminating link failed to serialize the request |
| `ResponseFormatException` | `gql_link` | A terminating link failed to parse the response |
| `CancelledException` | `graphql_plus` | Operation cancelled via a `CancellationToken`, or an aborted HTTP request |
| `CacheMissException` | `graphql_plus` | `FetchPolicy.cacheOnly` found nothing, or a post-write cache re-read returned null; carries the `request` and optional `expectedData` |
| `MismatchedDataStructureException` | `graphql_plus` | Client-side data failed structural validation against the document |
| `CacheMisconfigurationException` | `graphql_plus` | Cache data failed validation (implements `MismatchedDataStructureException`) |
| `UnexpectedResponseStructureException` | `graphql_plus` | Server response data failed validation (extends `ServerException`, implements `MismatchedDataStructureException`) |
| `UnknownException` | `graphql_plus` | Any unhandled, non-link exception caught during execution |
| `NetworkException` | `graphql_plus` | Platform network failure (`SocketException` on IO, `http.ClientException` everywhere) |

Sources: [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L10-L165), [network.dart](packages/graphql_plus/lib/src/exceptions/network.dart#L5-L28), [core.dart](packages/graphql_plus/lib/src/core/core.dart#L1-L2)

A comment at the top of `exceptions_next.dart` reveals the migration trajectory: once `gql_link` gains robust HTTP and socket exception handling, the platform-specific `network.dart` / `network_io.dart` shims are slated for deletion, leaving `exceptions_next.dart` as the sole exception surface. The transitional `src/exceptions.dart` barrel exists only to bridge the two eras.

Sources: [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L1-L8), [exceptions.dart](packages/graphql_plus/lib/src/exceptions.dart#L1-L5)

## From Raw Failure to Wrapped Exception: translateFailure and coalesceErrors

Two pure functions form the wrapping pipeline. The first, `translateFailure`, is a **normalization gate**: if the caught object is already a `LinkException` it passes through untouched; otherwise the platform-conditional `network.translateFailure` is consulted, which maps `http.ClientException` (and `io.SocketException` on Dart-IO targets) to a `NetworkException` carrying the original message and URI; anything left over becomes an `UnknownException` that preserves the original object and stack trace. The second, `coalesceErrors`, is the **merger**: it accepts optional `graphqlErrors`, an optional `linkException`, optional `raw`, and an optional pre-existing `OperationException`, and returns `null` if — and only if — every input is null or empty. When it does fire, it builds a *new* `OperationException` whose `graphqlErrors` is the concatenation of both error lists and whose `linkException` prefers the explicit argument, falling back to the existing exception's link error. This null-in-null-out contract is what makes the call sites so terse: wrapping is always `exception = coalesceErrors(...)`, and the absence of failure is represented by absence itself.

Sources: [exceptions.dart](packages/graphql_plus/lib/src/exceptions/exceptions.dart#L14-L20), [network.dart](packages/graphql_plus/lib/src/exceptions/network.dart#L30-L45), [network_io.dart](packages/graphql_plus/lib/src/exceptions/network_io.dart#L6-L25), [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L197-L221)

```mermaid
flowchart TD
    A[Raw failure caught in try/catch] --> B{Is LinkException?}
    B -- Yes --> C[Pass through unchanged]
    B -- No --> D{Platform translateFailure}
    D -- SocketException / http.ClientException --> E[NetworkException]
    D -- No match --> F[UnknownException]
    C --> G[coalesceErrors]
    E --> G
    F --> G
    H[GraphQL errors from response] --> G
    G --> I{All inputs null or empty?}
    I -- Yes --> J[null - no exception]
    I -- No --> K[New OperationException]
    K --> L[Attached to QueryResult.exception]
```

## Where the Wrapping Happens

The `QueryManager` is the single choke point where wrapping occurs, and it does so at **six distinct sites**, each covering a different failure domain. The table below maps each site to its file location and the exception species it produces. The pattern is uniform: a `try/catch` surrounds the risky operation, and the `catch` block routes the failure through `translateFailure` + `coalesceErrors` onto the `queryResult` — with the result's `source` pinned to `QueryResultSource.network` to mark where the failure originated.

| Site | Location | Failure Domain | Resulting Exception |
|---|---|---|---|
| Watch-stream response mapping | `query_manager.dart` | Cache write / response mapping failures during `watchQuery` | `translateFailure` output merged via `coalesceErrors` |
| Watch-stream error handler | `query_manager.dart` | Errors emitted on the link stream itself | `_wrapFailure` → `coalesceErrors(linkException: translateFailure(...))` |
| One-off `mutate` execution | `query_manager.dart` | Same try/catch pattern as the watch path | `translateFailure` output |
| Eager cache resolution | `query_manager.dart` | `cacheOnly` miss, or exceptions while reading cache/optimistic layers | `CacheMissException` (explicit) or `translateFailure` output |
| Cache write / re-read | `_query_write_handling.dart` | Structural validation failures and null re-reads | `UnexpectedResponseStructureException`, `MismatchedDataStructureException`, `CacheMisconfigurationException`, `CacheMissException` |
| `fetchMore` merge | `fetch_more.dart` | `updateQuery` callback failure after a partial fetch | Merged into `previousResult` via `coalesceErrors` |

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L121-L166), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L371-L382), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L445-L464), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L695-L705), [_query_write_handling.dart](packages/graphql_plus/lib/src/core/_query_write_handling.dart#L17-L114), [fetch_more.dart](packages/graphql_plus/lib/src/core/fetch_more.dart#L59-L73)

The `fetchMore` case deserves special attention because it is the only site that merges an *existing* exception rather than translating a raw throwable. When the user-supplied `updateQuery` callback fails after the network fetch already produced errors, those errors are folded into `previousResult` so no information is lost; if there were no prior errors, the failure is rethrown — the one place in the client where an exception can escape, and only because there is no valid result to attach it to.

Sources: [fetch_more.dart](packages/graphql_plus/lib/src/core/fetch_more.dart#L59-L73)

## GraphQL Errors and the ErrorPolicy Gate

GraphQL errors travel a different path than link exceptions: they arrive inside the `Response` object and are filtered by `mapFetchResultToQueryResult` according to the operation's `ErrorPolicy` **before** `coalesceErrors` ever sees them. The policy is a three-way switch with deliberately asymmetric semantics — `none` (the default) treats GraphQL errors like transport errors and discards `data`; `ignore` keeps `data` and silently drops the errors entirely, never populating the exception; `all` preserves both. A critical nuance, documented directly on the enum, is that `ErrorPolicy` **only governs GraphQL errors** — client-side and network exceptions are attached to the `QueryResult` as they occur and can coexist with data regardless of policy.

| ErrorPolicy | `data` kept? | `graphqlErrors` populated? | UI notification via `onError`? |
|---|---|---|---|
| `none` (default) | No | Yes | Yes |
| `ignore` | Yes | No | No (callback suppressed) |
| `all` | Yes | Yes | Yes |

Sources: [response.dart](packages/graphql_plus/lib/src/utilities/response.dart#L5-L50), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L63-L91)

The `onError` callback gating is enforced in the callback handlers: `QueryCallbackHandler.onError` only registers when `errorPolicy != ErrorPolicy.ignore`, and fires only when `!result.isLoading && result.hasException`. The mutation handler applies the identical guard. This means switching to `ErrorPolicy.ignore` is a complete opt-out of GraphQL-error notification, while transport failures still surface.

Sources: [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L485-L494), [mutation_options.dart](packages/graphql_plus/lib/src/core/mutation_options.dart#L162-L174)

## Cache-Structure Exceptions

A distinct sub-family addresses **structural mismatches** between data and the operation document, detected by the `normalize` package during cache writes and reads. `MismatchedDataStructureException` is the common interface, exposing the offending `data`, the originating `request`, and the underlying `PartialDataException` with its precise `path` to the first missing subfield. Two concrete implementations diverge by data provenance: `UnexpectedResponseStructureException` (a `ServerException` subclass) wraps failures validating *server* responses during `attemptCacheWriteFromResponse`, while `MismatchedDataStructureException` itself covers *client*-supplied writes, and `CacheMisconfigurationException` covers pre-existing cache data. The dispatch between them is handled by the `onPartial` callback parameter of the internal `_writeQueryOrSetExceptionOnQueryResult` helper, keeping the try/catch logic in one place while the caller decides the exception taxonomy.

Sources: [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L44-L149), [_query_write_handling.dart](packages/graphql_plus/lib/src/core/_query_write_handling.dart#L17-L95)

## Cancellation as a First-Class Exception

Cancellation is modeled as an ordinary `LinkException` rather than a control-flow signal, which means a cancelled operation completes **normally** with a `QueryResult` whose `exception.linkException` is a `CancelledException`. The `QueryManager` wires the `CancellationToken` into the request context, short-circuits with a `CancelledException` if the token is already cancelled, and otherwise settles the response completer with `completeError` the moment cancellation fires — defensively guarding against double-completion when `Stream.timeout` races with late events. At the transport tier, `CancellableHttpLink` converts `http.RequestAbortedException` (and aborted `ClientException`s) into `CancelledException` inside a `runZonedGuarded` zone so cancellation races cannot crash the app. The convenience APIs `queryCancellable` / `mutateCancellable` wrap the future and token into a `CancellableOperation`, and the documented consumption pattern is a simple `is` check: `result.exception?.linkException is CancelledException`.

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L294-L316), [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L146-L180), [cancellation_token.dart](packages/graphql_plus/lib/src/core/cancellation_token.dart#L30-L84), [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L194-L230)

## Consuming Exceptions in Application Code

Because the model is data-oriented, consumption is uniform across queries, mutations, and subscriptions. Start with `QueryResult.hasException` (a simple `exception != null` check), then branch on the channel: inspect `exception.graphqlErrors` for server-reported problems, or test `exception.linkException` against the concrete types above for transport, cache, and cancellation cases. The `raw` field is available when you need the untouched wire payload. For callback-style code, `QueryOptions.onError` and `MutationOptions.onError` receive the `OperationException?` directly, already gated by policy and loading state. The test suite confirms the contract from both directions: raw `Exception`s thrown by the link surface as `r.exception!.linkException!.originalException`, and stream-level `ServerException`s are delivered as wrapped `linkException`s on the subscription stream.

Sources: [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L121-L148), [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L14-L49), [graphql_client_test.dart](packages/graphql_plus/test/graphql_client_test.dart#L733-L773), [graphql_client_test.dart](packages/graphql_plus/test/graphql_client_test.dart#L1205-L1279)

## Design Invariants

Three invariants hold across the entire model, and understanding them explains most edge-case behavior. First, **the QueryManager never throws** — every failure is wrapped, with the single documented exception of `fetchMore` rethrowing when there is no prior result to enrich. Second, **`coalesceErrors` is null-preserving**: no failure means no `OperationException`, so `hasException` is a faithful signal. Third, **data and exception can coexist**, because GraphQL permits partial success; the rebroadcast logic in `ObservableQuery` only suppresses rebroadcasting when there is an exception *and* no data *and* no registered callbacks, precisely to avoid discarding the valid-data-with-errors case.

Sources: [ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L88-L93), [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L197-L221), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L96-L108)

## Where to Go Next

Now that the failure model is clear, continue with [Fetch Policies and Error Policies](10-fetch-policies-and-error-policies) for the full decision matrix that governs which results (and errors) reach your UI, then [Options and QueryResult Data Model](11-options-and-queryresult-data-model) for the complete `QueryResult` surface. To see the wrapping sites in their full execution context, read [QueryManager: The Central Execution Entrypoint](8-querymanager-the-central-execution-entrypoint), and for the cancellation lifecycle end-to-end, [Operation Cancellation and fetchMore Pagination](12-operation-cancellation-and-fetchmore-pagination). The cache-structure exceptions are best understood alongside [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject), and the transport-tier exceptions originate in [The Link System and gql_links Composition](18-the-link-system-and-gql_links-composition).