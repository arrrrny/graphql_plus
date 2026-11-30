`WebSocketLink` is the terminating link that carries GraphQL subscriptions — and, optionally, queries and mutations — over a WebSocket connection. This page dissects the three-layer transport stack that sits beneath it, the two competing subprotocols it speaks, the message codec that marshals frames into Dart objects, and the connection state machine that governs resubscription after a dropped socket. The scope is deliberately narrow: link composition and header injection belong to [The Link System and gql_links Composition](18-the-link-system-and-gql_links-composition) and [AuthLink and Header Injection](19-authlink-and-header-injection), while the widget- and hook-level subscription APIs are covered in [Hooks API: useQuery, useMutation, and useSubscription](23-hooks-api-usequery-usemutation-and-usesubscription).

Sources: [websocket_link.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_link.dart#L9-L20)

## The Three-Layer Transport Stack

The transport is not a single class but a strict three-tier delegation chain, and understanding the boundaries between tiers is the prerequisite for reasoning about any failure mode in the system. `WebSocketLink` is a thin `Link` adapter that owns connection *policy* — when to create a socket and when to tear it down. `SocketClient` owns connection *state* — protocol handshake, keep-alive, reconnection timers, and per-operation stream routing. `GraphQLWebSocketChannel` owns *codec* concerns — it wraps a raw `WebSocketChannel` and exposes a broadcast stream of parsed `GraphQLSocketMessage` objects. Each tier is independently testable, and the test suite exploits exactly this separation.

```mermaid
flowchart TB
    subgraph L1["Link Layer"]
        WL["WebSocketLink<br/>extends Link"]
    end
    subgraph L2["State Layer"]
        SC["SocketClient<br/>handshake · keep-alive · reconnect"]
        CFG["SocketClientConfig"]
    end
    subgraph L3["Codec Layer"]
        GWC["GraphQLWebSocketChannel<br/>StreamChannelMixin"]
        MSG["GraphQLSocketMessage.parse"]
    end
    subgraph L0["Platform Layer"]
        PLAT["defaultConnectPlatform<br/>conditional export"]
        RAW["WebSocketChannel<br/>web_socket_channel"]
    end

    WL -->|"subscribe(request, true)"| SC
    CFG -.->|"config"| SC
    SC -->|"forGraphQL()"| GWC
    GWC -->|"stream.map"| MSG
    SC -->|"config.connect()"| PLAT
    PLAT --> RAW
    RAW -->|"wraps"| GWC
```

`WebSocketLink.request` is intentionally trivial: it lazily materialises a `SocketClient` on first use and then delegates the entire request stream to `SocketClient.subscribe`. The comment on `_socketClient` explains why the field cannot be `final` — the instance is replaced whenever the connection must be rebuilt with new parameters. Because construction of the socket is deferred until the first `Request` traverses the link, an application that wants an eager connection must call `connectOrReconnect` explicitly after instantiating the link.

Sources: [websocket_link.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_link.dart#L22-L55)

The `SocketClient` constructor is where policy becomes state: it registers the optional `toggleConnection` listener and immediately calls `_connect`, meaning the socket is opened as a side effect of construction rather than lazily. Note the two-phase construction of the link and client — `WebSocketLink` defers, `SocketClient` does not — which is why `connectOrReconnect` disposes the previous client before constructing a new one, guaranteeing no orphaned sockets survive a reconfiguration.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L197-L208)

`GraphQLWebSocketChannel` is a `StreamChannelMixin` that also implements `WebSocketChannel`, constructed with its inbound stream already converted via `asBroadcastStream`. The `messages` getter lazily maps that stream through `GraphQLSocketMessage.parse` and memoises the result as a second broadcast stream, so multiple subscribers — the keep-alive watcher, the global message listener, and every in-flight operation — can all observe the same frames without competing for them. The `forGraphQL()` extension is idempotent: it returns the receiver unchanged if it is already a `GraphQLWebSocketChannel`, which is what makes the documented `connectFn` pattern safe to apply unconditionally.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L629-L666)

## Two Subprotocols, One Client

The single most consequential configuration decision is the subprotocol, because it changes the handshake, the keep-alive mechanism, the operation-start frame, and the cancellation frame. `GraphQLProtocol` exposes two string constants, and `SocketSubProtocol` is a deprecated alias retained for source compatibility and scheduled for removal in 5.2.0.

| Concern | `graphql-ws` (legacy) | `graphql-transport-ws` (current) |
| :--- | :--- | :--- |
| Constant | `GraphQLProtocol.graphqlWs` | `GraphQLProtocol.graphqlTransportWs` |
| States traversed on connect | `connecting → connected` | `connecting → handshake → connected` |
| Server ack required | No | Yes, blocks until `connection_ack` |
| Start operation frame | `start` | `subscribe` |
| Client stop frame | `stop` | `complete` |
| Server data frame | `data` | `next` |
| Keep-alive direction | Server-driven `ka` | Client-driven `ping` / `pong` |
| Liveness enforcement | `timeout` on `ka` stream closes socket | `ping` timer, re-armed on `pong` |
| Maintenance status | No longer maintained | Used by most Apollo Server instances |

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L157-L187)

The default is the legacy protocol: `WebSocketLink` declares `subProtocol = GraphQLProtocol.graphqlWs`, and `SocketClient` repeats that default on its own `protocol` parameter. Advanced deployments targeting a modern Apollo Server must therefore pass `GraphQLProtocol.graphqlTransportWs` explicitly at the `WebSocketLink` level, since the value flows down unchanged into the client.

Sources: [websocket_link.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_link.dart#L14-L24)

The asymmetry in connection state reporting has a concrete implementation cause. For the legacy protocol the client transitions straight to `connected` and prints a diagnostic; for `graphql-transport-ws` it first enters `handshake`, writes the init operation, and then awaits the first `connection_ack` frame before promoting the state to `connected`. That `await` is a deliberate block: the source comment states it exists to prevent a ping from being emitted before the ack is received.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L305-L337)

## The Message Codec

Every frame is a JSON object discriminated by a `type` field, and `MessageTypes` enumerates the full vocabulary — client connection frames (`connection_init`, `connection_terminate`), server connection frames (`connection_ack`, `connection_error`, `ka`), client operation frames (`subscribe`, `start`, `stop`, `ping`, `pong`), and server operation frames (`data`, `next`, `error`, `complete`), with `unknown` as the fallback tag.

Sources: [websocket_messages.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_messages.dart#L9-L38)

`GraphQLSocketMessage.parse` is the single entry point for inbound frames. It decodes the JSON string, extracts `type`, `payload`, and `id` with defaults of `unknown`, `{}`, and `none` respectively, then dispatches through a `switch` that covers both protocols' vocabularies in one branch table. Two branches are marked `for completeness` in the source — `connection_init` and `subscribe` — indicating the client can decode frames it never expects to receive, which is what makes the codec tolerant of a server that speaks the other dialect.

Sources: [websocket_messages.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_messages.dart#L47-L111)

```mermaid
classDiagram
    class JsonSerializable {
        <<abstract>>
        +toJson() Map
    }
    class GraphQLSocketMessage {
        <<abstract>>
        +String type
        +parse(dynamic) GraphQLSocketMessage$
    }
    class InitOperation
    class TerminateOperation
    class SubscribeOperation
    class StartOperation
    class StopOperation
    class PingMessage
    class PongMessage
    class ConnectionAck
    class ConnectionError
    class ConnectionKeepAlive
    class SubscriptionData
    class SubscriptionNext
    class SubscriptionError
    class SubscriptionComplete
    class UnknownData

    JsonSerializable <|-- GraphQLSocketMessage
    GraphQLSocketMessage <|-- InitOperation
    GraphQLSocketMessage <|-- SubscribeOperation
    GraphQLSocketMessage <|-- StartOperation
    GraphQLSocketMessage <|-- StopOperation
    GraphQLSocketMessage <|-- SubscriptionData
    GraphQLSocketMessage <|-- SubscriptionNext
    GraphQLSocketMessage <|-- SubscriptionError
    GraphQLSocketMessage <|-- SubscriptionComplete
    GraphQLSocketMessage <|-- ConnectionAck
    GraphQLSocketMessage <|-- ConnectionKeepAlive
    GraphQLSocketMessage <|-- UnknownData
```

Two design details in the payload classes matter for correctness. `SubscriptionData` and `SubscriptionNext` both carry `id`, `data`, `errors`, and `extensions`, and both override `hashCode` and `==` by comparing `jsonEncode` output — value equality over the serialised frame, which is what allows the tests to assert whole `Response` objects. `QueryPayload` exists as a typed description of the operation body but is not wired into `StartOperation` or `SubscribeOperation`; both hold a raw `Map<String, dynamic>`, and the commented-out typed field in `StartOperation` marks the point where that abstraction was abandoned.

Sources: [websocket_messages.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_messages.dart#L137-L169), [websocket_messages.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_messages.dart#L252-L300)

## Connection Lifecycle and Liveness

The state machine has four states, and the transitions are driven from exactly three places: `_connect` (forward), `_closeSocketChannel` (reset to `notConnected`), and the `toggleConnection` listener (pause/resume). `_closeSocketChannel` sets the state to `notConnected` *before* closing the sink, and the source comment explains the race it prevents: without the pre-emptive state change, an `onCancel` handler could attempt to write a stop frame onto a channel that is already closing.

```mermaid
stateDiagram-v2
    [*] --> notConnected
    notConnected --> connecting: _connect()
    connecting --> handshake: graphql-transport-ws
    connecting --> connected: graphql-ws
    handshake --> connected: connection_ack received
    connected --> notConnected: onConnectionLost / dispose
    handshake --> notConnected: onConnectionLost / dispose
    connecting --> notConnected: onConnectionLost / dispose
    notConnected --> connecting: toggleConnection: connect
    connected --> notConnected: toggleConnection: disconnect (pauses reconnect)
```

Liveness is enforced differently per protocol, and both paths are gated on `inactivityTimeout` being non-null — the config documentation states that a null value causes keep-alive messages to be ignored entirely. Under the legacy protocol, `_disconnectOnKeepAliveTimeout` applies `.timeout(...)` to the `whereType<ConnectionKeepAlive>()` stream and closes the socket channel from `onTimeout`. Under `graphql-transport-ws`, `_enqueuePing` arms a single-shot `Timer` that writes a `PingMessage`; the global message listener answers inbound `ping` frames with `PongMessage` and re-arms the timer on `pong`, producing a continuous heartbeat loop.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L272-L293), [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L415-L421), [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L339-L358)

Outbound writes are conditional on state. `_write` only forwards to `socketChannel!.sink` when the state is `connected` or `handshake`; every other state falls through `default: break` and the frame is silently discarded. This is the mechanism that makes the pre-emptive `notConnected` transition in `_closeSocketChannel` safe, and it is also why an operation submitted while the socket is mid-reconnect produces no server-side traffic until resubscription fires.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L446-L460)

## Operation Multiplexing in `subscribe`

`SocketClient.subscribe` is the heart of the transport: it converts one `Request` into one multiplexed response stream, correlated to server frames by a UUID. The identifier is generated with `Uuid(goptions: GlobalOptions(CryptoRNG()))`, and the `@visibleForTesting randomBytesForUuid` hook lets tests inject deterministic bytes — the suite injects `[1..16]`, producing the fixed id `01020304-0506-4708-890a-0b0c0d0e0f10` that appears in every expected frame assertion.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L29-L30), [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L470-L480)

The `waitForConnection` flag controls a subtle fork in stream construction. When `true`, the returned stream genuinely waits for the `connected` state; when `false`, `_connectionStateController.startWith(SocketConnectionState.connected)` synthesises a connected seed value so the `where(...).take(1)` filter completes immediately. The timeout wrapper is applied only when `addTimeout` is true, which requires both that the payload is not a subscription and that `queryAndMutationTimeout` is non-null — subscriptions are never timed out, by design.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L479-L505)

Once connected, the client builds a filtered view of the shared message stream, admitting only `SubscriptionData`, `SubscriptionNext`, `SubscriptionError`, and `SubscriptionComplete` frames whose `id` matches. That single filtered stream is then fanned out four ways: data and next frames are parsed into `Response` objects and added; error frames are pushed as stream errors; and a `complete` frame closes the controller. A separate `take(1)` listener on the completion subset closes the response, with `onDone`/`onError` handlers that close the response early when `autoReconnect` is disabled — the behaviour asserted by the `SocketClient without autoReconnect` test group, where a forced server disconnect must terminate the subscription stream.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L506-L575), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L791-L836)

Frame emission is protocol-switched at the last moment: `SubscribeOperation` for `graphql-transport-ws`, `StartOperation` otherwise, both serialised through `config.serializer.serializeRequest`. Cancellation is symmetric — `response.onCancel` removes the initialiser entry and writes `StopOperation` under the legacy protocol or `SubscriptionComplete` under the current one, but only if the state is `connected` and the channel exists.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L577-L616)

## Reconnection and Automatic Resubscription

Reconnection is where the transport earns its complexity. `_subscriptionInitializers` is a `HashMap<String, SubscriptionListener>` in which each listener records its `onListen` callback and a `hasBeenTriggered` flag. On connection loss, `onConnectionLost` cancels all timers and subscriptions, sets `_connectionWasLost = true`, resets every `hasBeenTriggered` flag to `false`, and then — unless reconnection is paused, disabled, or the client is disposed — schedules `_connect` after a delay. The delay comes from `config.delayBetweenReconnectionAttempts`, overridable per-attempt by the return value of `config.onConnectionLost`.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L219-L223), [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L373-L413)

At the tail of a successful `_connect`, if `_connectionWasLost` is set, the client iterates the initialiser map and invokes each stored callback — which is precisely the `onListen` closure captured in `subscribe`. Because the flags were reset, the closure re-enters the write branch and re-emits the start frame on the fresh channel. This is the entire resubscription mechanism: no per-operation bookkeeping beyond a map of closures, and no replay of prior payloads.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L360-L366), [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L613-L613)

`onConnectionLost` doubles as the stream's `onDone` handler, registered with `cancelOnError: false` and an explanatory comment that `onDone` would not fire if the subscription were auto-cancelled on error. The `toggleConnection` stream provides an out-of-band override: a `disconnect` event while `connected` sets `_isReconnectionPaused = true` and calls `onConnectionLost`, while a `connect` event while `notConnected` clears the pause and reconnects. The documented use case is logout, where reconnection would otherwise loop against a server that rejects the stale credentials.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L251-L270), [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L353-L358)

The dynamic-payload pattern closes the loop on auth refresh. Because `config.initOperation` re-evaluates `initialPayload` on every `_connect` — awaiting it if it is a function — a closure that reads a mutable token variable will emit fresh credentials on each reconnection. The `SocketClient with dynamic payload` test proves this end to end: the echo server closes with code `4001`, `onConnectionLost` rotates the token and returns `Duration.zero` for an immediate retry, and the next `connection_init` frame carries the new value.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L145-L154), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L920-L996)

## `SocketClientConfig` Reference

Every tunable lives on the immutable config object, defaulted in the `const` constructor so that `WebSocketLink` can be instantiated with no arguments beyond the URL.

| Field | Default | Effect |
| :--- | :--- | :--- |
| `serializer` | `RequestSerializer()` | Maps a `Request` to the JSON payload body |
| `parser` | `ResponseParser()` | Maps an inbound payload map to a `Response` |
| `autoReconnect` | `true` | Master switch for reconnection and stream-close-on-done |
| `queryAndMutationTimeout` | `10s` | Timeout for non-subscription ops; null disables |
| `inactivityTimeout` | `30s` | Keep-alive window; null ignores keep-alives |
| `delayBetweenReconnectionAttempts` | `5s` | Base reconnect delay; null means immediate |
| `initialPayload` | `null` | Value, sync function, or async function for `connection_init` |
| `headers` | `null` | Custom handshake headers (IO platforms only) |
| `connectFn` | `null` | Full override of channel creation |
| `onConnectionLost` | `null` | Receives close code/reason, returns per-attempt delay |
| `toggleConnection` | `null` | External `Stream<ToggleConnectionState>` control |
| `pingMessage` | `{}` | Payload attached to outbound `PingMessage` |

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L43-L112)

`connect` resolves in a fixed order: if `connectFn` is supplied it is called with the URI and protocols and its result is returned verbatim; otherwise `defaultConnectPlatform` is invoked with the merged headers. The `connectFn` documentation carries an explicit warning that a caller who listens to the raw stream must first wrap the channel with `.forGraphQL()`, because a `WebSocketChannel` that has already been listened to cannot be broadcast — the wrapper's `asBroadcastStream` is what makes the multi-listener fan-out legal.

Sources: [websocket_client.dart](packages/graphql_plus/lib/src/links/websocket_link/websocket_client.dart#L87-L128)

## Platform Conditional Compilation

The platform layer is a single conditional export with two implementations, selected at compile time by the Dart toolchain. This is the only place in the transport where `dart:io` is referenced, keeping the package web-safe.

Sources: [platform.dart](packages/graphql_plus/lib/src/utilities/platform.dart#L1-L1)

The IO implementation awaits `WebSocket.connect` with protocols and headers and wraps the result in `IOWebSocketChannel(...).forGraphQL()`. The web implementation cannot supply headers at all — it prints a diagnostic when any are passed and delegates to `WebSocketChannel.connect`. This asymmetry is the reason header-based auth on Flutter Web requires the query-parameter workaround documented in the README, and it is asserted (as a known gap) by the commented-out `SocketClient with custom headers` test group.

Sources: [platform_io.dart](packages/graphql_plus/lib/src/utilities/platform_io.dart#L7-L13), [platform_html.dart](packages/graphql_plus/lib/src/utilities/platform_html.dart#L4-L15), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L902-L917)

## Testing the Transport

The suite runs against a real loopback WebSocket server rather than a mock channel, which is what allows the resubscription and close-code assertions to be meaningful. `runWebSocketServer` binds an `HttpServer` on `127.0.0.1:5600`, upgrades connections through `WebSocketTransformer`, and echoes every frame back — with two sentinel commands, `___force_disconnect___` (normal closure) and `___force_auth_disconnect___` (code `4001`), plus a special case that answers a `graphql-transport-ws` `connection_init` with a `connection_ack`.

Sources: [ws_echo_server.dart](packages/graphql_plus/test/mock_server/ws_echo_server.dart#L8-L39)

Determinism is achieved by fixing the UUID byte source and by suppressing the transport's `print` diagnostics through `overridePrint`, a `ZoneSpecification` fork that captures log lines instead of emitting them. The `integration` tag declared in `dart_test.yaml` separates the groups that need the live server from the pure codec tests, and the expected frames are asserted as raw JSON strings — for example the legacy start frame `{"type":"start","id":"01020304-...","payload":{...}}` versus the modern `{"type":"subscribe",...}`.

Sources: [helpers.dart](packages/graphql_plus/test/helpers.dart#L20-L26), [dart_test.yaml](packages/graphql_plus/dart_test.yaml#L1-L2), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L117-L127), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L430-L437)

Coverage spans the codec (`InitOperation` serialisation, `GraphQLSocketMessage.parse` for both protocols' error frames), the state machine (`connecting → handshake → connected` sequences), lifecycle (`dispose` producing `connected → notConnected`), resubscription (manual `onConnectionLost`, forced server disconnect, and the not-paused variant), and payload dynamism (const, future, and rotating token).

Sources: [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L43-L115), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L287-L428), [websocket_test.dart](packages/graphql_plus/test/websocket_test.dart#L838-L918)

## Wiring It Into a Client

Because `WebSocketLink` is a terminating link, it must be routed to with `Link.split` on `request.isSubscription`; the README is emphatic that terminating links must terminate a route and will not forward. The Star Wars example is the canonical minimal wiring: an `HttpLink` for queries and mutations, a `WebSocketLink` for subscriptions, composed by a split predicate.

Sources: [graphql_provider.dart](examples/starwars/lib/utils/graphql_provider.dart#L15-L34)

The package surface re-exports the whole `websocket_link` directory through the links barrel, which in turn is re-exported from the library root — so `WebSocketLink`, `SocketClient`, `SocketClientConfig`, `GraphQLProtocol`, and every message class are importable from `package:graphql_plus/graphql_plus.dart` with no additional dependency.

Sources: [links.dart](packages/graphql_plus/lib/src/links/links.dart#L1-L5), [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L10-L10)

## Where to Go Next

Having established how frames move and how state is maintained, the natural next step is the HTTP counterpart that shares the terminating-link role: [Cancellable HTTP Link and GraphQL Uploads](21-cancellable-http-link-and-graphql-uploads). For the composition rules that determine whether a subscription ever reaches this link at all, return to [The Link System and gql_links Composition](18-the-link-system-and-gql_links-composition). To see how the `Response` objects emitted here are consumed and rebroadcast, continue to [ObservableQuery and the Streaming/Rebroadcast Design](9-observablequery-and-the-streaming-rebroadcast-design), and for the consumer-facing subscription APIs, see [Hooks API: useQuery, useMutation, and useSubscription](23-hooks-api-usequery-usemutation-and-usesubscription).