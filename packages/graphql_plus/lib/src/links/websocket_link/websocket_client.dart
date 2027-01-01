import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:gql_exec/gql_exec.dart';
import 'package:graphql_plus/src/core/query_options.dart' show WithType;
import 'package:graphql_plus/src/links/gql_links.dart';
import 'package:graphql_plus/src/utilities/platform.dart';
import 'package:meta/meta.dart';
import 'package:rxdart/rxdart.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:uuid/data.dart';
import 'package:uuid/rng.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/status.dart' as ws_status;
import 'package:web_socket_channel/web_socket_channel.dart';

import './websocket_messages.dart';

typedef GetInitPayload = FutureOr<dynamic> Function();

/// A definition for functions that returns a connected [WebSocketChannel]
typedef WebSocketConnect = FutureOr<WebSocketChannel> Function(
  Uri uri,
  Iterable<String>? protocols,
);

// create uuid generator
final _uuid = Uuid(goptions: GlobalOptions(CryptoRNG()));

class SubscriptionListener {
  Function callback;
  bool hasBeenTriggered = false;

  SubscriptionListener(this.callback, this.hasBeenTriggered);
}

enum SocketConnectionState { notConnected, handshake, connecting, connected }

enum ToggleConnectionState { disconnect, connect }

class SocketClientConfig {
  const SocketClientConfig(
      {this.serializer = const RequestSerializer(),
      this.serialize,
      this.parser = const ResponseParser(),
      this.autoReconnect = true,
      this.queryAndMutationTimeout = const Duration(seconds: 10),
      this.inactivityTimeout = const Duration(seconds: 30),
      this.delayBetweenReconnectionAttempts = const Duration(seconds: 5),
      this.initialPayload,
      this.headers,
      this.getHeaders,
      this.connectFn,
      this.onConnectionLost,
      this.toggleConnection,
      this.pingMessage = const <String, dynamic>{}});

  /// Serializer used to serialize request
  final RequestSerializer serializer;

  /// Optional override for how a [Request] is serialized into the payload of
  /// start/subscribe messages.
  ///
  /// It may return a [Future]; when it does, serialization — and with it any
  /// dynamic per-message authorization (e.g. a refreshed Cognito token) — is
  /// awaited before the message is written. When null, [serializer] is used.
  ///
  /// Used by [AppSyncRequestSerializer] to build the AppSync REALTIME
  /// envelope.
  final FutureOr<Map<String, dynamic>> Function(Request request)? serialize;

  /// Response parser
  final ResponseParser parser;

  /// Whether to reconnect to the server after detecting connection loss.
  final bool autoReconnect;

  /// The duration after which the connection is considered unstable, because no keep alive message
  /// was received from the server in the given time-frame. The connection to the server will be closed.
  /// If [autoReconnect] is set to true, we try to reconnect to the server after the specified [delayBetweenReconnectionAttempts].
  ///
  /// Under the legacy `graphql-ws` subprotocol this is only enforced once the peer has sent at least
  /// one keep alive message, so a server that never sends one (Apollo Server 3+, NestJS) is not
  /// force-closed.
  ///
  /// If null, the keep alive messages will be ignored.
  final Duration? inactivityTimeout;

  /// The duration that needs to pass before trying to reconnect to the server after a connection loss.
  /// This only takes effect when [autoReconnect] is set to true.
  ///
  /// If null, the reconnection will occur immediately, although not recommended.
  final Duration? delayBetweenReconnectionAttempts;

  // The payload to send the send while pinging. If null payload while ping the server will be empty.
  final Map<String, dynamic> pingMessage;

  /// The duration after which a query or mutation should time out.
  /// If null, no timeout is applied, although not recommended.
  final Duration? queryAndMutationTimeout;

  /// Connect or reconnect to the websocket.
  ///
  /// Useful supplying custom headers to an IO client, registering custom listeners,
  /// and extracting the socket for other non-graphql features.
  ///
  /// Warning: if you want to listen to the stream,
  /// wrap your channel with our [GraphQLWebSocketChannel] using the `.forGraphQL()` helper:
  /// ```dart
  /// connectFn: (url, protocols) {
  ///    var channel = WebSocketChannel.connect(url, protocols: protocols)
  ///    // without this line, our client won't be able to listen to stream events,
  ///    // because you are already listening.
  ///    channel = channel.forGraphQL();
  ///    channel.stream.listen(myListener)
  ///    return channel;
  /// }
  /// ```
  final WebSocketConnect? connectFn;

  /// Custom headers sent with the websocket connection request.
  ///
  /// Used as-is unless [getHeaders] is provided; see [resolvedHeaders] for
  /// how the two interact.
  final Map<String, dynamic>? headers;

  /// Optional callback returning the headers for each connection attempt.
  ///
  /// It is invoked (and awaited if it returns a future) on **every**
  /// connection and reconnection attempt, so authentication tokens can be
  /// refreshed between attempts. A non-null return value takes precedence
  /// over [headers]; when it returns null, [headers] is used:
  ///
  /// ```dart
  /// SocketClientConfig(
  ///   getHeaders: () => {'Authorization': 'Bearer ${authStore.currentToken}'},
  /// )
  /// ```
  final FutureOr<Map<String, dynamic>?> Function()? getHeaders;

  /// The headers to use for the current connection attempt.
  ///
  /// If [getHeaders] is set, it is re-invoked on each attempt, yielding
  /// fresh values on reconnect; its non-null result takes precedence over
  /// [headers].
  Future<Map<String, dynamic>?> get resolvedHeaders async {
    final resolved = await getHeaders?.call();
    if (resolved != null) {
      return resolved;
    }
    return headers;
  }

  final Future<Duration?>? Function(int? code, String? reason)?
      onConnectionLost;

  final Stream<ToggleConnectionState>? toggleConnection;

  /// Function to define another connection without call directly
  /// the connection function
  ///
  /// If [getHeaders] is set, it is re-evaluated here on every
  /// connection and reconnection attempt.
  ///
  /// Headers are not applied when [connectFn] is set: a custom connect
  /// function is responsible for supplying its own headers.
  Future<WebSocketChannel> connect(
      {required Uri uri,
      Iterable<String>? protocols,
      Map<String, dynamic>? headers}) async {
    if (connectFn != null) {
      return connectFn!(uri, protocols);
    }
    return defaultConnectPlatform(
      uri,
      protocols,
      headers: headers ?? await resolvedHeaders,
    );
  }

  /// Payload to be sent with the connection_init request.
  ///
  /// Can be a literal value, a callback, or an async callback. End value must be valid argument for `json.encode`.
  ///
  /// If [initialPayload] is a function, it is re-invoked on every
  /// connection and reconnection attempt, so authentication tokens
  /// inside the payload can be refreshed between attempts.
  ///
  /// Internal usage is roughly:
  /// ```dart
  /// Future<InitOperation> get initOperation async {
  ///   if (initialPayload is Function) {
  ///     final dynamic payload = await initialPayload();
  ///     return InitOperation(payload);
  ///   } else {
  ///     return InitOperation(initialPayload);
  ///   }
  /// }
  /// ```
  final dynamic initialPayload;

  Future<InitOperation> get initOperation async {
    if (initialPayload is Function) {
      final dynamic payload = await initialPayload();
      return InitOperation(payload);
    } else {
      return InitOperation(initialPayload);
    }
  }
}

/// All the protocol supported by the library
@Deprecated(
    "`SocketSubProtocol`is deprecated and will be removed in the version 5.2.0, consider to use `GraphQLProtocol`")
class SocketSubProtocol {
  SocketSubProtocol._();

  /// graphql-ws: The new  (not to be confused with the graphql-ws library).
  /// NB. This protocol is it no longer maintained, please consider
  /// to use `SocketSubProtocol.graphqlTransportWs`.
  static const String graphqlWs = GraphQLProtocol.graphqlWs;

  /// graphql-transport-ws: New ws protocol used by most Apollo Server instances
  /// with subscriptions enabled use this library.
  /// N.B: not to be confused with the graphql-ws library that implement the
  /// old ws protocol.
  static const String graphqlTransportWs = GraphQLProtocol.graphqlTransportWs;
}

/// ALL protocol supported by the library
class GraphQLProtocol {
  GraphQLProtocol._();

  /// graphql-ws: Old protocol (not to be confused with the graphql-ws library).
  /// NB. This protocol is it no longer maintained, please consider
  /// to use `SocketSubProtocol.graphqlTransportWs`.
  static const String graphqlWs = "graphql-ws";

  /// graphql-transport-ws: New protocol used by most Apollo Server instances
  /// with subscriptions enabled. Implemented by the graphql-ws library.
  static const String graphqlTransportWs = "graphql-transport-ws";
}

/// AWS AppSync REALTIME protocol constants.
///
/// AppSync speaks its own REALTIME dialect over the websocket: the upgrade
/// offers the legacy `graphql-ws` subprotocol, but the message flow follows
/// AppSync's documented naming (`connection_init`, `connection_ack`, `start`,
/// `start_ack`, `data`, `stop`, `complete`, `ka`). Connection authorization
/// travels in `header`/`payload` query parameters, and every start message
/// carries per-message authorization in `payload.extensions.authorization`.
///
/// See the
/// [AppSync REALTIME client guide](https://docs.aws.amazon.com/appsync/latest/devguide/real-time-websocket-client.html)
/// and [AppSyncWebSocketLink].
class AppSyncProtocol {
  AppSyncProtocol._();

  /// The subprotocol AppSync's realtime gateway expects in the upgrade
  /// request. Note that this is the legacy `graphql-ws` string even though
  /// AppSync's message types follow its own REALTIME naming.
  static const String wireSubProtocol = GraphQLProtocol.graphqlWs;

  /// Sentinel value for [SocketClient.protocol] selecting AppSync REALTIME
  /// behavior: wait for `connection_ack` before any `start`, answer
  /// keep-alives with the `ka` watchdog (AppSync has no ping/pong
  /// half-protocol), and send `stop` on unsubscribe.
  ///
  /// Use [AppSyncWebSocketLink] instead of wiring this by hand.
  static const String realtime = 'appsync-realtime';
}

/// Wraps a standard web socket instance to marshal and un-marshal the server /
/// client payloads into dart object representation.
///
/// This class also deals with reconnection, handles timeout and keep alive messages.
///
/// It is meant to be instantiated once, and you can let this class handle all the heavy-
/// lifting of socket state management. Once you're done with the socket connection, make sure
/// you call the [dispose] method to release all allocated resources.
class SocketClient {
  SocketClient(
    this.url, {
    this.protocol = GraphQLProtocol.graphqlWs,
    this.config = const SocketClientConfig(),
    @visibleForTesting this.randomBytesForUuid,
    @visibleForTesting this.onMessage,
    @visibleForTesting this.onStreamError = _defaultOnStreamError,
  }) {
    _listenToToggleConnection();
    _connect();
  }

  Uint8List? randomBytesForUuid;
  final String url;
  final String protocol;
  final SocketClientConfig config;

  final BehaviorSubject<SocketConnectionState> _connectionStateController =
      BehaviorSubject<SocketConnectionState>.seeded(
          SocketConnectionState.notConnected);

  final HashMap<String, SubscriptionListener> _subscriptionInitializers =
      HashMap();

  /// Live per-subscription message dispatchers (the data [messageSub] and the
  /// [timeoutSub] completion/timeout watcher), tracked so
  /// [activeMessageSubscriptions] can assert that tearing a response down
  /// cancels every listener on the socket. See #88.
  final Set<StreamSubscription<GraphQLSocketMessage>> _messageSubscribers =
      <StreamSubscription<GraphQLSocketMessage>>{};

  /// Number of live per-subscription message dispatchers.
  ///
  /// Test hook: after `response.onCancel` (or a terminal
  /// `SubscriptionError`/`SubscriptionComplete`) this must drop for the
  /// affected subscription, so no listener stays attached to the socket.
  @visibleForTesting
  int get activeMessageSubscriptions => _messageSubscribers.length;

  bool _connectionWasLost = false;
  bool _wasDisposed = false;

  /// True while [onConnectionLost] is tearing the connection down. Concurrent
  /// triggers during that window return immediately so the teardown (socket
  /// close, initializers reset, reconnect timer, [SocketClientConfig.
  /// onConnectionLost] callback) runs exactly once.
  bool _handlingConnectionLost = false;

  Timer? _reconnectTimer;
  Timer? _pingTimer;

  /// Deadline for the next `pong` from a `graphql-transport-ws` peer.
  ///
  /// Armed every time a ping is written and cancelled when the matching `pong`
  /// arrives. If it fires, the peer has not answered within
  /// [SocketClientConfig.inactivityTimeout] and the connection is treated as
  /// dead (half-open TCP), so the socket is closed.
  Timer? _pongDeadline;

  @visibleForTesting
  GraphQLWebSocketChannel? socketChannel;

  @visibleForTesting
  void Function(GraphQLSocketMessage)? onMessage;

  @visibleForTesting
  void Function(Object error, StackTrace stackTrace) onStreamError;

  Stream<GraphQLSocketMessage> get _messages => socketChannel!.messages;

  StreamSubscription<ConnectionKeepAlive>? _keepAliveSubscription;
  Timer? _keepAliveTimer;
  StreamSubscription<GraphQLSocketMessage>? _messageSubscription;

  /// Serializes [request] into the payload of a start/subscribe message,
  /// honoring [SocketClientConfig.serialize] when set. The result may be a
  /// [Future] when the override computes the payload (e.g. per-message
  /// authorization) asynchronously.
  FutureOr<Map<String, dynamic>> serializeRequest(Request request) =>
      config.serialize?.call(request) ??
      config.serializer.serializeRequest(request);

  bool get _isAppSync => protocol == AppSyncProtocol.realtime;

  /// Subprotocol values offered in the websocket upgrade request.
  /// AppSync's realtime gateway expects the legacy `graphql-ws` string,
  /// which [AppSyncProtocol.realtime] is not, so it is resolved to
  /// [AppSyncProtocol.wireSubProtocol] here.
  Iterable<String> get _wireProtocols => _isAppSync
      ? const <String>[AppSyncProtocol.wireSubProtocol]
      : <String>[protocol];

  Response Function(Map<String, dynamic>) get parse =>
      config.parser.parseResponse;

  bool _isReconnectionPaused = false;
  final _unsubscriber = PublishSubject<void>();

  void _listenToToggleConnection() {
    if (config.toggleConnection != null) {
      config.toggleConnection!
          .where((_) => !_connectionStateController.isClosed)
          .takeUntil(_unsubscriber)
          .listen((event) {
        if (event == ToggleConnectionState.disconnect &&
            _connectionStateController.value ==
                SocketConnectionState.connected) {
          _isReconnectionPaused = true;
          onConnectionLost();
        } else if (event == ToggleConnectionState.connect &&
            _connectionStateController.value ==
                SocketConnectionState.notConnected) {
          _isReconnectionPaused = false;
          _connect();
        }
      });
    }
  }

  void _disconnectOnKeepAliveTimeout(Stream<GraphQLSocketMessage> messages) {
    // A peer that sends no ConnectionKeepAlive is not necessarily dead: many servers
    // (Apollo Server 3+, NestJS) simply do not use protocol keepalives. Only treat
    // silence as death once the peer has demonstrated it does send them — otherwise a
    // healthy but idle subscription is force-closed every inactivityTimeout and
    // auto-reconnected forever, which is the infinite connect/disconnect loop in #15.
    //
    // A resettable Timer rather than Stream.timeout: timeout() closes its output stream
    // when onTimeout runs, which would tear down the only liveness monitor and leave the
    // watchdog permanently disarmed after its first firing.
    _keepAliveSubscription?.cancel();
    _keepAliveSubscription =
        messages.whereType<ConnectionKeepAlive>().listen((_) {
      // The peer has shown it sends keepalives: from here on, silence means death.
      // dart:async has no Timer.reset, so re-arm by cancel-and-recreate.
      _keepAliveTimer?.cancel();
      _keepAliveTimer = Timer(
        config.inactivityTimeout!,
        () => unawaited(_closeSocketChannel()),
      );
    });
  }

  Future<void> _closeSocketChannel() async {
    // avoid race condition in onCancel by setting socket connection
    // state to notConnected prior to closing socket. This ensures we don't
    // attempt to send a message over the channel that we're closing
    // if we are forcefully closing the socket
    if (!_connectionStateController.isClosed &&
        _connectionStateController.value !=
            SocketConnectionState.notConnected) {
      _connectionStateController.add(SocketConnectionState.notConnected);
    }
    await socketChannel?.sink.close(ws_status.normalClosure);
  }

  /// Connects to the server.
  ///
  /// If this instance is disposed, this method does nothing.
  Future<SocketClient> _connect() async {
    if (_connectionStateController.isClosed || _wasDisposed) {
      // Disposed before the payload was even built: do not work.
      return this;
    }

    final InitOperation initOperation = await config.initOperation;

    if (_connectionStateController.isClosed || _wasDisposed) {
      return this;
    }

    _connectionStateController.add(SocketConnectionState.connecting);

    try {
      // config.connect is async; awaiting it keeps the
      // SocketConnectionState.connected attribution from overloading
      // SocketConnectionState.connecting
      var connection = await config.connect(
        uri: Uri.parse(url),
        protocols: _wireProtocols,
      );

      if (_connectionStateController.isClosed || _wasDisposed) {
        // Disposed while the connection was opening: close the fresh socket
        // instead of leaving it open or feeding it to a closed controller.
        await connection.sink.close();
        return this;
      }

      socketChannel = connection.forGraphQL();

      if (_isAppSync || protocol == GraphQLProtocol.graphqlTransportWs) {
        _connectionStateController.add(SocketConnectionState.handshake);
      } else {
        _connectionStateController.add(SocketConnectionState.connected);
        print('Connected to websocket.');
      }
      print('Initialising connection');
      _write(initOperation);
      if (protocol == GraphQLProtocol.graphqlTransportWs) {
        // wait for ack (or a rejected handshake)
        // this blocks to prevent ping from being called before ack is recieved
        final handshakeFuture = _messages.firstWhere(
          (message) =>
              message.type == MessageTypes.connectionAck ||
              message.type == MessageTypes.connectionError,
        );
        final handshake = config.queryAndMutationTimeout == null
            ? await handshakeFuture
            : await handshakeFuture.timeout(config.queryAndMutationTimeout!);
        if (handshake.type == MessageTypes.connectionError) {
          throw Exception(
            'graphql-transport-ws handshake rejected: '
            '${json.encode(handshake.toJson())}',
          );
        }
        _connectionStateController.add(SocketConnectionState.connected);
      } else if (_isAppSync) {
        // AppSync ignores everything sent before connection_ack, so the
        // handshake must complete before any start message goes out. A
        // rejected handshake (e.g. an expired token) arrives as
        // connection_error followed by a server-side close — surface it so
        // onConnectionLost schedules a reconnect with freshly-resolved
        // authorization.
        final handshakeFuture = _messages.firstWhere(
          (message) =>
              message.type == MessageTypes.connectionAck ||
              message.type == MessageTypes.connectionError,
        );
        final firstHandshakeMessage = config.queryAndMutationTimeout == null
            ? await handshakeFuture
            : await handshakeFuture.timeout(config.queryAndMutationTimeout!);
        if (firstHandshakeMessage.type == MessageTypes.connectionError) {
          throw Exception(
            'AppSync realtime handshake rejected: '
            '${json.encode(firstHandshakeMessage.toJson())}',
          );
        }
        _connectionStateController.add(SocketConnectionState.connected);
      }

      if (config.inactivityTimeout != null) {
        // AppSync's realtime gateway sends `ka` messages just like a legacy
        // `graphql-ws` server, so the same watchdog applies; AppSync has no
        // ping/pong half-protocol, so the transport-ws ping path must NOT
        // arm for it.
        if (protocol == GraphQLProtocol.graphqlWs || _isAppSync) {
          _disconnectOnKeepAliveTimeout(_messages);
        }
      }

      _messageSubscription = _messages.listen(
        (message) {
          if (onMessage != null) {
            onMessage!(message);
          }

          if (protocol == GraphQLProtocol.graphqlTransportWs &&
              message.type == 'ping') {
            _write(PongMessage());
          }
          // A `pong` from the peer proves the connection is alive: cancel the
          // deadline armed by the last ping. The ping cadence itself is a
          // [Timer.periodic] measured from the connection, so an unsolicited or
          // chatty `pong` cannot move it.
          if (protocol == GraphQLProtocol.graphqlTransportWs &&
              message.type == 'pong') {
            _pongDeadline?.cancel();
            _pongDeadline = null;
          }
        },
        onDone: onConnectionLost,
        // onDone will not be triggered if the subscription is
        // auto-cancelled on error; make sure to pass false
        cancelOnError: false,
        onError: onStreamError,
      );

      // The ping keepalive is armed only after the message subscription is in
      // place, so an early `pong` (or a fast server) is always seen by the
      // deadline handler above.
      if (config.inactivityTimeout != null &&
          protocol == GraphQLProtocol.graphqlTransportWs) {
        _enqueuePing();
      }

      if (_connectionWasLost) {
        for (final s in _subscriptionInitializers.values) {
          s.callback();
        }

        _connectionWasLost = false;
      }
    } catch (e) {
      onConnectionLost(e);
    }
    return this;
  }

  void onConnectionLost([Object? e]) async {
    if (_handlingConnectionLost) return;
    _handlingConnectionLost = true;
    try {
      var code = socketChannel?.closeCode;
      var reason = socketChannel?.closeReason;

      try {
        await _closeSocketChannel();
      } catch (err) {
        // A close that fails (e.g. the socket was already torn down by a
        // concurrent path) must not abort the rest of the teardown.
        print('Error closing the socket channel during connection lost: $err');
      }
      if (e != null) {
        print('There was an error causing connection lost: $e');
      }
      print('Disconnected from websocket.');
      _reconnectTimer?.cancel();
      _pingTimer?.cancel();
      _pongDeadline?.cancel();
      _pongDeadline = null;
      _keepAliveSubscription?.cancel();
      _keepAliveTimer?.cancel();
      _keepAliveTimer = null;
      _messageSubscription?.cancel();

      //TODO: do we really need this check here because few lines bellow there is another check
      if (_connectionStateController.isClosed || _wasDisposed) {
        return;
      }

      _connectionWasLost = true;
      _subscriptionInitializers.values
          .forEach((s) => s.hasBeenTriggered = false);

      if (_isReconnectionPaused ||
          !config.autoReconnect ||
          _connectionStateController.isClosed ||
          _wasDisposed) {
        return;
      }

      var duration = config.delayBetweenReconnectionAttempts ?? Duration.zero;
      if (config.onConnectionLost != null) {
        duration = (await config.onConnectionLost!(code, reason)) ?? duration;
        // Re-check after the async callback: dispose (or a pause/autoReconnect
        // flip) during the callback must not arm a reconnect against a dead
        // client.
        if (_connectionStateController.isClosed ||
            _wasDisposed ||
            _isReconnectionPaused ||
            !config.autoReconnect) {
          return;
        }
      }

      _reconnectTimer = Timer(
        duration,
        () async {
          _connect();
        },
      );
    } finally {
      _handlingConnectionLost = false;
    }
  }

  /// Sends a keepalive ping every [SocketClientConfig.inactivityTimeout] and
  /// arms a pong deadline for each ping.
  ///
  /// Periodic on purpose: a one-shot timer that is only re-armed when a `pong` arrives
  /// gives up after the first ping if the peer does not answer, leaving the connection
  /// with no keepalive at all. A peer that never answers pings is exactly the case a
  /// keepalive exists to survive, so the ping must not depend on being acknowledged.
  ///
  /// Every ping also arms [_pongDeadline]; if the peer does not answer within
  /// [SocketClientConfig.inactivityTimeout] the connection is closed as dead. This
  /// is what detects a half-open TCP connection (peer vanished without a FIN/RST),
  /// which the keepalive ping alone cannot: pings would otherwise be written
  /// forever into a dead socket. See issue #35.
  ///
  /// Called once per connection, from [connectOrReconnect]: the interval is measured from
  /// the connection, not from the last `pong`, so a peer that answers — or chatters —
  /// cannot move it. Re-arming is therefore not needed on `pong`, and the cancel above only
  /// guards against a second call on the same connection.
  void _enqueuePing() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(
      config.inactivityTimeout!,
      (_) {
        // Do not ping a connection that is already tearing down: the socket may
        // be closed and `_write` would NPE on a null channel.
        if (_connectionStateController.value ==
                SocketConnectionState.notConnected ||
            _connectionStateController.isClosed) {
          return;
        }
        _write(PingMessage(config.pingMessage));
        // Arm the pong deadline: if the peer has not answered by the time this
        // fires, the connection is treated as dead (half-open TCP) and closed.
        // Cancel first: a long-lived connection re-arms this on every ping, and
        // without the cancel the previous deadline would still be pending.
        // The deadline is measured from the last ping, so it must be strictly
        // less than the ping interval; otherwise the next ping tick would cancel
        // this deadline before it can fire. `inactivityTimeout` is the same
        // value as the ping interval, so use half of it.
        _pongDeadline?.cancel();
        _pongDeadline = Timer(
          config.inactivityTimeout! ~/ 2,
          () => unawaited(_closeSocketChannel()),
        );
      },
    );
  }

  /// Closes the underlying socket if connected, and stops reconnection attempts.
  /// After calling this method, this [SocketClient] instance must be considered
  /// unusable. Instead, create a new instance of this class.
  ///
  /// Use this method if you'd like to disconnect from the specified server permanently,
  /// and you'd like to connect to another server instead of the current one.
  Future<void> dispose() async {
    // Make sure we do not attempt to reconnect when we close the socket
    // and onConnectionLost is called (as part of onDone)
    _wasDisposed = true;
    print('Disposing socket client..');
    _reconnectTimer?.cancel();
    _pingTimer?.cancel();
    _pongDeadline?.cancel();
    _pongDeadline = null;
    _keepAliveSubscription?.cancel();
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    _unsubscriber.close();

    await Future.wait([
      _closeSocketChannel(),
      _messageSubscription?.cancel(),
      _connectionStateController.close(),
    ].where((future) => future != null).cast<Future<dynamic>>().toList());
  }

  void _write(final GraphQLSocketMessage message) {
    switch (_connectionStateController.value) {
      case SocketConnectionState.connected:
      case SocketConnectionState.handshake:
        socketChannel!.sink.add(
          json.encode(
            message,
            toEncodable: (dynamic m) => m.toJson(),
          ),
        );
        break;
      default:
        break;
    }
  }

  /// Sends a query, mutation or subscription request to the server, and returns a stream of the response.
  ///
  /// If the request is a query or mutation, a timeout will be applied to the request as specified by
  /// [SocketClientConfig]'s [queryAndMutationTimeout] field.
  ///
  /// If the request is a subscription, obviously no timeout is applied.
  ///
  /// In case of socket disconnection, the returned stream will be closed.
  Stream<Response> subscribe(
    final Request payload,
    final bool waitForConnection,
  ) {
    final String id = _uuid.v4(
      config: V4Options(randomBytesForUuid, null),
    );
    final StreamController<Response> response = StreamController<Response>();
    StreamSubscription<SocketConnectionState>? sub;
    StreamSubscription<GraphQLSocketMessage>? messageSub;
    StreamSubscription<GraphQLSocketMessage>? timeoutSub;

    /// Cancels and untracks this call's message dispatchers (the data
    /// [messageSub] and the [timeoutSub] watcher) and clears the slots. Used
    /// on cancel, on a terminal message, and before re-subscribing after a
    /// reconnect, so no listener stays attached to a dead stream. See #88.
    void cancelMessageSubscriptions() {
      final tracked = <StreamSubscription<GraphQLSocketMessage>>[
        if (messageSub != null) messageSub!,
        if (timeoutSub != null) timeoutSub!,
      ];
      for (final trackedSubscription in tracked) {
        _messageSubscribers.remove(trackedSubscription);
        trackedSubscription.cancel();
      }
      messageSub = null;
      timeoutSub = null;
    }

    final bool addTimeout =
        !payload.isSubscription && config.queryAndMutationTimeout != null;

    final onListen = () {
      final Stream<SocketConnectionState> waitForConnectedStateWithoutTimeout =
          (waitForConnection
                  ? _connectionStateController
                  : _connectionStateController
                      .startWith(SocketConnectionState.connected))
              .where((SocketConnectionState state) =>
                  state == SocketConnectionState.connected)
              .take(1);

      final Stream<SocketConnectionState> waitForConnectedState = addTimeout
          ? waitForConnectedStateWithoutTimeout.timeout(
              config.queryAndMutationTimeout!,
              onTimeout: (EventSink<SocketConnectionState> event) {
                print('Connection timed out.');
                response.addError(TimeoutException('Connection timed out.'));
                event.close();
                response.close();
              },
            )
          : waitForConnectedStateWithoutTimeout;

      sub?.cancel();
      sub = waitForConnectedState.listen((_) async {
        // Reconnect re-runs this callback: tear down the previous connection's
        // message dispatchers before re-subscribing on the new stream. A no-op
        // on the first listen. See #88.
        cancelMessageSubscriptions();
        final Stream<GraphQLSocketMessage> dataErrorComplete = _messages.where(
          (GraphQLSocketMessage message) {
            if (message is SubscriptionData) {
              return message.id == id;
            }

            if (message is SubscriptionNext) {
              return message.id == id;
            }

            if (message is SubscriptionError) {
              return message.id == id;
            }

            if (message is SubscriptionComplete) {
              return message.id == id;
            }

            return false;
          },
        ).takeWhile((_) => (!response.isClosed && !_wasDisposed));

        final Stream<GraphQLSocketMessage> subscriptionComplete = addTimeout
            ? dataErrorComplete
                .where((message) => message is SubscriptionComplete)
                .take(1)
                .timeout(
                config.queryAndMutationTimeout!,
                onTimeout: (EventSink<GraphQLSocketMessage> event) {
                  response.addError(TimeoutException('Request timed out.'));
                  event.close();
                  response.close();
                },
              )
            : dataErrorComplete
                .where((message) => message is SubscriptionComplete)
                .take(1);

        // A single dispatcher for every inbound message of this subscription.
        // The previous four independent `.listen` calls were never cancelled in
        // `response.onCancel`, leaking one listener per subscription per
        // connection until the next inbound message or socket close. #88
        messageSub = dataErrorComplete.listen(
          (message) {
            switch (message) {
              case SubscriptionData() || SubscriptionNext():
                response.add(parse(message.toJson()));
              case SubscriptionError():
                // Surface the error and tear the subscription down: without
                // the close the listeners hang until timeout (or forever for
                // subscriptions) and the message subscriptions stay attached
                // to the socket.
                response.addError(message);
                cancelMessageSubscriptions();
                response.close();
              case SubscriptionComplete():
                cancelMessageSubscriptions();
                response.close();
            }
          },
          onDone: () {
            final tracked = messageSub;
            if (tracked != null) _messageSubscribers.remove(tracked);
          },
          onError: (Object error, StackTrace stackTrace) {
            final tracked = messageSub;
            if (tracked != null) _messageSubscribers.remove(tracked);
          },
        );
        _messageSubscribers.add(messageSub!);

        timeoutSub = subscriptionComplete.listen(
          (_) => response.close(),
          onDone: () {
            final tracked = timeoutSub;
            if (tracked != null) _messageSubscribers.remove(tracked);
            if (!config.autoReconnect) {
              response.close();
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            final tracked = timeoutSub;
            if (tracked != null) _messageSubscribers.remove(tracked);
            if (!config.autoReconnect) {
              response.close();
            }
          },
        );
        _messageSubscribers.add(timeoutSub!);

        if (!_subscriptionInitializers[id]!.hasBeenTriggered) {
          // Claim the slot before awaiting: the async serialization below
          // must not race a second connected-state event into a duplicate
          // start message.
          _subscriptionInitializers[id]!.hasBeenTriggered = true;
          // The socket identity acts as a connection epoch: a disconnect
          // while the serialization below is in flight (a Cognito refresh
          // can take hundreds of ms) resets the initializer and re-triggers
          // it on the new connection, so this resumed attempt must not also
          // write a second start with the same id.
          final channelAtClaim = socketChannel;
          try {
            final serialized = await serializeRequest(payload);
            GraphQLSocketMessage operation;
            if (protocol == GraphQLProtocol.graphqlTransportWs) {
              operation = SubscribeOperation(
                id,
                serialized,
              );
            } else {
              operation = StartOperation(
                id,
                serialized,
              );
            }
            // A connection-state check is not enough here: by resume time
            // the replacement connection is connected again, which is why
            // _write's own check does not already prevent the duplicate. The
            // initializer slot and the response's liveness are the real guards:
            // if the response was cancelled while this serialization was in
            // flight, the initializer is gone and the response closed, so an
            // orphan start/subscribe must not be written. See #88.
            if (identical(socketChannel, channelAtClaim) &&
                _subscriptionInitializers.containsKey(id) &&
                !response.isClosed) {
              _write(operation);
            }
            // else: the connection was replaced mid-serialization; the
            // re-triggered initializer sends it with fresh auth.
          } catch (e, stackTrace) {
            // A failing serialization (e.g. an authorization provider that
            // cannot produce a token) must surface on the response stream
            // instead of vanishing into the zone. The stream is deliberately
            // left open afterwards: a later reconnect resets the initializer
            // and retries with fresh auth, so a transient refresh failure is
            // recoverable. Closing here would make the failure terminal.
            response.addError(e, stackTrace);
          }
        }
      });
    };

    response.onListen = onListen;

    response.onCancel = () {
      _subscriptionInitializers.remove(id);

      sub?.cancel();
      // Tear down this subscription's message dispatchers immediately: the
      // leaked listeners would otherwise stay attached to the socket until the
      // next inbound message or socket close, multiplying on every reconnect.
      // See #88.
      cancelMessageSubscriptions();
      // AppSync unregisters a subscription with a stop message, exactly like
      // the legacy graphql-ws protocol.
      if ((protocol == GraphQLProtocol.graphqlWs || _isAppSync) &&
          _connectionStateController.value == SocketConnectionState.connected &&
          socketChannel != null) {
        _write(StopOperation(id));
      } else if (protocol == GraphQLProtocol.graphqlTransportWs &&
          _connectionStateController.value == SocketConnectionState.connected &&
          socketChannel != null) {
        _write(SubscriptionComplete(id));
      }
    };

    _subscriptionInitializers[id] = SubscriptionListener(onListen, false);

    return response.stream;
  }

  /// These streams will emit done events when the current socket is done.
  /// A stream that emits the last value of the connection state upon subscription.
  Stream<SocketConnectionState> get connectionState =>
      _connectionStateController.stream;
}

void _defaultOnStreamError(Object error, StackTrace st) {
  print('[SocketClient] message stream encountered error: $error\n'
      'stacktrace:\n${st.toString()}');
}

class GraphQLWebSocketChannel extends StreamChannelMixin<dynamic>
    implements WebSocketChannel {
  GraphQLWebSocketChannel(this._webSocket)
      : stream = _webSocket.stream.asBroadcastStream();

  WebSocketChannel _webSocket;

  Stream<dynamic> stream;
  Stream<GraphQLSocketMessage>? _messages;

  /// Stream of messages from the endpoint parsed as GraphQLSocketMessages
  Stream<GraphQLSocketMessage> get messages {
    if (_messages == null)
      _messages = stream.map((event) {
        return GraphQLSocketMessage.parse(event);
      }).asBroadcastStream();

    return _messages!;
  }

  String? get protocol => _webSocket.protocol;

  int? get closeCode => _webSocket.closeCode;

  String? get closeReason => _webSocket.closeReason;

  Future<void> get ready => _webSocket.ready;

  @override
  WebSocketSink get sink => _webSocket.sink;
}

extension GraphQLGetter on WebSocketChannel {
  /// Returns a wrapper that has safety and convenience features for graphql
  GraphQLWebSocketChannel forGraphQL() => this is GraphQLWebSocketChannel
      ? this as GraphQLWebSocketChannel
      : GraphQLWebSocketChannel(this);
}
