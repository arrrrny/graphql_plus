import 'package:flutter_test/flutter_test.dart';
// The Material widgets are the point of these tests; the deprecation of
// `package:flutter/material.dart` (Flutter 3.47.0+) is an SDK-wide migration that
// is out of scope for a 5.x patch release.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'package:graphql_flutter_plus/graphql_flutter_plus.dart';

void main() {
  group('GraphQLConsumer', () {
    testWidgets('raises assertion error because of lack of GraphQLProvider',
        (WidgetTester tester) async {
      await tester.pumpWidget(const GraphQLConsumer(builder: _b));
      expect(tester.takeException(), isAssertionError);
    });

    testWidgets('swapping GraphQLProvider.client detaches the old notifier and '
        'attaches the new one', (WidgetTester tester) async {
      final notifierA = _CountingNotifier(_newClient());
      final notifierB = _CountingNotifier(_newClient());

      var builds = 0;
      GraphQLClient? seen;

      Widget build(GraphQLClient client) {
        builds++;
        seen = client;
        return const Text('consumer');
      }

      await tester.pumpWidget(GraphQLProvider(
        client: notifierA,
        child: GraphQLConsumer(builder: build),
      ));
      expect(seen, notifierA.value);
      final afterMount = builds;

      // Swap the provider to a new client by rebuilding with a new notifier.
      await tester.pumpWidget(GraphQLProvider(
        client: notifierB,
        child: GraphQLConsumer(builder: build),
      ));
      expect(seen, notifierB.value);
      final afterSwap = builds;

      // Direct listener checks: the old notifier must be detached, the new one
      // attached — no masking through the inherited widget.
      expect(notifierA.listeners, 0,
          reason: 'old notifierA must be detached after the swap');
      expect(notifierB.listeners, greaterThan(0),
          reason: 'new notifierB must be attached after the swap');

      // Detach: mutating the OLD notifier must not rebuild the consumer.
      notifierA.value = _newClient();
      await tester.pump();
      expect(builds, afterSwap,
          reason: 'old notifierA must be detached after the swap');

      // Attach: mutating the NEW notifier must rebuild and surface the new client.
      final b2 = _newClient();
      notifierB.value = b2;
      await tester.pump();
      expect(builds, greaterThan(afterSwap),
          reason: 'new notifierB must be attached after the swap');
      expect(seen, b2);
    });
  });
}

GraphQLClient _newClient() => GraphQLClient(
      link: HttpLink('https://unused.test/graphql'),
      cache: GraphQLCache(),
    );

/// A [ValueNotifier] that counts live listeners, so detach/attach is asserted
/// directly instead of through inherited-widget rebuilds (which mask the old
/// listener's spurious rebuild).
class _CountingNotifier extends ValueNotifier<GraphQLClient> {
  _CountingNotifier(super.value);

  int listeners = 0;

  @override
  void addListener(VoidCallback listener) {
    listeners++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners--;
    super.removeListener(listener);
  }
}

Widget _b(_) => Container();
