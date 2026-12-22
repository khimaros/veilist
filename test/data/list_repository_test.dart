import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:veilist/data/list_network.dart';
import 'package:veilist/data/list_repository.dart';
import 'package:veilist/data/list_store.dart';
import 'package:veilist/data/share_link.dart';
import 'package:veilist/models/item_state.dart';

import '../fakes/fake_backend.dart';

ListRepository make(FakeDht dht, {ListStore? store}) => ListRepository(
  store: store ?? FakeListStore(),
  network: FakeListNetwork(dht),
);

// records which subkey each write went to, so a test can see the repository
// refresh a record rather than only read it.
class WriteRecordingNetwork extends FakeListNetwork {
  WriteRecordingNetwork(super.dht);

  final List<({String key, int member})> writes = [];

  @override
  Future<String?> writeDoc(String recordKey, int memberIndex, String json) {
    writes.add((key: recordKey, member: memberIndex));
    return super.writeDoc(recordKey, memberIndex, json);
  }
}

// counts opens and reads per record, and holds each open until released, so a
// test can see how many records the foreground sync has in flight at once and
// what a change arriving mid-sync does.
class GatedOpenNetwork extends FakeListNetwork {
  GatedOpenNetwork(super.dht);

  final Map<String, int> opens = {};
  final Map<String, int> closes = {};
  final Map<String, int> reads = {};
  final Map<String, int> forcedReads = {};
  Completer<void>? gate;

  /// how many opens throw, like a veilid lookup that came back empty.
  int failOpens = 0;

  @override
  Future<int> openRecord(String recordKey, {required String writer}) async {
    opens.update(recordKey, (n) => n + 1, ifAbsent: () => 1);
    await gate?.future;
    if (failOpens > 0) {
      failOpens--;
      throw StateError('KeyNotFound');
    }
    return super.openRecord(recordKey, writer: writer);
  }

  @override
  Future<void> closeRecord(String recordKey) {
    closes.update(recordKey, (n) => n + 1, ifAbsent: () => 1);
    return super.closeRecord(recordKey);
  }

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) {
    reads.update(recordKey, (n) => n + 1, ifAbsent: () => 1);
    if (forceRefresh) {
      forcedReads.update(recordKey, (n) => n + 1, ifAbsent: () => 1);
    }
    return super.readDocs(
      recordKey,
      memberCount,
      forceRefresh: forceRefresh,
      verifyHeld: verifyHeld,
      onProgress: onProgress,
    );
  }
}

// let broadcast change events flush to watchers.
Future<void> settle() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  test('create adds an owned list to the roster', () async {
    final repo = make(FakeDht());
    await repo.load();
    final list = await repo.createList('groceries');
    expect(repo.lists.length, 1);
    expect(list.isOwner, isTrue);
    expect(list.title, 'groceries');
    expect(list.memberIndex, 0);
  });

  test('a saved roster reloads across a restart', () async {
    final dht = FakeDht();
    final store = FakeListStore();
    final first = make(dht, store: store);
    await first.load();
    await first.createList('persists');

    final restarted = make(dht, store: store);
    await restarted.load();
    expect(restarted.lists.single.title, 'persists');
  });

  test('delete removes the list from the roster and store', () async {
    final dht = FakeDht();
    final store = FakeListStore();
    final repo = make(dht, store: store);
    await repo.load();
    final list = await repo.createList('temp');
    await repo.deleteList(list);
    expect(repo.lists, isEmpty);

    final reloaded = make(dht, store: store);
    await reloaded.load();
    expect(reloaded.lists, isEmpty);
  });

  test('sharing allocates a distinct member slot per invite', () async {
    final repo = make(FakeDht());
    await repo.load();
    final list = await repo.createList('party');
    final a = await repo.shareList(list);
    final b = await repo.shareList(list);
    expect(a.memberIndex, isNot(list.memberIndex));
    expect(a.memberIndex, isNot(b.memberIndex)); // each invite is attributable
  });

  test('alice shares, bob joins, and edits converge both ways', () async {
    final dht = FakeDht();
    final alice = make(dht);
    final bob = make(dht);
    await alice.load();
    await bob.load();

    final aliceList = await alice.createList('trip');
    final link = await alice.shareList(aliceList);
    final bobList = await bob.joinList(link);
    expect(bobList.title, 'trip'); // bob sees the shared title
    expect(bobList.memberIndex, isNot(aliceList.memberIndex));

    final aliceOpen = alice.open(aliceList);
    final bobOpen = bob.open(bobList);
    await aliceOpen.open();
    await bobOpen.open();

    // alice adds an item; bob receives it over the (fake) watch.
    await aliceOpen.addItem('pack bags');
    await settle();
    expect(bobOpen.items.map((i) => i.text), contains('pack bags'));

    // bob ticks the item off; alice sees the change.
    await bobOpen.toggleState(bobOpen.items.first.id);
    await settle();
    expect(aliceOpen.items.single.state, ItemState.complete);

    // both actors converged to the same single item in the same state.
    expect(aliceOpen.items.length, bobOpen.items.length);
    expect(bobOpen.items.single.state, ItemState.complete);

    aliceOpen.dispose();
    bobOpen.dispose();
  });

  test('a later editor wins on a shared field (last-writer-wins)', () async {
    final dht = FakeDht();
    final alice = make(dht);
    final bob = make(dht);
    await alice.load();
    await bob.load();
    final list = await alice.createList('notes');
    final bobList = await bob.joinList(await alice.shareList(list));

    final a = alice.open(list);
    final b = bob.open(bobList);
    await a.open();
    await b.open();

    await a.addItem('draft');
    await settle();
    final id = b.items.single.id;

    // bob renames after alice; bob's text wins for everyone.
    await a.setText(id, 'alice version');
    await settle();
    await b.setText(id, 'bob version');
    await settle();
    expect(a.items.single.text, 'bob version');
    expect(b.items.single.text, 'bob version');

    a.dispose();
    b.dispose();
  });

  // two members editing while apart (offline) must merge non-destructively when
  // they reconnect: every non-conflicting change has to survive.
  test(
    'items added by two members while apart all survive the merge',
    () async {
      final dht = FakeDht();
      final alice = make(dht);
      final bob = make(dht);
      await alice.load();
      await bob.load();
      final list = await alice.createList('trip');
      final bobList = await bob.joinList(await alice.shareList(list));
      final a = alice.open(list);
      final b = bob.open(bobList);
      await a.open();
      await b.open();

      // each adds an item without seeing the other's write first.
      await a.addItem('passport');
      await b.addItem('sunscreen');
      await settle();

      // neither add is lost: both members converge on both items.
      expect(
        a.items.map((i) => i.text),
        containsAll(['passport', 'sunscreen']),
      );
      expect(
        b.items.map((i) => i.text),
        containsAll(['passport', 'sunscreen']),
      );
      expect(a.items.length, 2);
      expect(b.items.length, 2);

      a.dispose();
      b.dispose();
    },
  );

  test(
    'concurrent edits to different fields of one item both survive',
    () async {
      final dht = FakeDht();
      final alice = make(dht);
      final bob = make(dht);
      await alice.load();
      await bob.load();
      final list = await alice.createList('trip');
      final bobList = await bob.joinList(await alice.shareList(list));
      final a = alice.open(list);
      final b = bob.open(bobList);
      await a.open();
      await b.open();
      await a.addItem('bags');
      await settle();
      final id = b.items.single.id;

      // alice renames the item while bob marks it blocked from the state
      // picker, independently.
      await a.setText(id, 'carry-on');
      await b.setItemState(id, ItemState.blocked);
      await settle();

      // per-field last-writer-wins: alice's text and bob's state each win their
      // own field, so neither edit clobbers the other.
      for (final open in [a, b]) {
        final item = open.items.single;
        expect(item.text, 'carry-on');
        expect(item.state, ItemState.blocked);
      }

      a.dispose();
      b.dispose();
    },
  );

  // foreground sync keeps the whole roster current: a peer's change to a list
  // reaches this device even though it never opened that list's detail page.
  test('foreground sync updates the roster without opening the list', () async {
    final dht = FakeDht();
    final alice = make(dht);
    final bob = make(dht);
    await alice.load();
    await bob.load();

    final list = await alice.createList('old name');
    await bob.joinList(await alice.shareList(list));
    expect(bob.lists.single.title, 'old name');

    await bob.startForegroundSync();

    // alice renames; bob must reflect it without opening the list.
    final a = alice.open(list);
    await a.open();
    await settle();
    await a.setTitle('new name');
    await settle();
    await settle();

    expect(bob.lists.single.title, 'new name');

    a.dispose();
    await bob.stopForegroundSync();
  });

  test(
    'a created list is local until shared: instant, editable, no dht',
    () async {
      final dht = FakeDht();
      final repo = make(dht);
      await repo.load();
      final list = await repo.createList('secret');
      // local-only: a placeholder key and nothing published.
      expect(list.published, isFalse);
      expect(list.recordKey.startsWith('local:'), isTrue);
      // editable immediately, with no network involved.
      final open = repo.open(list);
      await open.open();
      await settle();
      await open.addItem('buy milk');
      await settle();
      expect(open.items.map((i) => i.text), ['buy milk']);
      open.dispose();
      // the local edit persists across a reopen.
      final reopened = repo.open(list);
      await reopened.open();
      await settle();
      expect(reopened.items.map((i) => i.text), ['buy milk']);
      reopened.dispose();
    },
  );

  test(
    'sharing publishes a local list; a joiner sees pre-share items',
    () async {
      final dht = FakeDht();
      final repo = make(dht);
      await repo.load();
      final list = await repo.createList('trip');
      final o = repo.open(list);
      await o.open();
      await o.addItem('pack bags');
      await settle();
      o.dispose();

      final link = await repo.shareList(list);
      // now published under a real record, not a local placeholder.
      expect(list.published, isTrue);
      expect(list.recordKey.startsWith('local:'), isFalse);

      // a joiner reads the items that existed before the share.
      final bob = make(dht);
      await bob.load();
      final bobList = await bob.joinList(link);
      final bobOpen = bob.open(bobList);
      await bobOpen.open();
      await settle();
      expect(bobOpen.items.map((i) => i.text), contains('pack bags'));
      bobOpen.dispose();
    },
  );

  test('foreground sync republishes a record nothing has written to', () async {
    // veilid's storage nodes hold other people's records under an lru, so a
    // record nobody writes to is eventually evicted from every node holding it
    // and the members can no longer reach each other. re-writing this device's
    // own doc is what keeps it there.
    final dht = FakeDht();
    final net = WriteRecordingNetwork(dht);
    final repo = ListRepository(store: FakeListStore(), network: net);
    await repo.load();
    final list = await repo.shareList(await repo.createList('groceries'));
    final published = repo.lists.single;
    net.writes.clear();

    published.republishedAt = 0; // nothing has written to it since
    await repo.startForegroundSync();
    await settle();
    expect(net.writes, [(key: list.recordKey, member: 0)]);

    // and not on every sync: only once the interval has passed again.
    net.writes.clear();
    await repo.stopForegroundSync();
    await repo.startForegroundSync();
    await settle();
    expect(net.writes, isEmpty);
    await repo.stopForegroundSync();
  });

  // the roster's watches are rebuilt on every resume from background, so
  // opening them one at a time put the last list a full round trip behind every
  // earlier one. and syncing them at once must still open each record once:
  // VeilidListNetwork refcounts opens, so a double open leaves a ref behind
  // that the single close on background never releases.
  test('foreground sync opens the roster at once, each record once', () async {
    final dht = FakeDht();
    final net = GatedOpenNetwork(dht);
    final repo = ListRepository(store: FakeListStore(), network: net);
    await repo.load();
    final a = await repo.shareList(await repo.createList('a'));
    final b = await repo.shareList(await repo.createList('b'));
    await repo.shareList(await repo.createList('c'));

    net.opens.clear(); // publishing opened each record once already
    net.reads.clear();
    net.gate = Completer<void>();
    unawaited(repo.startForegroundSync());
    await settle();
    // all three are open at once, not one waiting on the last to finish.
    expect(net.opens.length, 3);

    // a watch update for a record whose sync is still in flight must not start
    // a second one: nothing has reached _watched yet, so only an in-flight
    // guard stops it opening the record again.
    dht.writeDoc(a.recordKey, 4, '{"i":{}}');
    await settle();
    net.gate!.complete();
    await settle();
    expect(net.opens[a.recordKey], 1);

    // but it must not be dropped either. that read started before the write
    // landed, and a watch fires once per change, so nothing else is coming: the
    // record has to be read again once the in-flight sync finishes.
    expect(net.reads[a.recordKey], 2);
    expect(net.reads[b.recordKey], 1);

    await repo.stopForegroundSync();
  });

  test(
    'a ready node changing attachment level does not resync the roster',
    () async {
      // veilid reports every attachment level change and the service notifies for
      // each while staying ready - every few seconds on a weak mobile link. a
      // full roster resync per ping keeps the node busy re-reading every list,
      // and the list the user actually opened waits behind all of them.
      final dht = FakeDht();
      final net = GatedOpenNetwork(dht);
      final repo = ListRepository(store: FakeListStore(), network: net);
      await repo.load();
      final a = await repo.shareList(await repo.createList('a'));
      await repo.startForegroundSync();
      await settle();

      net.reads.clear();
      for (var i = 0; i < 5; i++) {
        net.pingReady();
        await settle();
      }
      expect(net.reads[a.recordKey] ?? 0, 0);

      // a real reconnect still pulls what changed while the node was away.
      net.setReady(false);
      await settle();
      net.setReady(true);
      await settle();
      expect(net.reads[a.recordKey], 1);

      await repo.stopForegroundSync();
    },
  );

  // a forced read takes 10-12s on the live dht, and a cold start (every page
  // load on web) re-reads the whole roster. a list opened during that pass must
  // not wait behind the rest of the roster for its own read.
  test('an open list pauses the roster pass until it closes', () async {
    final dht = FakeDht();
    final net = GatedOpenNetwork(dht);
    final repo = ListRepository(store: FakeListStore(), network: net);
    await repo.load();
    for (var i = 0; i < kForegroundSyncConcurrency + 4; i++) {
      await repo.shareList(await repo.createList('l$i'));
    }
    net.opens.clear();
    net.gate = Completer<void>();
    unawaited(repo.startForegroundSync());
    await settle();
    expect(net.opens.length, kForegroundSyncConcurrency);

    final opened = repo.open(repo.lists.first);
    net.gate!.complete();
    for (var i = 0; i < 5; i++) {
      await settle();
    }
    // the reads already out finish; nothing new starts while the list is open.
    expect(net.opens.length, kForegroundSyncConcurrency);

    opened.dispose();
    for (var i = 0; i < 5; i++) {
      await settle();
    }
    expect(net.opens.length, repo.lists.length);
    await repo.stopForegroundSync();
  });

  // a lookup that came back empty says nothing about the list. with no watch up
  // no change event will ever arrive for it, so unless the roster tries again it
  // stays stale until the next reconnect or resume.
  test('a roster list the network could not find is tried again', () {
    fakeAsync((async) {
      final net = GatedOpenNetwork(FakeDht());
      final repo = ListRepository(store: FakeListStore(), network: net);
      unawaited(repo.load());
      async.flushMicrotasks();
      late ShareLink link;
      unawaited(
        repo.createList('a').then(repo.shareList).then((l) => link = l),
      );
      async.flushMicrotasks();

      net.reads.clear();
      net.failOpens = 1;
      unawaited(repo.startForegroundSync());
      async.flushMicrotasks();
      expect(net.reads[link.recordKey] ?? 0, 0);

      async.elapse(const Duration(seconds: 35));
      expect(net.reads[link.recordKey], 1);

      // reached now, so it is left alone.
      async.elapse(const Duration(minutes: 5));
      expect(net.reads[link.recordKey], 1);
      unawaited(repo.stopForegroundSync());
      async.flushMicrotasks();
    });
  });

  test('a backgrounded roster stops trying again', () {
    fakeAsync((async) {
      final net = GatedOpenNetwork(FakeDht());
      final repo = ListRepository(store: FakeListStore(), network: net);
      unawaited(repo.load());
      async.flushMicrotasks();
      unawaited(repo.createList('a').then(repo.shareList));
      async.flushMicrotasks();

      net.opens.clear();
      net.failOpens = 1;
      unawaited(repo.startForegroundSync());
      async.flushMicrotasks();
      unawaited(repo.stopForegroundSync());
      async.flushMicrotasks();

      async.elapse(const Duration(minutes: 5));
      expect(net.opens.values.single, 1);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('a paused roster pass does not outlive a trip to background', () async {
    final dht = FakeDht();
    final net = GatedOpenNetwork(dht);
    final repo = ListRepository(store: FakeListStore(), network: net);
    await repo.load();
    for (var i = 0; i < kForegroundSyncConcurrency + 4; i++) {
      await repo.shareList(await repo.createList('l$i'));
    }
    final opened = repo.open(repo.lists.first);
    unawaited(repo.startForegroundSync());
    await settle();
    await repo.stopForegroundSync();
    net.reads.clear();
    unawaited(repo.startForegroundSync());
    await settle();

    // only the pass started on return runs, so each list is read once.
    opened.dispose();
    for (var i = 0; i < 10; i++) {
      await settle();
    }
    expect(net.reads.length, repo.lists.length);
    expect(
      net.reads.values.every((n) => n == 1),
      isTrue,
      reason: '${net.reads}',
    );
    await repo.stopForegroundSync();
  });

  // create/join/share re-key or another readiness-triggered sync mutating the
  // roster mid-iteration must not throw "concurrent modification".
  test('roster mutation during a foreground sync does not crash', () async {
    final dht = FakeDht();
    final net = FakeListNetwork(dht);
    final repo = ListRepository(store: FakeListStore(), network: net);
    await repo.load();
    await repo.shareList(await repo.createList('a')); // publish
    await repo.shareList(await repo.createList('b')); // publish
    await repo.startForegroundSync();

    // a readiness change re-runs _syncAll; mutate the roster while it is in
    // flight. an unhandled concurrent-modification error would fail the test.
    net.setReady(false);
    net.setReady(true);
    await repo.createList('c');
    await repo.createList('d');
    await settle();
    await settle();

    await repo.stopForegroundSync();
    expect(repo.lists.length, 4);
  });

  test(
    'renameList updates the cached title (open-time refresh must not clobber '
    'the in-flight edit)',
    () async {
      final repo = make(FakeDht());
      await repo.load();
      final list = await repo.createList('old');
      await repo.renameList(list, 'new');
      expect(list.title, 'new');
      expect(repo.lists.single.title, 'new');
    },
  );

  test('any member can rename a shared list; the latest rename wins', () async {
    final dht = FakeDht();
    final alice = make(dht);
    final bob = make(dht);
    await alice.load();
    await bob.load();
    final list = await alice.createList('draft');
    final bobList = await bob.joinList(await alice.shareList(list));

    final a = alice.open(list);
    final b = bob.open(bobList);
    await a.open();
    await b.open();
    await settle();

    // bob (a member, not the owner) renames; alice converges to it.
    await b.setTitle('final');
    await settle();
    expect(a.title, 'final');
    expect(b.title, 'final');

    a.dispose();
    b.dispose();
  });

  // R17: the listing shows only a title, so without a mark a peer's edits are
  // invisible until you open the list and compare against memory.
  test("a peer's edit marks the list as updated in the roster", () async {
    final dht = FakeDht();
    final alice = make(dht);
    final bob = make(dht);
    await alice.load();
    await bob.load();

    final list = await alice.createList('trip');
    final bobList = await bob.joinList(await alice.shareList(list));
    // joining is deliberate and the joiner opens the list next, so what came
    // with the invitation is not an unseen change.
    expect(bobList.hasUpdates, isFalse);

    await bob.startForegroundSync();
    final a = alice.open(list);
    await a.open();
    await a.addItem('passport');
    await settle();
    await settle();
    expect(bob.lists.single.hasUpdates, isTrue);

    // looking at it clears the mark, and a later peer edit sets it again.
    final b = bob.open(bobList);
    await b.open();
    await settle();
    bob.markSeen(bobList, b.digest);
    expect(bobList.hasUpdates, isFalse);
    b.dispose();

    await a.addItem('sunscreen');
    await settle();
    await settle();
    expect(bob.lists.single.hasUpdates, isTrue);

    a.dispose();
    await bob.stopForegroundSync();
  });

  // a list you made and have been editing yourself is not news to you.
  test('your own list is never marked updated by syncing it', () async {
    final dht = FakeDht();
    final repo = make(dht);
    await repo.load();
    final list = await repo.createList('mine');
    await repo.shareList(list);

    final open = repo.open(list);
    await open.open();
    await open.addItem('a thing');
    await settle();
    repo.markSeen(list, open.digest);
    open.dispose();

    await repo.startForegroundSync();
    await settle();
    await settle();
    expect(list.hasUpdates, isFalse);
    await repo.stopForegroundSync();
  });

  // the listing already renders the title, so a rename needs no mark - and
  // counting it would make your own rename from the listing come straight back
  // at you as somebody else's change.
  test('renaming your own list does not mark it updated', () async {
    final repo = make(FakeDht());
    await repo.load();
    final list = await repo.createList('old');
    await repo.shareList(list);
    await repo.startForegroundSync();
    await settle();

    await repo.renameList(list, 'new');
    await settle();
    await settle();
    expect(list.title, 'new');
    expect(list.hasUpdates, isFalse);
    await repo.stopForegroundSync();
  });

  test('an updated mark survives a restart', () async {
    final dht = FakeDht();
    final store = FakeListStore();
    final alice = make(dht);
    final bob = ListRepository(store: store, network: FakeListNetwork(dht));
    await alice.load();
    await bob.load();
    final list = await alice.createList('trip');
    final bobList = await bob.joinList(await alice.shareList(list));

    await bob.startForegroundSync();
    final a = alice.open(list);
    await a.open();
    await a.addItem('passport');
    await settle();
    await settle();
    expect(bobList.hasUpdates, isTrue);
    a.dispose();
    await bob.stopForegroundSync();

    // the mark is about what this device has looked at, so closing the app
    // must not count as having looked.
    final restarted = ListRepository(
      store: store,
      network: FakeListNetwork(dht),
    );
    await restarted.load();
    expect(restarted.lists.single.hasUpdates, isTrue);
  });

  test('joining while offline skips openRecord immediately', () async {
    final dht = FakeDht();
    final alice = make(dht);
    final bobNet = GatedOpenNetwork(dht)..setReady(false);
    final bob = ListRepository(store: FakeListStore(), network: bobNet);
    await alice.load();
    await bob.load();

    final link = await alice.shareList(await alice.createList('trip'));
    await bob.joinList(link);

    expect(bobNet.opens, isEmpty);
  });

  test(
    'joining and viewing a list while foregrounded avoids duplicate syncs',
    () async {
      final dht = FakeDht();
      final alice = make(dht);
      final bobNet = GatedOpenNetwork(dht);
      final bob = ListRepository(store: FakeListStore(), network: bobNet);
      await alice.load();
      await bob.load();
      await bob.startForegroundSync();

      final list = await alice.createList('trip');
      final link = await alice.shareList(list);
      final bobList = await bob.joinList(link);
      final bobOpen = bob.open(bobList);
      await bobOpen.open();
      await settle();

      // joinList kept the watch open instead of closing and re-opening it, and
      // only OpenList ran a forced read.
      expect(bobNet.closes[link.recordKey] ?? 0, 0);
      expect(bobNet.forcedReads[link.recordKey], 1);

      // a peer edit arriving while the list is open is folded inline by
      // OpenList without the roster launching a competing forced read.
      bobNet.forcedReads.clear();
      final aliceOpen = alice.open(list);
      await aliceOpen.open();
      await settle();
      await aliceOpen.addItem('milk');
      await settle();
      await settle();

      expect(bobOpen.items.map((i) => i.text), ['milk']);
      expect(bobNet.forcedReads[link.recordKey] ?? 0, 0);

      aliceOpen.dispose();
      bobOpen.dispose();
      await bob.stopForegroundSync();
    },
  );

  test('foreground sync heals a localDoc ahead of the dht copy', () async {
    final dht = FakeDht();
    final net = WriteRecordingNetwork(dht);
    final repo = ListRepository(store: FakeListStore(), network: net);
    await repo.load();
    final list = await repo.createList('groceries');
    final link = await repo.shareList(list);
    // simulate a local edit saved on-device that never reached the dht.
    final open = repo.open(list);
    await open.open();
    await settle();
    await open.addItem('local only');
    await settle();
    open.dispose();
    // roll the dht back to the initial title-only doc (before 'local only').
    dht.writeDoc(
      link.recordKey,
      0,
      '{"t":{"v":"groceries","t":[1,0,0]},"i":{}}',
    );
    net.writes.clear();

    await repo.startForegroundSync();
    await settle();
    expect(net.writes, [(key: link.recordKey, member: 0)]);
    expect(dht.readDocs(link.recordKey)[0], contains('local only'));
    await repo.stopForegroundSync();
  });

  test(
    'concurrent joinList calls for the same link do not duplicate',
    () async {
      final dht = FakeDht();
      final alice = make(dht);
      final bob = make(dht);
      await alice.load();
      await bob.load();
      final link = await alice.shareList(await alice.createList('trip'));

      final results = await Future.wait([
        bob.joinList(link, warm: false),
        bob.joinList(link, warm: false),
      ]);
      expect(bob.lists.length, 1);
      expect(identical(results[0], results[1]), isTrue);
    },
  );

  test(
    'offline edits do not advance republishedAt before reaching the dht',
    () async {
      final dht = FakeDht();
      final net = FakeListNetwork(dht);
      final repo = ListRepository(store: FakeListStore(), network: net);
      await repo.load();
      final list = await repo.createList('groceries');
      await repo.shareList(list);
      list.republishedAt = 0;

      net.setReady(false);
      final open = repo.open(list);
      await open.open();
      await settle();
      await open.addItem('offline item');
      await settle();
      open.dispose();

      expect(
        list.republishedAt,
        0,
        reason: 'an edit that never wrote to the dht must not reset keepalive',
      );
    },
  );
}
