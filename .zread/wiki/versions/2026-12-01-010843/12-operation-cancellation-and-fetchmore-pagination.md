Long-running GraphQL operations create two distinct challenges: a query or mutation may need to be **aborted mid-flight** before the network responds, and a paginated query must **accumulate results across multiple round-trips** without discarding what is already on screen. This page documents the two purpose-built mechanisms `graphql_plus` provides for these needs — the `CancellationToken` / `CancellableHttpLink` cancellation stack, and the `fetchMore` / `FetchMoreOptions` pagination pipeline. Both are implemented in the core execution layer and are surfaced through `GraphQLClient` and `ObservableQuery`, so the patterns here apply equally to imperative queries and to reactive widget rebuilds. We assume you are already comfortable with the streaming model described in [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design) and the option types in [Options and QueryResult Data Model](11-options-and-queryresult-data-model).

## Two Orthogonal Mechanisms at a Glance
Cancellation and pagination solve unrelated problems and share no code path, but they are frequently used together — for example, cancelling an in-flight `fetchMore` request when a user scrolls away. The diagram below shows where each mechanism attaches to the execution pipeline: cancellation threads a token from the options down through the `QueryManager` into the link, while pagination runs a second query and merges its data back into the observable stream.

```mermaid
flowchart TD
    A[GraphQLClient] -->|queryCancellable / mutateCancellable| B[CancellationToken]
    A -->|fetchMore| C[fetchMoreImplementation]
    B -->|context entry| D[QueryManager._resolveQueryOnNetwork]
    D -->|abortTrigger| E[CancellableHttpLink]
    C -->|second query noCache| D
    C -->|updateQuery merge| F[deeplyMergeLeft / custom]
    F -->|addQueryResult| G[ObservableQuery stream]
    E -->|CancelledException| D
```

The left branch is a **control concern** (stop work), while the right branch is a **data concern** (accumulate work). Understanding them independently is the key to reasoning about their interaction.

Sources: [cancellation_token.dart](packages/graphql_plus/lib/src/core/cancellation_token.dart#L30-L94), [fetch_more.dart](packages/graphql_plus/lib/src/core/fetch_more.dart#L15-L76)

## Operation Cancellation
### The CancellationToken Primitive
Cancellation is built on a small, dependency-free primitive. `CancellationToken` holds a boolean flag and a **broadcast** `StreamController<void>`; calling `cancel()` flips the flag and emits a single event, and the operation is idempotent — repeated calls have no additional effect. A separate `dispose()` closes the controller so listeners can be released. Because the stream is broadcast, multiple downstream consumers (the query manager, the HTTP link, and any user code) can observe the same cancellation event simultaneously.

Sources: [cancellation_token.dart](packages/graphql_plus/lib/src/core/cancellation_token.dart#L30-L59)

Two companion types complete the API. `CancellableOperation<T>` bundles a result `Future` with its token and automatically disposes the token when the future completes (via `whenComplete`), preventing resource leaks on the happy path. `CancellationContextEntry` adapts the token into the `gql_exec` `Context` system so it can travel with a `Request` down the link chain, using the token itself as its equality key.

Sources: [cancellation_token.dart](packages/graphql_plus/lib/src/core/cancellation_token.dart#L61-L94)

### Convenience Methods on the Client
Rather than construct a token manually, callers can use `queryCancellable` and `mutateCancellable`. Each creates a fresh `CancellationToken`, injects it into a copy of the options, and returns a `CancellableOperation`. This means the idiomatic cancellation flow is: hold onto the returned operation, call `operation.cancel()` when appropriate, then await `operation.result` and inspect its exception. The token is also available directly if you prefer to pass your own into `QueryOptions(cancellationToken: ...)`.

| Method | Creates token | Applies default policies | Returns |
| --- | --- | --- | --- |
| `queryCancellable` | Yes | No (uses `query` defaults) | `CancellableOperation<QueryResult>` |
| `mutateCancellable` | Yes | Yes (`defaultPolicies.mutate`) | `CancellableOperation<QueryResult>` |
| `query` + manual token | No | Per options | `Future<QueryResult>` |

Sources: [graphql_client.dart](packages/graphql_plus/lib/src/graphql_client.dart#L194-L269)

### How Cancellation Propagates
The token must reach two places to fully stop an operation: the `QueryManager`, which settles the awaiting future, and the link, which aborts the actual network connection. In `_resolveQueryOnNetwork`, the manager first copies the token into the request context as a `CancellationContextEntry`. It then short-circuits immediately if the token is already cancelled (throwing `CancelledException` before subscribing), and otherwise subscribes to `onCancel`. When the event fires, it completes the internal completer with a `CancelledException` and cancels the response-stream subscription, so the awaiting caller unblocks even if the link never surfaces the abort as an error.

```mermaid
sequenceDiagram
    participant User
    participant QM as QueryManager
    participant Link as CancellableHttpLink
    participant HTTP as http.Client
    User->>QM: query(options with token)
    QM->>Link: request(context entry)
    Link->>HTTP: send(AbortableRequest, abortTrigger)
    User->>QM: token.cancel()
    par Manager path
        QM->>QM: completeError(CancelledException)
    and Link path
        Link->>HTTP: abortTrigger fires → abort
        HTTP-->>Link: RequestAbortedException
        Link-->>QM: CancelledException
    end
    QM-->>User: QueryResult(exception: OperationException)
```

Sources: [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L272-L357)

### Network-Level Abort via CancellableHttpLink
The standard `HttpLink` cannot abort a request once sent, so `graphql_plus` ships `CancellableHttpLink`. Its `request` method pulls the token out of the request context and wraps execution in `runZonedGuarded`, translating `http.RequestAbortedException` (and `ClientException` when the token is cancelled) into a `CancelledException`. The real abort happens in `_prepareRequest`, which builds an `http.AbortableRequest` or `http.AbortableMultipartRequest` — the same multipart machinery that supports file uploads — passing an `abortTrigger` future. That future, produced by `_createAbortTrigger`, completes only when the token actually fires; if the token is disposed normally the trigger is left uncompleted, so the happy path never produces a dangling error.

Sources: [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L124-L184), [cancellable_http_link.dart](packages/graphql_plus/lib/src/links/cancellable_http_link/cancellable_http_link.dart#L224-L330)

### Observing a Cancelled Result
A cancelled operation does not throw out of `await`; it completes normally with a `QueryResult` whose `exception` is an `OperationException` wrapping a `CancelledException` as its `linkException`. `CancelledException` extends `LinkException`, so it slots into the same exception hierarchy described in [Exception Model and OperationException Wrapping](22-exception-model-and-operationexception-wrapping). The table below summarizes how to detect and react to cancellation.

| Signal | Type | How to check |
| --- | --- | --- |
| Result exception wrapper | `OperationException` | `result.exception is OperationException` |
| Underlying cause | `CancelledException` | `result.exception?.linkException is CancelledException` |
| Token state | `bool` | `token.isCancelled` |

Sources: [exceptions_next.dart](packages/graphql_plus/lib/src/exceptions/exceptions_next.dart#L10-L19), [cancellation_test.dart](packages/graphql_plus/test/cancellation_test.dart#L37-L55)

## fetchMore Pagination
### FetchMoreOptions and the updateQuery Contract
Pagination is driven by `FetchMoreOptions`, which carries an optional `document` and `variables` for the follow-up request plus a **required** `updateQuery` function. That function receives the previous result data and the freshly fetched data and returns the merged result — it is the single point where you decide how pages combine. The companion `withFetchMoreOptions` on `QueryOptions` builds the follow-up request by merging variables and forcing `FetchPolicy.noCache`, ensuring the paginated fetch always hits the network rather than re-reading a partial cache entry.

Sources: [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L387-L439), [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L97-L113)

Because v4 introduced strict data-structure checking, hand-writing `updateQuery` is error-prone. The `FetchMoreOptions.partial` constructor mitigates this by wrapping your updater in `partialUpdater`, which performs a `deeplyMergeLeft` of the previous data with your returned fragment. This lets you return only the slice you care about (say, the new list nodes) while the helper preserves the rest of the structure. `deeplyMergeLeft` recursively folds a list of maps left-to-right, giving precedence to earlier maps.

| Constructor | Merge behavior | Best for |
| --- | --- | --- |
| `FetchMoreOptions(...)` | Exactly what `updateQuery` returns | Full control over the merged shape |
| `FetchMoreOptions.partial(...)` | `deeplyMergeLeft([previous, update(previous, fetched)])` | Extracting a sub-field (e.g. new list items) safely |

Sources: [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L402-L432), [helpers.dart](packages/graphql_plus/lib/src/utilities/helpers.dart#L47-L52)

### The Execution Pipeline
`fetchMoreImplementation` is the shared engine behind both `GraphQLClient.fetchMore` and `ObservableQuery.fetchMore`. It issues the combined (no-cache) query through the `QueryManager`, runs your `updateQuery` to merge the data, writes the merged result back to the cache unless the original policy was `noCache`, and then calls `addQueryResult` with the `queryId` so any listening `ObservableQuery` rebroadcasts the combined result. If the follow-up query itself errored, the implementation coalesces those errors onto the previous result rather than discarding the accumulated data.

```mermaid
flowchart LR
    A[fetchMoreOptions] --> B[withFetchMoreOptions → noCache query]
    B --> C[queryManager.query]
    C --> D[updateQuery merge]
    D --> E{cache write?}
    E -->|not noCache| F[writeQuery]
    E --> G[addQueryResult + queryId]
    G --> H[ObservableQuery rebroadcast]
    C -->|error| I[coalesceErrors onto previousResult]
```

Sources: [fetch_more.dart](packages/graphql_plus/lib/src/core/fetch_more.dart#L15-L76)

### Reactive Rebroadcast to Widgets
The two entry points differ only in their rebroadcast behavior. `GraphQLClient.fetchMore` is a one-shot call that returns the merged result to the caller. `ObservableQuery.fetchMore` first emits a `QueryResult.loading` carrying the current data (so a loading indicator can appear without blanking the list), then delegates to the same implementation with its `queryId`, causing the merged result to flow through the stream to every listener — which is exactly what triggers `graphql_flutter` widget rebuilds. This is the bridge between pagination and the reactive layer covered in [Query, Mutation, and Subscription Widgets at a Glance](6-query-mutation-and-subscription-widgets-at-a-glance).

Sources: [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L229-L253), [graphql_client.dart](packages/graphql_client.dart#L315-L334), [query_manager.dart](packages/graphql_plus/lib/src/core/query_manager.dart#L536-L547)

### Canonical Usage
The imperative pattern captures the previous result and passes it back in with an `updateQuery` that concatenates list nodes. The reactive pattern is identical but is called on an `ObservableQuery` instance so the merged data is pushed to the widget tree automatically.

```dart
// Imperative: accumulate pages yourself
final r1 = await client.query(options);
final r2 = await client.fetchMore(
  FetchMoreOptions(
    updateQuery: (d1, d2) => ({
      'viewer': {'repositories': {'nodes': [
        ...d1!['viewer']['repositories']['nodes'],
        ...d2!['viewer']['repositories']['nodes'],
      ]}},
    }),
  ),
  previousResult: r1,
  originalOptions: options,
);

// Reactive: ObservableQuery rebroadcasts to listeners
await observableQuery.fetchMore(FetchMoreOptions.partial(
  variables: {'cursor': nextCursor},
  updateQuery: (d1, d2) => d2, // return only the new slice
));
```

Sources: [graphql_client_test.dart](packages/graphql_plus/test/graphql_client_test.dart#L597-L624), [observable_query.dart](packages/graphql_plus/lib/src/core/observable_query.dart#L239-L253)

## Combining and Next Steps
Because a `fetchMore` request is an ordinary query, it inherits the same `cancellationToken` option — cancelling the token aborts the follow-up request through the exact `CancellableHttpLink` path documented above, while the previously accumulated data remains intact in the observable stream. This makes "cancel pagination when the user navigates away" a matter of calling `cancel()` on the token you supplied.

To go deeper, continue with the caching internals that make merged results persist and rebroadcast correctly in [Normalized Cache, Type Policies, and dataIdFromObject](13-normalized-cache-type-policies-and-dataidfromobject), the reactive stream design in [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design), the transport-level abort details in [Cancellable HTTP Link and GraphQL Uploads](21-cancellable-http-link-and-graphql-uploads), and the exception wrapping in [Exception Model and OperationException Wrapping](22-exception-model-and-operationexception-wrapping).