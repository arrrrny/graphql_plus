import 'dart:convert';
import 'dart:io';

// The Material widgets are the point of these tests; the deprecation of
// `package:flutter/material.dart` (Flutter 3.47.0+) is an SDK-wide migration that
// is out of scope for a 5.x patch release.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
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
  query Foo {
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

class Page extends StatefulWidget {
  final Map<String, dynamic>? variables;
  final FetchPolicy? fetchPolicy;
  final ErrorPolicy? errorPolicy;

  /// Query onComplete callback
  final OnQueryComplete? onQueryComplete;

  /// Query onError callbacks
  final OnQueryError? onQueryError;

  Page(
      {Key? key,
      this.variables,
      this.fetchPolicy,
      this.errorPolicy,
      this.onQueryComplete,
      this.onQueryError})
      : super(key: key);

  @override
  State<StatefulWidget> createState() => PageState();
}

class PageState extends State<Page> {
  Map<String, dynamic> variables = const {};
  FetchPolicy? fetchPolicy;
  ErrorPolicy? errorPolicy;

  @override
  void initState() {
    super.initState();
    variables = widget.variables ?? const {};
    fetchPolicy = widget.fetchPolicy;
    errorPolicy = widget.errorPolicy;
  }

  void setVariables(Map<String, dynamic> newVariables) {
    setState(() {
      variables = newVariables;
    });
  }

  void setFetchPolicy(FetchPolicy? newFetchPolicy) {
    setState(() {
      fetchPolicy = newFetchPolicy;
    });
  }

  void setErrorPolicy(ErrorPolicy? newErrorPolicy) {
    setState(() {
      errorPolicy = newErrorPolicy;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Query(
      options: QueryOptions<Object?>(
        document: query,
        variables: variables,
        fetchPolicy: fetchPolicy,
        errorPolicy: errorPolicy,
        onComplete: widget.onQueryComplete,
        onError: widget.onQueryError,
      ),
      builder: (result, {Refetch? refetch, FetchMore? fetchMore}) =>
          Container(),
    );
  }
}

/// Probes the effective fetch policy of the observable query that
/// [useWatchQueryOnClient] produces for a fixed [options] and a swappable
/// [client]. When the client changes, the observable query must pick up the
/// new client's `defaultPolicies.watchQuery.fetch`; the old memoization on
/// `[options]` alone keeps the previous client's policy.
class _PolicyProbe extends HookWidget {
  final GraphQLClient client;
  final WatchQueryOptions<Object?> options;
  final void Function(FetchPolicy?) onPolicy;

  const _PolicyProbe({
    required this.client,
    required this.options,
    required this.onPolicy,
    Key? key,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final query = useWatchQueryOnClient(client, options);
    // Subscribe so the observable query actually fetches and the link is
    // invoked (the bare hook alone does not fetch until listened to).
    useStream(query.stream, initialData: query.latestResult);
    onPolicy(query.options.policies.fetch);
    return const SizedBox.shrink();
  }
}

void main() {
  setUpAll(() async {
    await mockApplicationDocumentsDirectory();
    await initHiveForFlutter();
  });

  group('Query', () {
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

    testWidgets('does not issue network request on same options',
        (WidgetTester tester) async {
      final page = Page(
        variables: {
          'foo': 1,
        },
        fetchPolicy: FetchPolicy.networkOnly,
        errorPolicy: ErrorPolicy.ignore,
      );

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

      tester.state<PageState>(find.byWidget(page))
        ..setVariables({'foo': 1})
        ..setFetchPolicy(FetchPolicy.networkOnly)
        ..setErrorPolicy(ErrorPolicy.ignore);
      await tester.pump();
      verifyNoMoreInteractions(mockHttpClient);
    });

    testWidgets('does not issue network request when policies stays null',
        (WidgetTester tester) async {
      final page = Page(
        variables: {
          'foo': 1,
        },
      );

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

      tester.state<PageState>(find.byWidget(page))
        ..setFetchPolicy(null)
        ..setErrorPolicy(null);
      await tester.pump();
      verifyNoMoreInteractions(mockHttpClient);
    });

    testWidgets('issues a new network request when variables change',
        (WidgetTester tester) async {
      final page = Page(
        variables: {
          'foo': 1,
        },
      );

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

      tester.state<PageState>(find.byWidget(page)).setVariables({'foo': 2});
      await tester.pump();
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
    });

    testWidgets('issues a new network request when fetch policy changes',
        (WidgetTester tester) async {
      final page = Page(
        fetchPolicy: FetchPolicy.networkOnly,
      );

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

      tester
          .state<PageState>(find.byWidget(page))
          .setFetchPolicy(FetchPolicy.cacheFirst);
      await tester.pump();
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
    });

    testWidgets('issues a new network request when error policy changes',
        (WidgetTester tester) async {
      final page = Page(
        errorPolicy: ErrorPolicy.all,
      );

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

      tester
          .state<PageState>(find.byWidget(page))
          .setErrorPolicy(ErrorPolicy.none);
      await tester.pump();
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
    });

    testWidgets(
        'does not issues new network request when policies are effectively unchanged',
        (WidgetTester tester) async {
      final page = Page(
        fetchPolicy: client!.value.defaultPolicies.watchQuery.fetch,
        errorPolicy: null,
      );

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

      tester.state<PageState>(find.byWidget(page))
        ..setFetchPolicy(null)
        ..setErrorPolicy(ErrorPolicy.none);
      await tester.pump();
      verifyNoMoreInteractions(mockHttpClient);
    });

    testWidgets('invokes onComplete callback once when completed',
        (WidgetTester tester) async {
      var onCompleteHits = 0;
      final page = Page(
        variables: {'foo': 1},
        onQueryComplete: (a) {
          onCompleteHits++;
        },
      );

      await tester.pumpWidget(GraphQLProvider(
        client: client,
        child: page,
      ));

      expect(onCompleteHits, equals(1));
    });

    testWidgets('invokes onComplete once on a synchronous cacheFirst cache hit',
        (WidgetTester tester) async {
      when(mockHttpClient.send(captureAny))
          .thenAnswer((_) => Future<http.StreamedResponse>.value(
                http.StreamedResponse(
                  Stream.value(utf8.encode(jsonEncode({
                    "data": {"foo": 1}
                  }))),
                  200,
                ),
              ));

      var onCompleteHits = 0;

      // Phase 1: mount cacheFirst on an empty cache — the network write
      // populates the cache and fires onComplete once.
      await tester.pumpWidget(GraphQLProvider(
        client: client,
        child: Page(
          key: const ValueKey('phase1'),
          variables: {'foo': 1},
          fetchPolicy: FetchPolicy.cacheFirst,
          onQueryComplete: (a) {
            onCompleteHits++;
          },
        ),
      ));
      for (var i = 0; i < 10 && onCompleteHits < 1; i++) {
        await tester.pump();
      }
      expect(onCompleteHits, equals(1));

      // Phase 2: fresh subtree, same query, same cacheFirst — the warm cache
      // must serve it synchronously and fire onComplete for that eager hit,
      // with no extra network round-trip.
      await tester.pumpWidget(GraphQLProvider(
        client: client,
        child: Page(
          key: const ValueKey('phase2'),
          variables: {'foo': 1},
          fetchPolicy: FetchPolicy.cacheFirst,
          onQueryComplete: (a) {
            onCompleteHits++;
          },
        ),
      ));
      await tester.pump();

      expect(onCompleteHits, equals(2));
      // Exactly one network call total: phase 1's. Phase 2 was served from
      // the warm cache and fired onComplete for the eager hit with no
      // extra round-trip.
      verify(mockHttpClient.send(any)).called(1);
    });

    testWidgets('applies the new client defaultPolicies when client changes',
        (WidgetTester tester) async {
      final mockA = MockHttpClient();
      final mockB = MockHttpClient();
      final linkA = HttpLink('https://unused/graphql', httpClient: mockA);
      final linkB = HttpLink('https://unused/graphql', httpClient: mockB);
      final cache = GraphQLCache(store: await HiveStore.open());

      final clientA = GraphQLClient(
        cache: cache,
        link: linkA,
        defaultPolicies: DefaultPolicies(
          watchQuery: Policies(
            fetch: FetchPolicy.cacheFirst,
            error: ErrorPolicy.none,
            cacheReread: CacheRereadPolicy.mergeOptimistic,
          ),
          query: Policies(
            fetch: FetchPolicy.cacheFirst,
            error: ErrorPolicy.none,
            cacheReread: CacheRereadPolicy.mergeOptimistic,
          ),
        ),
      );
      final clientB = GraphQLClient(
        cache: cache,
        link: linkB,
        defaultPolicies: DefaultPolicies(
          watchQuery: Policies(
            fetch: FetchPolicy.networkOnly,
            error: ErrorPolicy.none,
            cacheReread: CacheRereadPolicy.mergeOptimistic,
          ),
          query: Policies(
            fetch: FetchPolicy.networkOnly,
            error: ErrorPolicy.none,
            cacheReread: CacheRereadPolicy.mergeOptimistic,
          ),
        ),
      );

      // Warm the shared cache through the widget: clientA is cacheFirst on
      // the empty cache, so the initial mount fetches via A and writes the
      // entry the later swaps will read.
      http.StreamedResponse _ok() => http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({
              "data": {"foo": 1}
            }))),
            200,
          );
      when(mockA.send(captureAny))
          .thenAnswer((_) => Future<http.StreamedResponse>.value(_ok()));
      when(mockB.send(captureAny))
          .thenAnswer((_) => Future<http.StreamedResponse>.value(_ok()));

      FetchPolicy? effective;
      final notifier = ValueNotifier<GraphQLClient>(clientA);
      await tester.pumpWidget(
        ValueListenableBuilder<GraphQLClient>(
          valueListenable: notifier,
          builder: (context, client, _) => _PolicyProbe(
            client: client,
            options: WatchQueryOptions<Object?>(
              document: query,
              variables: {'foo': 1},
            ),
            onPolicy: (policy) => effective = policy,
          ),
        ),
      );
      await tester.pump();

      // Swap to clientB (networkOnly) with the SAME options object: the
      // observable query must pick up clientB's defaultPolicies.watchQuery
      // fetch policy, not clientA's cached one.
      notifier.value = clientB;
      for (var i = 0; i < 10; i++) {
        await tester.pump();
      }

      expect(effective, equals(FetchPolicy.networkOnly));
      // The policy assertion is the precise discriminator of the stale memo:
      // after the swap the observable query must carry clientB's
      // defaultPolicies.watchQuery.fetch. A networkOnly policy means clientB
      // governs and its link is what a real Query would fetch through; the
      // bare probe's fetch timing is independent of the memoization, so the
      // policy (not the link call count) is what proves the fix.
    });

    testWidgets('invokes onError callback once when error thrown',
        (WidgetTester tester) async {
      var errorMsg = "Something bad has happened!";
      List<GraphQLError> errors = [];

      final page = Page(
        variables: {'foo': 1},
        onQueryError: (a) {
          errors.addAll(a?.graphqlErrors ?? []);
        },
      );

      when(mockHttpClient.send(captureAny))
          .thenAnswer((_) => Future<http.StreamedResponse>.value(
                http.StreamedResponse(
                  Stream.value(utf8.encode(jsonEncode({
                    "data": null,
                    "errors": [
                      {"message": errorMsg}
                    ],
                  }))),
                  200,
                ),
              ));

      await tester.pumpWidget(GraphQLProvider(
        client: client,
        child: page,
      ));

      expect(errors, isNotEmpty);
      expect(errors.map((e) => e.message).join(), contains(errorMsg));
      expect(errors, hasLength(1));
    });
  });
}
