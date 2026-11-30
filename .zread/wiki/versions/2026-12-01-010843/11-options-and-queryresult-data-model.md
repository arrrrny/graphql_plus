Every operation in `graphql_plus` is described by two complementary value types: an **Options** object that captures *what to execute and how*, and a **QueryResult** object that captures *what came back and from where*. Together they form the input/output contract of the entire execution engine. This page dissects that contract — the `BaseOptions` hierarchy, the `Policies` triple that governs cache/network behavior, and the `QueryResult` envelope with its `QueryResultSource` state machine — so you can reason precisely about how a request is shaped before dispatch and how a response is interpreted after it returns.

Sources: [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L12-L34), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L42-L69)

## The Options Class Hierarchy

The design follows a classic **template-method inheritance** pattern. A single abstract `BaseOptions<TParsed>` holds every field common to all operations, and each concrete subclass layers on operation-specific concerns. Because `BaseOptions` is annotated `@immutable` and every field is `final`, options instances are safe to share and reuse across the execution engine — a property the equality machinery relies on.

The generic parameter `TParsed` is the thread that connects options to results: it is the type produced by the user-supplied `parserFn`, and it flows unchanged into the `QueryResult<TParsed>` that the options can create. If no parser is provided, a placeholder `unprovidedParserFn` throws `UnimplementedError`, forcing callers to opt into typed parsing explicitly rather than silently receiving raw maps.

```mermaid
classDiagram
    class BaseOptions~TParsed~ {
        <<abstract>>
        +DocumentNode document
        +String? operationName
        +Map variables
        +Policies policies
        +Context context
        +ResultParserFn parserFn
        +CancellationToken? cancellationToken
        +asRequest() Request
        +createResult() QueryResult
    }
    class QueryOptions~TParsed~ {
        +Duration? pollInterval
        +OnQueryComplete? onComplete
        +OnQueryError? onError
    }
    class WatchQueryOptions~TParsed~ {
        +bool fetchResults
        +bool eagerlyFetchResults
        +bool carryForwardDataOnException
    }
    class SubscriptionOptions~TParsed~
    class MutationOptions~TParsed~ {
        +OnMutationCompleted? onCompleted
        +OnMutationUpdate? update
        +OnError? onError
    }
    BaseOptions <|-- QueryOptions
    BaseOptions <|-- SubscriptionOptions
    BaseOptions <|-- MutationOptions
    QueryOptions <|-- WatchQueryOptions
```

The table below summarizes the field deltas each subclass adds on top of the shared base.

| Class | Adds beyond `BaseOptions` | Primary use |
|-------|---------------------------|-------------|
| `QueryOptions` | `pollInterval`, `onComplete`, `onError` | One-shot `query()` calls |
| `WatchQueryOptions` | `fetchResults`, `eagerlyFetchResults`, `carryForwardDataOnException` | Long-lived `watchQuery()` streams |
| `SubscriptionOptions` | (none — pure base) | `subscribe()` streams |
| `MutationOptions` | `onCompleted`, `update`, `onError` | `mutate()` calls with cache patching |

Sources: [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L16-L60), [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L192-L246), [mutation_options.dart](packages/graphql_plus/lib/src/core/mutation_options.dart#L18-L59)

## Shared Base Fields and Request Resolution

`BaseOptions` centralizes the fields that every operation needs: the `document` (a `gql` AST `DocumentNode`), an optional `operationName` to disambiguate multi-operation documents, the `variables` map, an `optimisticResult` to eagerly seed the stream, and a `cancellationToken` for cooperative cancellation. Two fields deserve special attention because they define how options bridge into the rest of the engine.

The constructor folds three separate policy arguments (`fetchPolicy`, `errorPolicy`, `cacheRereadPolicy`) into a single `Policies` container, and normalizes `context` and `parserFn` to sensible defaults. This means downstream code never juggles three loose policy fields — it reads one cohesive `policies` object, with convenience getters (`fetchPolicy`, `errorPolicy`, `cacheRereadPolicy`) delegating into it.

The `asRequest` getter is the **outbound bridge**: it resolves the options into a `Request` (the `gql_exec` type the link chain consumes) by wrapping the document and operation name into an `Operation` and attaching variables and context. The inverse bridge is `createResult`, the **inbound factory** that stamps a fresh `QueryResult.internal` with the options' `parserFn`, a `source`, and a `context`. Options are therefore the *pivot* — they resolve outward into requests and inward into results.

Sources: [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L36-L83), [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L130-L142)

## The Policies Triple

`Policies` bundles three enums that jointly determine where a result may come from and how cache data participates. Understanding them is essential because they are the single most impactful knob on observable behavior, yet they are all defaulted per-operation by `DefaultPolicies`.

| Policy | Values | Governs |
|--------|--------|---------|
| `FetchPolicy` | `cacheFirst`, `cacheAndNetwork`, `cacheOnly`, `noCache`, `networkOnly` | Where a result may be returned from |
| `ErrorPolicy` | `none`, `ignore`, `all` | How GraphQL errors coexist with data |
| `CacheRereadPolicy` | `mergeOptimistic`, `ignoreOptimisitic`, `ignoreAll` | Whether/how cache data merges into the result |

`Policies` exposes derived helpers that the engine queries instead of re-deriving logic: `mergeOptimisticData`, `allowsRebroadcasting` (false when `noCache` or `ignoreAll` disables rebroadcast), and `withOverrides` for layered customization. The `DefaultPolicies` class then supplies a distinct `Policies.safe` instance per action, so a `watchQuery` defaults to `cacheAndNetwork` + `mergeOptimistic`, while a `mutate` defaults to `networkOnly` + `ignoreAll`.

```mermaid
flowchart LR
    A[Operation Options] --> B[Policies]
    B --> C[FetchPolicy]
    B --> D[ErrorPolicy]
    B --> E[CacheRereadPolicy]
    C -->|cacheFirst / cacheAndNetwork / cacheOnly| F[Eager cache read]
    C -->|noCache / networkOnly| G[Always network]
    E -->|mergeOptimistic| H[Merge optimistic layers]
    E -->|ignoreAll| I[No rebroadcast]
```

Sources: [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L5-L61), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L123-L180), [policies.dart](packages/graphql_plus/lib/src/core/policies.dart#L182-L281)

## The QueryResult Envelope and Source State Machine

`QueryResult<TParsed>` is the **inbound value object** — a single operation result carrying raw `data`, an optional `exception`, a `context`, an execution `timestamp`, and the `parserFn` needed to produce `parsedData`. Its most important design decision is the `source` field, a `QueryResultSource` enum that acts as a state machine describing provenance: `loading`, `cache`, `optimisticResult`, or `network`.

From this single field, a family of boolean getters derives the result's status without ambiguity: `isLoading`, `isNotLoading`, `isOptimistic`, and `isConcrete` (data present and neither loading nor optimistic). The `Getters` extension further classifies `cache` and `optimisticResult` as **eager** sources. The documentation on `isLoading` carries a crucial best-practice warning: because `fetchMore` and `refetch` emit a loading result *alongside* existing data, callers should check `isLoading && data != null` before assuming there is nothing to display.

```mermaid
stateDiagram-v2
    [*] --> loading
    loading --> cache: eager cache hit
    loading --> optimisticResult: optimistic seed
    loading --> network: network resolved
    cache --> network: fetch continues
    optimisticResult --> network: real result arrives
    network --> network: rebroadcast
    note right of loading
        isLoading == true
        data may still be non-null
    end note
```

`QueryResult` offers named constructors — `QueryResult.loading`, `QueryResult.optimistic`, and the public `QueryResult` factory — all of which delegate to `options.createResult`, reinforcing that options are the origin of every result. A static `unexecuted` singleton (timestamped at epoch zero) serves as a placeholder for mutations that have not yet run. The `parsedData` getter memoizes parser output in `_cachedParsedData`, invalidating that cache whenever `data` is reassigned.

Sources: [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L7-L40), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L79-L163), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L125-L145)

## MultiSourceResult and Copy Semantics

Some operations legitimately produce two results — an eager one and a later network one. `MultiSourceResult<TParsed>` models exactly this: it pairs an `eagerResult` (defaulting to a loading result and asserted *never* to be sourced from the network) with an optional `networkResult` that may be a `QueryResult` or a `FutureOr<QueryResult>`. This is the structural signature of `cacheAndNetwork`-style policies, where a cache value is surfaced immediately and the network value follows.

Both `QueryResult` and the options classes are built for **immutable-style updates**. `QueryResult.copyWith` produces a new instance while preserving the `parserFn`, and each options subclass provides a `copyWith` (plus targeted variants like `copyWithPolicies`, `copyWithVariables`, and `copyWithFetchPolicy`) so the engine can derive modified options without mutating shared originals. Equality is value-based throughout: `BaseOptions` and `Policies` implement `==`/`hashCode` via `gqlDeepEquals` over their `properties` lists, which is what allows the query manager to detect meaningful option changes between rebroadcasts.

Sources: [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L165-L180), [query_result.dart](packages/graphql_plus/lib/src/core/query_result.dart#L192-L205), [_base_options.dart](packages/graphql_plus/lib/src/core/_base_options.dart#L85-L128), [query_options.dart](packages/graphql_plus/lib/src/core/query_options.dart#L286-L385)

## Where to Go Next

Having internalized how requests are shaped and responses are interpreted, continue with **[Fetch Policies and Error Policies](10-fetch-policies-and-error-policies)** for a deeper treatment of the `Policies` triple, then **[ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design)** to see how `WatchQueryOptions` and `QueryResult` sources drive the stream. For the pagination-specific `FetchMoreOptions` and `UpdateQuery` merge strategy, proceed to **[Operation Cancellation and fetchMore Pagination](12-operation-cancellation-and-fetchmore-pagination)**; for the `OperationException` carried inside every result, see **[Exception Model and OperationException Wrapping](22-exception-model-and-operationexception-wrapping)**.