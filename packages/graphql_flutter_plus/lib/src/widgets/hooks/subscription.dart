import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:graphql_plus/graphql_plus.dart';
import 'package:graphql_flutter_plus/src/widgets/hooks/graphql_client.dart';

import '_connectivity_check_stub.dart'
    if (dart.library.io) '_connectivity_check_io.dart';

typedef OnSubscriptionResult<TParsed> = void Function(
  QueryResult<TParsed> subscriptionResult,
  GraphQLClient? client,
);

typedef SubscriptionBuilder<TParsed> = Widget Function(
    QueryResult<TParsed> result);

QueryResult<TParsed> useSubscription<TParsed>(
  SubscriptionOptions<TParsed> options, {
  OnSubscriptionResult<TParsed>? onSubscriptionResult,
}) {
  final client = useGraphQLClient();
  return useSubscriptionOnClient(
    client,
    options,
    onSubscriptionResult: onSubscriptionResult,
  );
}

QueryResult<TParsed> useSubscriptionOnClient<TParsed>(
  GraphQLClient client,
  SubscriptionOptions<TParsed> options, {
  OnSubscriptionResult<TParsed>? onSubscriptionResult,
}) {
  final stream = use(_SubscriptionHook(
    client: client,
    onSubscriptionResult: onSubscriptionResult,
    options: options,
  ));
  final snapshot = useStream(
    stream,
    initialData: options.optimisticResult != null
        ? QueryResult.optimistic(
            data: options.optimisticResult as Map<String, dynamic>?,
            options: options,
          )
        : QueryResult.loading(options: options),
  );
  return snapshot.data!;
}

class _SubscriptionHook<TParsed> extends Hook<Stream<QueryResult<TParsed>>> {
  final SubscriptionOptions<TParsed> options;
  final GraphQLClient client;
  final OnSubscriptionResult<TParsed>? onSubscriptionResult;
  _SubscriptionHook({
    required this.options,
    required this.client,
    required this.onSubscriptionResult,
  });
  @override
  HookState<Stream<QueryResult<TParsed>>, Hook<Stream<QueryResult<TParsed>>>>
      createState() {
    return _SubscriptionHookState();
  }
}

class _SubscriptionHookState<TParsed> extends HookState<
    Stream<QueryResult<TParsed>>, _SubscriptionHook<TParsed>> {
  late Stream<QueryResult<TParsed>> stream;

  bool _disposed = false;

  List<ConnectivityResult> _currentConnectivityResult = [
    ConnectivityResult.none
  ];
  StreamSubscription<List<ConnectivityResult>>? _networkSubscription;

  void _initSubscription() {
    final client = hook.client;
    stream = client.subscribe(hook.options);
    final onSubscriptionResult = hook.onSubscriptionResult;
    if (onSubscriptionResult != null) {
      stream = stream.map((result) {
        onSubscriptionResult(result, client);
        return result;
      });
    }
  }

  @override
  void initHook() {
    super.initHook();
    _initSubscription();
    _networkSubscription =
        Connectivity().onConnectivityChanged.listen(_onNetworkChange);
  }

  @override
  void didUpdateHook(_SubscriptionHook<TParsed> oldHook) {
    super.didUpdateHook(oldHook);

    if (hook.options != oldHook.options ||
        hook.client != oldHook.client ||
        hook.onSubscriptionResult != oldHook.onSubscriptionResult) {
      _initSubscription();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _networkSubscription?.cancel();
    super.dispose();
  }

  Future<void> _onNetworkChange(List<ConnectivityResult> results) async {
    //if from offline to online
    if (_currentConnectivityResult.contains(ConnectivityResult.none) &&
        (results.contains(ConnectivityResult.mobile) ||
            results.contains(ConnectivityResult.wifi) ||
            results.contains(ConnectivityResult.ethernet) ||
            results.contains(ConnectivityResult.vpn))) {
      _currentConnectivityResult = List.from(results, growable: false);

      // android connectivitystate cannot be trusted
      // validate with nslookup (web/other platforms: reachable by definition)
      final reachable = await hasReachableNetwork();
      if (!_disposed) {
        if (reachable) {
          // rebuild so build() returns the new stream; without setState the
          // widget would keep consuming the old subscription
          setState(_initSubscription);
        } else {
          _currentConnectivityResult = [ConnectivityResult.none];
        }
      }
    } else {
      _currentConnectivityResult = List.from(results, growable: false);
    }
  }

  @override
  Stream<QueryResult<TParsed>> build(BuildContext context) {
    return stream;
  }
}
