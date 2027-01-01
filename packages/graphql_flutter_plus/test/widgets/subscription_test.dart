import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';

// The Material widgets are the point of these tests; the deprecation of
// `package:flutter/material.dart` (Flutter 3.47.0+) is an SDK-wide migration that
// is out of scope for a 5.x patch release.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel, MethodCall;
import 'package:flutter_test/flutter_test.dart';

import 'package:graphql_flutter_plus/graphql_flutter_plus.dart';
import 'package:http/http.dart' as http;
import 'package:mockito/mockito.dart';

class MockHttpClient extends Mock implements http.Client {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest? request) =>
      super.noSuchMethod(
        Invocation.method(#send, [request]),
        returnValue: Future.value(
          http.StreamedResponse(
            Stream.fromIterable(const [<int>[]]),
            500,
          ),
        ),
      ) as Future<http.StreamedResponse>;
}

final query = gql("""
  subscription Foo {
    foo
  }
""");

/// https://flutter.dev/docs/cookbook/persistence/reading-writing-files#testing
Future<void> mockApplicationDocumentsDirectory() async {
  // Create a temporary directory.
  final directory = await Directory.systemTemp.createTemp();
  final handler = (MethodCall methodCall) async {
    // If you're getting the apps documents directory, return the path to the
    // temp directory on the test environment instead.
    if (methodCall.method == 'getApplicationDocumentsDirectory') {
      return directory.path;
    }
    return null;
  };

  // Mock out the MethodChannel for the path_provider plugin.
  final channel = MethodChannel('plugins.flutter.io/path_provider');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, handler);
  final channel_osx = MethodChannel('plugins.flutter.io/path_provider_macos');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel_osx, handler);
}

class Page extends StatelessWidget {
  Page({
    Key? key,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Subscription(
      options: SubscriptionOptions(
        document: query,
      ),
      builder: (QueryResult result, {Refetch? refetch, FetchMore? fetchMore}) =>
          Container(),
    );
  }
}

void main() {
  setUpAll(() async {
    await mockApplicationDocumentsDirectory();
    await initHiveForFlutter();
  });

  group('Subscription', () {
    late MockHttpClient mockHttpClient;
    HttpLink httpLink;
    ValueNotifier<GraphQLClient>? client;

    setUp(() async {
      mockHttpClient = MockHttpClient();
      httpLink = HttpLink(
        'https://unused/graphql',
        httpClient: mockHttpClient,
      );
      client = ValueNotifier(
        GraphQLClient(
          cache: GraphQLCache(store: await HiveStore.open()),
          link: httpLink,
        ),
      );
    });

    testWidgets('works', (WidgetTester tester) async {
      final page = Page();

      await tester.pumpWidget(GraphQLProvider(
        client: client,
        child: page,
      ));

      verify(
        mockHttpClient.send(
          argThat(isA<http.Request>()
              .having((request) => request.method, "method", "POST")
              .having((request) => request.headers, "headers", isNotNull)
              .having((request) => request.body, "body", isNotNull)
              .having(
                (request) => request.url,
                "expected endpoint",
                Uri.parse('https://unused/graphql'),
              )),
        ),
      ).called(1);
      await tester.pump();
      verifyNoMoreInteractions(mockHttpClient);
    });
  });

  group('Subscription reconnection', () {
    late EventHttpClient eventClient;
    late HttpLink eventLink;
    late ValueNotifier<GraphQLClient> notifier;
    late FakeConnectivity fakeConnectivity;

    SubscriptionOptions<Map<String, dynamic>> buildOptions() =>
        SubscriptionOptions<Map<String, dynamic>>(document: query);

    Future<void> pumpSubscription(
      WidgetTester tester,
      OnSubscriptionResult<Map<String, dynamic>>? onResult, {
      required SubscriptionOptions<Map<String, dynamic>> options,
    }) async {
      await tester.pumpWidget(GraphQLProvider(
        client: notifier,
        child: LivePage(options: options, onSubscriptionResult: onResult),
      ));
      await tester.pumpAndSettle();
    }

    setUp(() async {
      eventClient = EventHttpClient();
      eventLink = HttpLink('https://unused/graphql', httpClient: eventClient);
      notifier = ValueNotifier(GraphQLClient(
        cache: GraphQLCache(store: await HiveStore.open()),
        link: eventLink,
      ));
      fakeConnectivity = FakeConnectivity();
    });

    tearDown(() async {
      fakeConnectivity.dispose();
      notifier.dispose();
    });

    testWidgets('probe: the initial subscription delivers its first event',
        (tester) async {
      await pumpSubscription(tester, null, options: buildOptions());
      expect(find.text('event-1'), findsOneWidget);
    });

    testWidgets(
        're-subscribes when only onSubscriptionResult changes and '
        'calls the new callback', (tester) async {
      final callsA = <String>[];
      final callsB = <String>[];
      final options = buildOptions();

      await pumpSubscription(tester, (result, client) {
        callsA.add((result.data?['foo'] as String?) ?? '');
      }, options: options);
      expect(callsA, ['event-1']);

      await tester.pumpWidget(GraphQLProvider(
        client: notifier,
        child: LivePage(
          options: options,
          onSubscriptionResult: (result, client) {
            callsB.add((result.data?['foo'] as String?) ?? '');
          },
        ),
      ));
      await tester.pumpAndSettle();

      expect(callsB, contains('event-2'),
          reason: 'didUpdateHook must re-subscribe when onSubscriptionResult '
              'changes, and the new callback must receive the new stream events');
    });

    testWidgets(
        'rebuilds and shows the new stream after offline to online '
        'connectivity change', (tester) async {
      await pumpSubscription(tester, null, options: buildOptions());
      expect(find.text('event-1'), findsOneWidget);

      fakeConnectivity.emit([ConnectivityResult.none]);
      await tester.pump();
      fakeConnectivity.emit([ConnectivityResult.wifi]);
      await tester.pumpAndSettle();

      expect(find.text('event-2'), findsOneWidget,
          reason: '_onNetworkChange must setState/rebuild so build() returns '
              'the new stream after a connectivity transition');
    });
  });
}

/// Controllable HTTP mock: every request returns a `200` with one subscription
/// event carrying an incrementing id, and counts the requests. Exercises the
/// real HttpLink transport and parsing — the transport is not what is under
/// test, the hook's rebuild logic is.
class EventHttpClient extends Mock implements http.Client {
  int requestCount = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final id = ++requestCount;
    return http.StreamedResponse(
      Stream<List<int>>.value(
        utf8.encode('{"data":{"foo":"event-$id"}}'),
      ),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }
}

/// Deterministic connectivity seam: replaces the platform implementation
/// (which on Linux talks to NetworkManager over D-Bus and cannot be driven
/// from a widget test) with a fake whose stream the test drives.
class FakeConnectivity {
  FakeConnectivity() {
    _original = ConnectivityPlatform.instance;
    _platform = _FakeConnectivityPlatform();
    ConnectivityPlatform.instance = _platform;
  }

  static ConnectivityPlatform? _original;
  late final _FakeConnectivityPlatform _platform;

  void emit(List<ConnectivityResult> results) => _platform.emit(results);

  void dispose() {
    ConnectivityPlatform.instance = _original!;
    _platform.dispose();
  }
}

class _FakeConnectivityPlatform extends ConnectivityPlatform {
  final _controller = StreamController<List<ConnectivityResult>>.broadcast();

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      _controller.stream;

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async =>
      [ConnectivityResult.none];

  void emit(List<ConnectivityResult> results) => _controller.add(results);

  void dispose() => _controller.close();
}

class LivePage extends StatelessWidget {
  LivePage({required this.options, this.onSubscriptionResult});

  final SubscriptionOptions<Map<String, dynamic>> options;
  final OnSubscriptionResult<Map<String, dynamic>>? onSubscriptionResult;

  @override
  Widget build(BuildContext context) {
    return Subscription<Map<String, dynamic>>(
      options: options,
      onSubscriptionResult: onSubscriptionResult,
      builder: (QueryResult<Map<String, dynamic>> result,
          {Refetch? refetch, FetchMore? fetchMore}) {
        final foo = result.data?['foo'];
        return Directionality(
          textDirection: TextDirection.ltr,
          child: Text(foo?.toString() ?? 'loading'),
        );
      },
    );
  }
}
