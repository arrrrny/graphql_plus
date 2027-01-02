import 'dart:async';

import 'package:gql/language.dart' show parseString;
import 'package:gql_exec/gql_exec.dart' show Context, Request, Response;
import 'package:graphql_plus/graphql_plus.dart'
    show
        GraphQLClient,
        Operation,
        QueryResult,
        QueryResultSource,
        WatchQueryOptions;
import 'package:graphql_plus/src/cache/cache.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';

import '../helpers.dart' show MockLink, getTestCache;

Request _viewerRequest() => Request(
      operation: Operation(document: parseString(r'''
        query Viewer {
          viewer {
            __typename
            id
            name
          }
        }
      ''')),
      context: Context(),
    );

const _viewerData = <String, dynamic>{
  'viewer': {
    '__typename': 'User',
    'id': '1',
    'name': 'Ada',
  },
};

/// A cache whose clock is driven by hand, so expiry can be tested without
/// waiting for real time to pass.
class _FakeClock {
  _FakeClock([DateTime? start]) : now = start ?? DateTime.utc(2024, 1, 1);

  DateTime now;

  DateTime call() => now;

  void advance(Duration by) => now = now.add(by);
}

void main() {
  group('GraphQLCache TTL', () {
    test('defaultTtl expires entries once the TTL has elapsed', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(seconds: 30),
        clock: clock.call,
      );
      final request = _viewerRequest();

      cache.writeQuery(request, data: _viewerData);
      expect(cache.readQuery(request), isNotNull);

      clock.advance(const Duration(seconds: 29));
      expect(cache.readQuery(request), isNotNull);

      clock.advance(const Duration(seconds: 2));
      expect(cache.readQuery(request), isNull);
      // the expired entry is swept out of the store, not just hidden
      expect(cache.store.toMap(), isEmpty);
    });

    test('entries without a TTL never expire', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(store: InMemoryStore(), clock: clock.call);
      final request = _viewerRequest();

      cache.writeQuery(request, data: _viewerData);

      clock.advance(const Duration(days: 365));
      expect(cache.readQuery(request), isNotNull);
    });

    test('a write refreshes the expiry of an existing entry', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(seconds: 30),
        clock: clock.call,
      );
      final request = _viewerRequest();

      cache.writeQuery(request, data: _viewerData);
      clock.advance(const Duration(seconds: 20));
      cache.writeQuery(request, data: _viewerData);

      clock.advance(const Duration(seconds: 20));
      expect(cache.readQuery(request), isNotNull);

      clock.advance(const Duration(seconds: 11));
      expect(cache.readQuery(request), isNull);
    });

    test('typeTtl overrides the global default for one type', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(hours: 1),
        typeTtl: const {'User': Duration(seconds: 10)},
        clock: clock.call,
      );
      final request = _viewerRequest();

      cache.writeQuery(request, data: _viewerData);

      clock.advance(const Duration(seconds: 11));
      expect(cache.readQuery(request), isNull);
      expect(cache.store.toMap().containsKey('User:1'), isFalse);
    });

    test('setTtl overrides both typeTtl and defaultTtl for one entity', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(hours: 1),
        typeTtl: const {'User': Duration(hours: 1)},
        clock: clock.call,
      );

      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.setTtl('User:1', const Duration(seconds: 5));
      cache.writeNormalized('User:2', {'name': 'Grace'});

      clock.advance(const Duration(seconds: 6));
      expect(cache.readNormalized('User:1'), isNull);
      expect(cache.readNormalized('User:2'), isNotNull);
    });

    test('setTtl(null) drops a per-entity override', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(seconds: 10),
        clock: clock.call,
      );

      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.setTtl('User:1', const Duration(hours: 1));
      cache.setTtl('User:1', null);

      clock.advance(const Duration(seconds: 11));
      expect(cache.readNormalized('User:1'), isNull);
    });

    test('a write to an expired entity is not dropped by the sweep', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(seconds: 30),
        clock: clock.call,
      );

      cache.writeNormalized('User:1', {'name': 'Ada'});
      clock.advance(const Duration(seconds: 31));
      cache.writeNormalized('User:1', {'name': 'Grace'});

      // the expired entity is dropped before the merge, so the fresh write
      // is stored instead of being swept away right after the put
      expect(cache.store.toMap()['User:1'], {'name': 'Grace'});
      expect(cache.readNormalized('User:1'), {'name': 'Grace'});
    });

    test('a top-level read sweeps entities that nothing has read', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(seconds: 30),
        clock: clock.call,
      );

      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.writeNormalized('User:2', {'name': 'Grace'});
      clock.advance(const Duration(seconds: 31));

      // neither entity was ever read; the sweep on the next top-level read
      // is what reclaims them
      cache.readQuery(_viewerRequest());

      expect(cache.store.toMap(), isEmpty);
    });

    test('setTtl expires an entity cached before any TTL was configured', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        clock: clock.call,
      );

      // no defaultTtl, typeTtl, maxEntries or maxSizeBytes is configured, so
      // the entity has no bookkeeping until setTtl creates it
      cache.writeNormalized('User:1', {'name': 'Ada'});
      expect(cache.readNormalized('User:1'), {'name': 'Ada'});

      cache.setTtl('User:1', const Duration(seconds: 5));
      clock.advance(const Duration(seconds: 6));

      expect(cache.readNormalized('User:1'), isNull);
    });

    test('setTtl(null) clears the override and keeps the entity alive', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        clock: clock.call,
      );

      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.setTtl('User:1', const Duration(seconds: 5));
      clock.advance(const Duration(seconds: 3));
      // a null ttl removes the override, so the entity never expires
      cache.setTtl('User:1', null);

      clock.advance(const Duration(seconds: 4));
      expect(cache.readNormalized('User:1'), {'name': 'Ada'});
    });

    test(
        'setTtl on an absent key leaves it uncached but applies when written later',
        () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        clock: clock.call,
      );

      // no bogus entry and no store write for the absent key
      cache.setTtl('Missing:1', const Duration(seconds: 5));
      expect(cache.readNormalized('Missing:1'), isNull);
      expect(cache.store.toMap().containsKey('Missing:1'), isFalse);

      // the override still applies to a later write under the same id
      cache.writeNormalized('Missing:1', {'name': 'Ada'});
      clock.advance(const Duration(seconds: 6));
      expect(cache.readNormalized('Missing:1'), isNull);
    });
  });

  group('GraphQLCache seeding from a pre-populated store (issue #98)', () {
    test('seeds pre-existing entries into maxEntries on construction', () {
      final store = InMemoryStore({
        'User:1': {'__typename': 'User', 'id': '1', 'name': 'Ada'},
        'User:2': {'__typename': 'User', 'id': '2', 'name': 'Grace'},
        'User:3': {'__typename': 'User', 'id': '3', 'name': 'Alan'},
      });

      // before the fix the cache starts with empty bookkeeping and lets all
      // three pre-existing entries live past the limit
      final cache = GraphQLCache(store: store, maxEntries: 2);

      expect(store.toMap().length, 2);
      expect(cache.readNormalized('User:2'), isNotNull);
      expect(cache.readNormalized('User:3'), isNotNull);
    });

    test('pre-existing entries expire against defaultTtl from construction',
        () {
      final clock = _FakeClock();
      final store = InMemoryStore({
        'User:1': {'__typename': 'User', 'id': '1', 'name': 'Ada'},
        'User:2': {'__typename': 'User', 'id': '2', 'name': 'Grace'},
      });

      final cache = GraphQLCache(
        store: store,
        defaultTtl: const Duration(seconds: 10),
        clock: clock.call,
      );

      // seeded entries carry the construction clock, so they expire like any
      // other entry instead of living until evicted or forever
      clock.advance(const Duration(seconds: 11));
      expect(cache.readNormalized('User:1'), isNull);
      expect(cache.readNormalized('User:2'), isNull);
      expect(store.toMap(), isEmpty);
    });

    test('counts pre-existing entries toward maxSizeBytes on construction', () {
      final store = InMemoryStore({
        'User:1': {'name': 'aaaaaaaaaa'},
        'User:2': {'name': 'bbbbbbbbbb'},
        'User:3': {'name': 'cccccccccc'},
      });

      // three small entities (~21 bytes each) must not all survive a budget
      // that fits two (~42 bytes)
      final cache = GraphQLCache(store: store, maxSizeBytes: 45);

      expect(store.toMap().length, lessThan(3));
      for (final id in store.toMap().keys) {
        expect(cache.readNormalized(id), isNotNull);
      }
    });

    test(
        'a cache with no TTL or size limits leaves a populated store untouched',
        () {
      final clock = _FakeClock();
      final store = InMemoryStore({
        'User:1': {'name': 'Ada'},
        'User:2': {'name': 'Grace'},
      });

      // no defaultTtl/typeTtl/maxEntries/maxSizeBytes: construction must not
      // evict, expire or otherwise rewrite the pre-existing entries
      final cache = GraphQLCache(store: store, clock: clock.call);

      expect(store.toMap().keys, unorderedEquals(['User:1', 'User:2']));
      expect(cache.readNormalized('User:1'), {'name': 'Ada'});

      clock.advance(const Duration(days: 3650));
      expect(cache.readNormalized('User:1'), {'name': 'Ada'});
      expect(store.toMap().length, 2);
    });
  });

  group('GraphQLCache manual invalidation and eviction', () {
    test('evict removes a single entity', () {
      final cache = GraphQLCache(store: InMemoryStore());
      final request = _viewerRequest();

      cache.writeQuery(request, data: _viewerData);
      expect(cache.store.toMap(),
          containsPair('User:1', isA<Map<String, dynamic>>()));

      cache.evict('User:1');

      expect(cache.store.toMap().containsKey('User:1'), isFalse);
      expect(cache.readQuery(request), isNull);
    });

    test('evictAll(typeName:) only removes entities of that type', () {
      final cache = GraphQLCache(store: InMemoryStore());
      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.writeNormalized('User:2', {'name': 'Grace'});
      cache.writeNormalized('Post:1', {'title': 'Hello'});

      cache.evictAll(typeName: 'User');

      expect(cache.store.toMap().keys, unorderedEquals(['Post:1']));
    });

    test('evictAll() removes every entity', () {
      final cache = GraphQLCache(store: InMemoryStore());
      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.writeNormalized('Post:1', {'title': 'Hello'});

      cache.evictAll();

      expect(cache.store.toMap(), isEmpty);
    });

    test('invalidate drops the entity on the next read', () {
      final cache = GraphQLCache(store: InMemoryStore());
      final request = _viewerRequest();

      cache.writeQuery(request, data: _viewerData);
      cache.invalidate('User:1');
      // invalidation is lazy: the entry is still in the store until it is read
      expect(cache.store.toMap().containsKey('User:1'), isTrue);

      expect(cache.readQuery(request), isNull);
      expect(cache.store.toMap().containsKey('User:1'), isFalse);
    });

    test('clear empties the store and forgets its bookkeeping', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(seconds: 30),
        clock: clock.call,
      );

      cache.writeQuery(_viewerRequest(), data: _viewerData);
      cache.clear();

      expect(cache.store.toMap(), isEmpty);

      // the cache must not keep evicting against entries that no longer exist
      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.writeNormalized('User:2', {'name': 'Grace'});
      expect(cache.store.toMap().keys, unorderedEquals(['User:1', 'User:2']));
    });

    test('evicting an entity drops its TTL override', () {
      final clock = _FakeClock();
      final cache = GraphQLCache(
        store: InMemoryStore(),
        defaultTtl: const Duration(seconds: 30),
        clock: clock.call,
      );

      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.setTtl('User:1', const Duration(hours: 1));
      cache.evict('User:1');

      // the override belongs to the entity: the fresh write is aged by the
      // default TTL again, not by the stale per-entity override
      cache.writeNormalized('User:1', {'name': 'Grace'});
      clock.advance(const Duration(seconds: 31));
      expect(cache.readNormalized('User:1'), isNull);
    });
  });

  group('GraphQLCache size limits', () {
    test('maxEntries evicts the least recently used entry', () {
      final cache = GraphQLCache(store: InMemoryStore(), maxEntries: 2);

      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.writeNormalized('User:2', {'name': 'Grace'});
      cache.writeNormalized('User:3', {'name': 'Alan'});

      expect(cache.store.toMap().keys, unorderedEquals(['User:2', 'User:3']));
    });

    test('a read counts as a use for maxEntries eviction', () {
      final cache = GraphQLCache(store: InMemoryStore(), maxEntries: 2);

      cache.writeNormalized('User:1', {'name': 'Ada'});
      cache.writeNormalized('User:2', {'name': 'Grace'});
      expect(cache.readNormalized('User:1'), isNotNull);
      cache.writeNormalized('User:3', {'name': 'Alan'});

      expect(cache.store.toMap().keys, unorderedEquals(['User:1', 'User:3']));
    });

    test('maxSizeBytes evicts the least recently used entry', () {
      final cache = GraphQLCache(store: InMemoryStore(), maxSizeBytes: 24);

      cache.writeNormalized('User:1', {'name': 'aaaaaaaaaa'});
      cache.writeNormalized('User:2', {'name': 'bbbbbbbbbb'});

      expect(cache.store.toMap().keys, unorderedEquals(['User:2']));
    });

    test('maxSizeBytes accounts the merged entity, not the incoming fragment',
        () {
      final cache = GraphQLCache(store: InMemoryStore(), maxSizeBytes: 45);

      // typed <String, Object> so the write takes the deep-merge branch
      cache.writeNormalized('User:1', <String, Object>{'name': 'aaaaaaaaaa'});
      cache.writeNormalized('User:2', <String, Object>{'name': 'bbbbbbbbbb'});
      expect(cache.store.toMap().keys, unorderedEquals(['User:1', 'User:2']));

      // the fragment alone is 20 bytes, but merged into User:1 the stored
      // entity is 40 — the budget is enforced against the stored size
      cache.writeNormalized('User:1', <String, Object>{'age': 'cccccccccc'});

      expect(cache.store.toMap().keys, unorderedEquals(['User:1']));
    });

    test('maxSizeBytes counts UTF-8 bytes, not UTF-16 code units', () {
      final cache = GraphQLCache(store: InMemoryStore(), maxSizeBytes: 50);

      // 12 'ş' are 12 UTF-16 code units but 24 UTF-8 bytes, so the entity
      // is 35 bytes on the wire, not 21
      cache.writeNormalized('User:1', {'name': 'şşşşşşşşşşşş'});
      cache.writeNormalized('User:2', {'name': 'aaaaaaaaaa'});

      expect(cache.store.toMap().keys, unorderedEquals(['User:2']));
    });

    test('invalidate keeps the size budget honest for an untracked entry', () {
      final cache = GraphQLCache(store: InMemoryStore(), maxSizeBytes: 24);

      // a write straight to the store bypasses the cache, so the entry has no
      // bookkeeping until it is invalidated
      cache.store.put('User:9', {'name': 'zzzzzzzzzz'});
      cache.invalidate('User:9');
      expect(cache.readNormalized('User:9'), isNull);

      cache.writeNormalized('User:1', {'name': 'aaaaaaaaaa'});
      cache.writeNormalized('User:2', {'name': 'bbbbbbbbbb'});

      expect(cache.store.toMap().keys, unorderedEquals(['User:2']));
    });
  });

  group('GraphQLCache constructor validation', () {
    test('non-positive limits throw in release builds too', () {
      // validated in the constructor body, not with `assert`, so the check
      // survives AOT — a negative maxEntries would hang _enforceLimits
      expect(
        () => GraphQLCache(store: InMemoryStore(), maxEntries: 0),
        throwsArgumentError,
      );
      expect(
        () => GraphQLCache(store: InMemoryStore(), maxEntries: -1),
        throwsArgumentError,
      );
      expect(
        () => GraphQLCache(store: InMemoryStore(), maxSizeBytes: 0),
        throwsArgumentError,
      );
    });
  });

  // --- Rebroadcast on eviction / invalidation / expiry (issue #80) ---
  //
  // `_cachedDataHasChangedForAsync` used to return false whenever the cache read
  // came back null, so a query that HAD data was never rebroadcast after
  // evict()/invalidate()/expiry and watchers never saw the `data == null`
  // result. Each test drives the real cache and a real watched ObservableQuery.

  /// Waits until [events] holds an element matching [where]. Broadcast-stream
  /// delivery is asynchronous relative to the code that triggers it, so the
  /// listener is polled (with a bounded wait) rather than assumed synchronous.
  Future<void> _waitForEvent(
    List<QueryResult<String?>> events,
    bool Function(QueryResult<String?>) where, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      if (events.where(where).isNotEmpty) return;
      if (DateTime.now().isAfter(deadline)) {
        fail(
          'timed out waiting for a matching event; saw: '
          '${events.map((e) => '${e.source}/${e.data == null ? 'null' : 'data'}').join(', ')}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// Matcher for the rebroadcast null: the cache-sourced `data == null` result
  /// that a rebroadcast emits. (The initial loading event is also null-data but
  /// sourced `loading`, so the source pins the rebroadcast.)
  bool _isRebroadcastNull(QueryResult<String?> e) =>
      e.data == null && e.source == QueryResultSource.cache;

  test('evict notifies a watching query with one null rebroadcast', () async {
    final link = MockLink();
    final client = GraphQLClient(cache: getTestCache(), link: link);
    when(link.request(any)).thenAnswer(
      (_) => Stream.fromIterable([Response(data: _viewerData, response: {})]),
    );

    final observable = client.watchQuery(
      WatchQueryOptions<String?>(
        document: parseString('''
          query Viewer {
            viewer {
              __typename
              id
              name
            }
          }
        '''),
        fetchResults: true,
      ),
    );

    final events = <QueryResult<String?>>[];
    final sub = observable.stream.listen(events.add);
    addTearDown(sub.cancel);

    // the initial fetch lands in the cache and on the stream
    await _waitForEvent(events, (e) => e.data != null);
    expect(events.last.data, isNotNull);

    client.cache.evict('User:1');
    await client.queryManager.maybeRebroadcastQueriesAsync();

    // exactly one rebroadcast, carrying data == null from the cache
    await _waitForEvent(events, _isRebroadcastNull);
    expect(events.where(_isRebroadcastNull), hasLength(1));
  });

  test('a forced rebroadcast after the null does not duplicate it', () async {
    final link = MockLink();
    final client = GraphQLClient(cache: getTestCache(), link: link);
    when(link.request(any)).thenAnswer(
      (_) => Stream.fromIterable([Response(data: _viewerData, response: {})]),
    );

    final observable = client.watchQuery(
      WatchQueryOptions<String?>(
        document: parseString('''
          query Viewer {
            viewer {
              __typename
              id
              name
            }
          }
        '''),
        fetchResults: true,
      ),
    );

    final events = <QueryResult<String?>>[];
    final sub = observable.stream.listen(events.add);
    addTearDown(sub.cancel);

    await _waitForEvent(events, (e) => e.data != null);
    client.cache.evict('User:1');
    await client.queryManager.maybeRebroadcastQueriesAsync();
    await _waitForEvent(events, _isRebroadcastNull);
    expect(events.where(_isRebroadcastNull), hasLength(1));

    // bypass the broadcast flag, but the fixed guard
    // (latestResult.data == null => no change) must suppress the duplicate null
    await client.queryManager.maybeRebroadcastQueriesAsync(force: true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(events.where(_isRebroadcastNull), hasLength(1));
  });

  test('TTL expiry drives a single null rebroadcast', () async {
    final clock = _FakeClock();
    final cache = GraphQLCache(
      store: InMemoryStore(),
      defaultTtl: const Duration(seconds: 30),
      clock: clock.call,
      partialDataPolicy: PartialDataCachePolicy.reject,
    );
    final link = MockLink();
    final client = GraphQLClient(cache: cache, link: link);
    when(link.request(any)).thenAnswer(
      (_) => Stream.fromIterable([Response(data: _viewerData, response: {})]),
    );

    final observable = client.watchQuery(
      WatchQueryOptions<String?>(
        document: parseString('''
          query Viewer {
            viewer {
              __typename
              id
              name
            }
          }
        '''),
        fetchResults: true,
      ),
    );

    final events = <QueryResult<String?>>[];
    final sub = observable.stream.listen(events.add);
    addTearDown(sub.cancel);

    await _waitForEvent(events, (e) => e.data != null);
    expect(events.last.data, isNotNull);

    // let the entity's TTL elapse; the sweep drops it on the next read
    clock.advance(const Duration(seconds: 31));
    // TTL expiry does not set cache.broadcastRequested (pre-existing, out of
    // scope), so the rebroadcast is driven with force: true; the fixed
    // _cachedDataHasChangedForAsync then emits the single null.
    await client.queryManager.maybeRebroadcastQueriesAsync(force: true);

    await _waitForEvent(events, _isRebroadcastNull);
    expect(events.where(_isRebroadcastNull), hasLength(1));

    // and no duplicate on a further forced rebroadcast
    await client.queryManager.maybeRebroadcastQueriesAsync(force: true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(events.where(_isRebroadcastNull), hasLength(1));
  });
}
