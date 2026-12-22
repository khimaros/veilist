// sync behaviour of a single OpenList: cross-member ordering converges, and a
// change a peer made while this client was closed must appear once the node
// finishes attaching. the second test reproduces the reopen-does-not-resync bug
// (a reorder synced peer-to-peer but not to a client that was closed at the
// time and cold-starts on reopen).

import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:veilist/data/dht_layout.dart';
import 'package:veilist/data/list_network.dart';
import 'package:veilist/data/local_list.dart';
import 'package:veilist/data/open_list.dart';
import 'package:veilist/models/crdt.dart';
import 'package:veilist/models/item_state.dart';

import '../fakes/fake_backend.dart';

// let broadcast change events and unawaited refreshes flush.
Future<void> settle() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

// a fake network that can be unreachable, like a veilid node that is still
// attaching: reads return nothing until setReady(true) flips it online.
class LatentNetwork extends FakeListNetwork {
  LatentNetwork(super.dht);

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async => isReady
      ? super.readDocs(
          recordKey,
          memberCount,
          forceRefresh: forceRefresh,
          verifyHeld: verifyHeld,
        )
      : (docs: const <int, String>{}, complete: false);
}

// a fake network that reads a record the way a fresh joiner does: the open-time
// local read sees nothing (nothing is cached yet), the first network read
// reaches only some members' subkeys - veilid's network inspect can come back
// TryAgain, so the layer falls back to the local view of which subkeys hold
// data, and each subkey read can fail on its own - and later reads see it all.
class PartialReadNetwork extends FakeListNetwork {
  PartialReadNetwork(super.dht, {required this.firstNetworkReadMembers});

  /// members visible to the first network read; later reads see them all.
  final Set<int> firstNetworkReadMembers;
  int _networkReads = 0;

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async {
    if (!forceRefresh) {
      // nothing cached on this device, and a local read is never the whole
      // picture anyway.
      return (docs: const <int, String>{}, complete: false);
    }
    final all = await super.readDocs(
      recordKey,
      memberCount,
      forceRefresh: forceRefresh,
      verifyHeld: verifyHeld,
    );
    if (_networkReads++ > 0) return all;
    return (
      docs: {
        for (final e in all.docs.entries)
          if (firstNetworkReadMembers.contains(e.key)) e.key: e.value,
      },
      complete: false,
    );
  }
}

// a fake network that hands back a STALE copy of a member's doc, the way a dht
// read can: getDHTValue fans out to whichever nodes answer, and a replica that
// has not caught up returns an earlier version of the subkey.
class StaleReplicaNetwork extends FakeListNetwork {
  StaleReplicaNetwork(super.dht);

  /// docs to serve instead of the dht's current ones, until cleared.
  Map<int, String>? staleDocs;

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async {
    final stale = staleDocs;
    if (stale == null) {
      return super.readDocs(
        recordKey,
        memberCount,
        forceRefresh: forceRefresh,
        verifyHeld: verifyHeld,
      );
    }
    return (docs: Map.of(stale), complete: true);
  }
}

// a fake network that models veilid's sequence numbers. a write is stamped with
// the sequence of the value the writer held when the write STARTED, and the dht
// keeps the FIRST value it receives at a given sequence: a later write stamped
// with the same sequence is discarded however much newer its contents, and the
// writer is told nothing. two overlapping writes to one subkey therefore lose
// one of them silently - which is what veilid does in production (a node's log
// shows three docs going out at seq=1 and only the first surviving).
class SeqCollidingNetwork extends FakeListNetwork {
  SeqCollidingNetwork(super.dht);

  final Map<String, int> _committed = {};

  /// writes the dht threw away because they collided with an earlier one.
  int dropped = 0;

  @override
  Future<String?> writeDoc(
    String recordKey,
    int memberIndex,
    String json,
  ) async {
    final slot = '$recordKey/$memberIndex';
    final stamped = (_committed[slot] ?? 0) + 1;
    // the fanout takes long enough for another edit's write to start.
    await Future<void>.delayed(const Duration(milliseconds: 10));
    if (stamped <= (_committed[slot] ?? 0)) {
      dropped++;
      return null;
    }
    _committed[slot] = stamped;
    return super.writeDoc(recordKey, memberIndex, json);
  }
}

// a fake network that models the dht having forgotten a record's contents: the
// record still opens and the inspect still answers, but no subkey holds a value
// any more. veilid's storage nodes keep other people's records under an lru
// capped at 128 records per node, so a list nothing has written to for days is
// evicted everywhere while each member's own device still holds its copy. the
// read is not partial - the network genuinely reports nothing - so the layer
// reports it complete.
class ForgetfulNetwork extends FakeListNetwork {
  ForgetfulNetwork(super.dht);

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async => (docs: const <int, String>{}, complete: true);
}

// a fake network whose reads fail outright, the way an open can when the node
// is not reachable yet: openDHTRecord on a record this node has not resolved
// comes back TryAgain, and the inspect behind a read can throw on its own.
class UnreadableNetwork extends FakeListNetwork {
  UnreadableNetwork(super.dht);

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async => throw StateError('record not reachable');
}

// a fake network that is offline with a warm local cache, the way a device is
// when it opens a list it synced before with no connection: the record still
// opens from the local store and the read serves only the members this node
// happens to hold, with nothing from the network, so it is never complete.
// setReady(true) is the node coming back and reads go normal.
class OfflineCachedNetwork extends FakeListNetwork {
  OfflineCachedNetwork(super.dht, {this.cached = const {}}) {
    setReady(false);
  }

  /// members whose docs this node already holds locally.
  final Set<int> cached;

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async {
    if (isReady) {
      return super.readDocs(
        recordKey,
        memberCount,
        forceRefresh: forceRefresh,
        verifyHeld: verifyHeld,
      );
    }
    return (
      docs: {
        for (final e in dht.readDocs(recordKey).entries)
          if (cached.contains(e.key)) e.key: e.value,
      },
      complete: false,
    );
  }
}

// records the order of writes and closes, so a test can catch a write issued
// after the record was released - veilid rejects that outright, and the edit is
// gone with nothing left to retry it.
class OrderRecordingNetwork extends FakeListNetwork {
  OrderRecordingNetwork(super.dht);

  final List<String> events = [];

  @override
  Future<String?> writeDoc(
    String recordKey,
    int memberIndex,
    String json,
  ) async {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    events.add('write');
    return super.writeDoc(recordKey, memberIndex, json);
  }

  @override
  Future<void> closeRecord(String recordKey) async => events.add('close');
}

// a network whose network reads take until the test releases them, like a
// forced veilid read on a weak mobile link outlasting several ticks. counts how
// many are out at once.
class SlowReadNetwork extends FakeListNetwork {
  SlowReadNetwork(super.dht, {this.delay});

  /// when set, every network read takes this long instead of waiting on [gate].
  final Duration? delay;
  final gate = Completer<void>();
  Completer<void>? nextGate;
  int inFlight = 0;
  int maxInFlight = 0;

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async {
    if (!forceRefresh) return super.readDocs(recordKey, memberCount);
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      final activeGate = nextGate ?? gate;
      await (delay == null ? activeGate.future : Future<void>.delayed(delay!));
      return await super.readDocs(
        recordKey,
        memberCount,
        forceRefresh: true,
        verifyHeld: verifyHeld,
      );
    } finally {
      inFlight--;
    }
  }
}

// a record the network cannot find yet: veilid's open needs a network inspect
// for a record this node does not hold, and raises KeyNotFound when that lookup
// comes back empty, which a fresh or weak node does at random. the first
// [failures] opens throw; [gate], when set, holds an open that will succeed.
class UnfoundRecordNetwork extends FakeListNetwork {
  UnfoundRecordNetwork(super.dht, {this.failures = 0});

  int failures;
  int closes = 0;
  Completer<void>? gate;

  @override
  Future<int> openRecord(String recordKey, {required String writer}) async {
    if (failures > 0) {
      failures--;
      throw StateError('KeyNotFound');
    }
    await gate?.future;
    return super.openRecord(recordKey, writer: writer);
  }

  @override
  Future<void> closeRecord(String recordKey) async {
    closes++;
    return super.closeRecord(recordKey);
  }
}

// veilid's inspect stops at three peers agreeing a subkey is unwritten, so a doc
// held by other peers can be missing from a read that still reports complete.
// [hidden] is that doc's member; [confirmFails] makes the direct read throw, as
// it does when the node has dropped offline.
class InspectBlindNetwork extends FakeListNetwork {
  InspectBlindNetwork(super.dht, {required this.hidden});

  final int hidden;
  bool confirmFails = false;
  int confirms = 0;

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async => (
    docs: {
      for (final e in dht.readDocs(recordKey).entries)
        if (e.key != hidden) e.key: e.value,
    },
    complete: true,
  );

  @override
  Future<String?> readMemberDoc(String recordKey, int memberIndex) async {
    confirms++;
    if (confirmFails) throw StateError('TryAgain');
    return super.readMemberDoc(recordKey, memberIndex);
  }
}

OpenList openAs(
  FakeDht dht,
  CreatedRecord rec, {
  required int member,
  ListNetwork? net,
  HybridClock? clock,
  bool owner = false,
  String? localDoc,
}) => OpenList(
  clock: clock,
  local: LocalList(
    recordKey: rec.recordKey,
    isOwner: owner,
    writer: rec.pool[member],
    memberIndex: member,
    title: '',
    addedAt: 0,
    localDoc: localDoc,
  ),
  network: net ?? FakeListNetwork(dht),
);

void writeMember(FakeDht dht, String key, int index, Contribution c) =>
    dht.writeDoc(key, index, jsonEncode(MemberDoc(contribution: c).toJson()));

/// the item texts a member has actually published to the record.
List<String> stored(FakeDht dht, CreatedRecord rec, int member) {
  final json = dht.readDocs(rec.recordKey)[member];
  if (json == null) return const [];
  final doc = MemberDoc.fromJson(jsonDecode(json) as Map<String, dynamic>);
  return foldDocs([doc]).items.map((i) => i.text).toList();
}

void main() {
  test('edits made in quick succession all reach the dht', () async {
    // three taps in a row: each ui handler starts its own write without waiting
    // for the previous one, so the writes overlap. they all carry the whole
    // member doc, so the last one is a superset of the others - but the dht
    // stamps each with the sequence it saw when it started, keeps the first,
    // and silently drops the rest. the peer then never sees the later edits
    // while this device shows them and reports "synced".
    final dht = FakeDht();
    final rec = dht.createRecord();
    // publishing a list writes the creator's doc to slot 0 before anyone can
    // use it, so a live record always holds at least that one. a record with no
    // doc at all tells an opener nothing about what its own slot holds, and it
    // declines to write rather than publish a snapshot over it.
    writeMember(dht, rec.recordKey, 0, Contribution());
    final net = SeqCollidingNetwork(dht);
    final open = openAs(dht, rec, member: 0, net: net);
    await open.open();
    await settle();

    await Future.wait([
      open.addItem('one'),
      open.addItem('two'),
      open.addItem('three'),
    ]);
    await settle();

    final stored = MemberDoc.fromJson(
      jsonDecode(dht.readDocs(rec.recordKey)[0]!) as Map<String, dynamic>,
    );
    expect(
      foldDocs([stored]).items.map((i) => i.text),
      containsAll(['one', 'two', 'three']),
    );
    expect(net.dropped, 0, reason: 'a write was discarded by the dht');
    open.dispose();
  });

  test('an edit made during a write goes out before the record closes', () async {
    // edit, then straight back to the listing - ordinary use. the second edit is
    // queued behind the first write, and closing the record before it goes out
    // would lose it: a write to a closed record fails outright.
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(dht, rec.recordKey, 0, Contribution());
    final net = OrderRecordingNetwork(dht);
    final open = openAs(dht, rec, member: 0, net: net);
    await open.open();
    await settle();

    unawaited(open.addItem('one'));
    unawaited(open.addItem('two'));
    open.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(net.events, ['write', 'write', 'close']);
    final stored = MemberDoc.fromJson(
      jsonDecode(dht.readDocs(rec.recordKey)[0]!) as Map<String, dynamic>,
    );
    expect(
      foldDocs([stored]).items.map((i) => i.text),
      containsAll(['one', 'two']),
    );
  });

  test('a member reorder converges for another reader', () async {
    final dht = FakeDht();
    final rec = dht.createRecord();
    // member 0 created a, b, c.
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()
        ..addItem('a', 'a', const LogicalTs(1, 0))
        ..addItem('b', 'b', const LogicalTs(2, 0))
        ..addItem('c', 'c', const LogicalTs(3, 0)),
    );
    // member 1 reordered to c, b, a with a newer ts, so its order wins.
    writeMember(
      dht,
      rec.recordKey,
      1,
      Contribution()
        ..setOrder('c', 0, const LogicalTs(10, 1))
        ..setOrder('b', 1, const LogicalTs(10, 1))
        ..setOrder('a', 2, const LogicalTs(10, 1)),
    );

    final open = openAs(dht, rec, member: 2);
    await open.open();
    await settle();
    expect(open.items.map((i) => i.text), ['c', 'b', 'a']);
    open.dispose();
  });

  test(
    'a peer change made while we were closed appears once the node is ready',
    () async {
      final dht = FakeDht();
      final rec = dht.createRecord();
      // a peer wrote an item while this client was not around.
      writeMember(
        dht,
        rec.recordKey,
        1,
        Contribution()..addItem('i1', 'from peer', const LogicalTs(5, 1)),
      );

      // we reopen on a node that is still attaching (not ready yet).
      final net = LatentNetwork(dht)..setReady(false);
      final open = openAs(dht, rec, member: 2, net: net);
      await open.open();
      await settle();
      expect(open.items, isEmpty, reason: 'nothing reachable while attaching');

      // the node finishes attaching; the missed change must now sync in.
      net.setReady(true);
      await settle();
      await settle();

      expect(open.items.map((i) => i.text), [
        'from peer',
      ], reason: 'becoming ready must resync changes missed while closed');
      open.dispose();
    },
  );

  test('a partial first read must not be reported as fully synced', () {
    // reported after joining by scanning a qr code: the list appears, the chip
    // shows "synced", and then the list keeps rewriting itself for a while. a
    // joiner's first read can return only some members' subkeys, and OpenList
    // marks the list live-synced after ANY read that completes while the node is
    // ready - so the chip claims everything has arrived while the remaining
    // members' docs are still landing, each one visibly re-folding the list.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('a', 'from member 0', const LogicalTs(1, 0)),
      );
      writeMember(
        dht,
        rec.recordKey,
        1,
        Contribution()..addItem('b', 'from member 1', const LogicalTs(2, 1)),
      );

      // the joiner's first network read only reaches member 0's subkey.
      final net = PartialReadNetwork(dht, firstNetworkReadMembers: {0});
      final open = openAs(dht, rec, member: 2, net: net);
      unawaited(open.open());
      async.flushMicrotasks();

      expect(open.items.map((i) => i.text), [
        'from member 0',
      ], reason: 'only part of the record has been read so far');
      expect(
        open.syncStatus,
        isNot(SyncStatus.synced),
        reason: 'the chip must not claim synced while the view is incomplete',
      );
      expect(
        open.awaitingInitialSync,
        isTrue,
        reason:
            'a first-ever join keeps its spinner until the list is whole, '
            'rather than showing a fragment that then rewrites itself',
      );

      // once the rest arrives the view is whole, and only then is it synced.
      async.elapse(const Duration(seconds: 15));
      expect(open.items.map((i) => i.text), ['from member 0', 'from member 1']);
      expect(open.syncStatus, SyncStatus.synced);
      expect(open.awaitingInitialSync, isFalse);
      open.dispose();
    });
  });

  test('a stale read of a member must not move the view backwards', () {
    // reported as the list "bouncing" between states. the crdt resolves per
    // field by greatest ts, but OpenList REPLACES a member's whole doc on every
    // read, so an older copy from a lagging dht replica regresses that member's
    // contribution and the fold visibly steps back - then the next read moves it
    // forward again. a member's doc must be merged into what we already hold, so
    // the view can only ever move forward.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      // the older copy: item x is still new.
      final stale = jsonEncode(
        MemberDoc(
          contribution: Contribution()
            ..addItem('x', 'wash dishes', const LogicalTs(5, 0)),
        ).toJson(),
      );
      // the current copy: member 0 has since completed it.
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()
          ..addItem('x', 'wash dishes', const LogicalTs(5, 0))
          ..setState('x', ItemState.complete, const LogicalTs(10, 0)),
      );

      final net = StaleReplicaNetwork(dht);
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.flushMicrotasks();
      expect(open.items.single.state, ItemState.complete);

      // a later read lands on a replica that has not caught up.
      net.staleDocs = {0: stale};
      async.elapse(const Duration(seconds: 15));
      expect(
        open.items.single.state,
        ItemState.complete,
        reason:
            'a stale read must not un-complete an item the view already has',
      );
      open.dispose();
    });
  });

  test('a device with a slow clock still wins after seeing a peer', () async {
    // the reason ordering does not hang on the devices' clocks agreeing: this
    // device's wall clock is an hour behind its peer's, but it has READ the
    // peer's edit before making its own, so its edit is causally later and must
    // win. with plain wall-clock last-writer-wins the peer's older edit would
    // outrank it and the user's change would silently vanish.
    final dht = FakeDht();
    final rec = dht.createRecord();
    const anHour = 3600 * 1000000;

    // the peer (member 0) completes an item, stamped from a clock an hour fast.
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()
        ..addItem('x', 'wash dishes', const LogicalTs(anHour, 0))
        ..setState('x', ItemState.complete, const LogicalTs(anHour, 0)),
    );

    // we open on a device whose clock reads 1000 microseconds past the epoch.
    final open = openAs(
      dht,
      rec,
      member: 1,
      clock: HybridClock(physicalNow: () => 1000),
    );
    await open.open();
    await settle();
    expect(open.items.single.state, ItemState.complete);

    // having seen it, we re-open the item.
    await open.setItemState(open.items.single.id, ItemState.unstarted);
    await settle();
    expect(
      open.items.single.state,
      ItemState.unstarted,
      reason: 'our later edit must outrank the peer despite the slower clock',
    );

    // and a third party folding both members' docs agrees.
    final other = openAs(dht, rec, member: 2);
    await other.open();
    await settle();
    expect(other.items.single.state, ItemState.unstarted);
    open.dispose();
    other.dispose();
  });

  test('a slow read is not piled on by the ticks that pass during it', () {
    // until its first live sync an open list re-reads every tick. a forced read
    // on a weak link takes longer than a tick, so without a guard every tick
    // stacks another full network read of the same record onto a node that is
    // already struggling, and each one makes the next slower.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('x', 'hello', const LogicalTs(1, 0)),
      );
      final net = SlowReadNetwork(dht);
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.flushMicrotasks();

      async.elapse(const Duration(seconds: 30));
      expect(net.maxInFlight, 1, reason: 'ticks stacked reads of one record');

      // once it lands the list is synced, and nothing is left queued up.
      net.gate.complete();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 3));
      expect(open.syncStatus, SyncStatus.synced);
      expect(net.inFlight, 0);
      open.dispose();
    });
  });

  test('slow reads do not stretch the background reconcile', () {
    // a forced read takes 10-12s even on a good link. the reconcile is what
    // catches a change the watch dropped, so its period has to run from when
    // the last read STARTED: counting only the ticks no read was out for adds
    // the whole read time to every period and pushed a dropped change past
    // 20s on a desktop.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('x', 'hello', const LogicalTs(1, 0)),
      );
      final net = SlowReadNetwork(dht, delay: const Duration(seconds: 10));
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.elapse(const Duration(seconds: 10));
      expect(open.syncStatus, SyncStatus.synced);

      dht.dropNextChanges(1);
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('x', 'world', const LogicalTs(2, 0)),
      );
      async.elapse(const Duration(seconds: 14));
      expect(open.items.map((i) => i.text), ['world']);
      open.dispose();
    });
  });

  test('a slot a fast read missed is not published over (R16)', () async {
    // a second device on a member's slot: the doc is on the network, but the
    // peers that answered the inspect do not hold it. a snapshot published now
    // would replace everything this member ever contributed.
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()..addItem('o', 'owners', const LogicalTs(1, 0)),
    );
    writeMember(
      dht,
      rec.recordKey,
      1,
      Contribution()..addItem('m', 'mine', const LogicalTs(2, 1)),
    );
    final net = InspectBlindNetwork(dht, hidden: 1);
    final open = openAs(dht, rec, member: 1, net: net);
    await open.open();
    await settle();
    await settle();

    await open.addItem('new');
    await settle();
    await settle();
    expect(stored(dht, rec, 1), containsAll(['mine', 'new']));
    expect(open.items.map((i) => i.text), contains('mine'));
    open.dispose();
  });

  test('an unconfirmed slot holds the publish until it can be asked', () {
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('o', 'owners', const LogicalTs(1, 0)),
      );
      writeMember(
        dht,
        rec.recordKey,
        1,
        Contribution()..addItem('m', 'mine', const LogicalTs(2, 1)),
      );
      final net = InspectBlindNetwork(dht, hidden: 1)..confirmFails = true;
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.flushMicrotasks();
      unawaited(open.addItem('new'));
      async.flushMicrotasks();
      expect(stored(dht, rec, 1), ['mine']);

      // the next reconcile asks again.
      net.confirmFails = false;
      async.elapse(const Duration(seconds: 15));
      expect(stored(dht, rec, 1), containsAll(['mine', 'new']));
      open.dispose();
    });
  });

  test('confirming an empty slot does not hold up the read', () async {
    // the direct read of an empty subkey runs the whole fanout. the list on
    // screen must not wait for it: only the publish does.
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()..addItem('o', 'owners', const LogicalTs(1, 0)),
    );
    final net = FakeListNetwork(dht);
    final open = openAs(dht, rec, member: 1, net: net);
    await open.open();
    await settle();
    expect(open.syncStatus, SyncStatus.synced);
    await open.addItem('new');
    await settle();
    await settle();
    expect(stored(dht, rec, 1), ['new']);
    open.dispose();
  });

  test('a record the network could not find is retried until it opens', () {
    // found on the live web matrix: a peer's open threw KeyNotFound, nothing
    // retried it, and the list stayed empty for as long as it was open.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('x', 'hello', const LogicalTs(1, 0)),
      );
      final net = UnfoundRecordNetwork(dht, failures: 2);
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.flushMicrotasks();
      expect(open.loading, isFalse);
      expect(open.error, isNotNull);

      async.elapse(const Duration(seconds: 12));
      expect(open.error, isNull);
      expect(open.items.map((i) => i.text), ['hello']);
      expect(open.syncStatus, SyncStatus.synced);
      open.dispose();
    });
  });

  test('a cached list stays usable while its record will not open', () {
    // this device holds the list, so a failed lookup is no reason to replace it
    // with an error (R12). an edit lands locally and publishes once it opens.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      final mine = MemberDoc(
        contribution: Contribution()
          ..addItem('x', 'mine', const LogicalTs(1, 0)),
      );
      final net = UnfoundRecordNetwork(dht, failures: 2);
      final open = openAs(
        dht,
        rec,
        member: 1,
        net: net,
        localDoc: jsonEncode(mine.toJson()),
      );
      unawaited(open.open());
      async.flushMicrotasks();
      expect(open.error, isNull);
      expect(open.items.map((i) => i.text), ['mine']);

      unawaited(open.addItem('later'));
      async.flushMicrotasks();
      expect(open.items.map((i) => i.text), containsAll(['mine', 'later']));
      expect(stored(dht, rec, 1), isEmpty);

      async.elapse(const Duration(seconds: 12));
      expect(stored(dht, rec, 1), containsAll(['mine', 'later']));
      open.dispose();
    });
  });

  test('a cached list shows at once while its record is slow to open', () {
    // veilid's open of a record this node does not hold can take a minute of
    // lookups. the device already has the list, so that is no reason to spin.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      final mine = MemberDoc(
        contribution: Contribution()
          ..addItem('x', 'mine', const LogicalTs(1, 0)),
      );
      final net = UnfoundRecordNetwork(dht)..gate = Completer<void>();
      final open = openAs(
        dht,
        rec,
        member: 1,
        net: net,
        localDoc: jsonEncode(mine.toJson()),
      );
      unawaited(open.open());
      async.flushMicrotasks();
      expect(open.loading, isFalse);
      expect(open.items.map((i) => i.text), ['mine']);

      net.gate!.complete();
      async.flushMicrotasks();
      open.dispose();
    });
  });

  test('an open that never succeeded releases nothing on dispose', () {
    // closing a record this list never opened would take the ref of whoever did
    // hold it - the roster, whose watch would then silently stop.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      final net = UnfoundRecordNetwork(dht, failures: 99);
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.flushMicrotasks();
      open.dispose();
      async.flushMicrotasks();
      expect(net.closes, 0);
    });
  });

  test('an open landing after dispose is released', () {
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      final net = UnfoundRecordNetwork(dht)..gate = Completer<void>();
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.flushMicrotasks();
      open.dispose();
      async.flushMicrotasks();
      expect(net.closes, 0);

      net.gate!.complete();
      async.flushMicrotasks();
      expect(net.closes, 1);
    });
  });

  test('a live view reconciles a change whose watch update was dropped', () {
    // the watch is the fast path but the network can silently drop a
    // notification (a coalesced value change, or a peer's post-offline flush an
    // online viewer misses). the background reconcile must still pull it in;
    // without it a live view strands an edit behind forever. FakeDht's
    // dropNextChanges injects exactly that lost notification. fakeAsync drives
    // the periodic reconcile timer without real waiting.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      // member 0 created item x; the viewer (member 1) opens and live-syncs.
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('x', 'hello', const LogicalTs(1, 0)),
      );
      final open = openAs(dht, rec, member: 1);
      unawaited(open.open());
      async.flushMicrotasks();
      expect(open.items.map((i) => i.text), ['hello']);

      // member 0 renames x, but the network loses the watch notification.
      dht.dropNextChanges(1);
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('x', 'world', const LogicalTs(2, 0)),
      );
      async.elapse(const Duration(seconds: 2));
      expect(open.items.map((i) => i.text), [
        'hello',
      ], reason: 'the dropped notification leaves the view momentarily stale');

      // the background reconcile must catch it within a few ticks.
      async.elapse(const Duration(seconds: 15));
      expect(open.items.map((i) => i.text), [
        'world',
      ], reason: 'reconcile pulls in a change the watch dropped');
      open.dispose();
    });
  });

  test(
    'an edit must not publish a doc that erases this member\'s own items',
    () async {
      // a list left alone for days: the storage nodes holding the record have
      // evicted it, so the read comes back with nothing. this device's own slot -
      // the one it is the sole authority for - is therefore not loaded, and every
      // write carries a full snapshot of it. the next edit publishes a doc holding
      // only that edit, and because an absent assertion is not a tombstone the
      // earlier items simply cease to exist for every member.
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        1,
        Contribution()
          ..addItem('a', 'milk', const LogicalTs(1, 1))
          ..addItem('b', 'eggs', const LogicalTs(2, 1)),
      );

      final open = openAs(dht, rec, member: 1, net: ForgetfulNetwork(dht));
      await open.open();
      await settle();
      await open.addItem('bread');
      await settle();

      final stored = MemberDoc.fromJson(
        jsonDecode(dht.readDocs(rec.recordKey)[1]!) as Map<String, dynamic>,
      );
      expect(
        foldDocs([stored]).items.map((i) => i.text),
        containsAll(['milk', 'eggs']),
        reason: 'the edit overwrote this member\'s whole contribution',
      );
      open.dispose();
    },
  );

  test('a read that found nothing must not report the list as synced', () async {
    // the network answering "no values here" is not the same as this list being
    // empty and up to date. calling it synced hides the failure - the two
    // devices sit there saying they agree while neither has read the other - and
    // it marks a joined list editable with nothing loaded to edit, which is what
    // turns the next tap into a wipe.
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()..addItem('a', 'milk', const LogicalTs(1, 0)),
    );

    final open = openAs(dht, rec, member: 1, net: ForgetfulNetwork(dht));
    await open.open();
    await settle();

    expect(open.syncStatus, isNot(SyncStatus.synced));
    expect(
      open.canEdit,
      isFalse,
      reason: 'nothing was loaded, so there is nothing to edit safely',
    );
    open.dispose();
  });

  test(
    'this device\'s own doc survives a network that forgot the record',
    () async {
      // the copy of our own doc kept on-device is what keeps a list usable when
      // the record has aged out of the network: it stays editable, and the next
      // write is a superset of what was already published rather than a snapshot
      // of nothing.
      final dht = FakeDht();
      final rec = dht.createRecord();
      final mine = MemberDoc(
        contribution: Contribution()
          ..addItem('a', 'milk', const LogicalTs(1, 1)),
      );

      final open = openAs(
        dht,
        rec,
        member: 1,
        net: ForgetfulNetwork(dht),
        localDoc: jsonEncode(mine.toJson()),
      );
      await open.open();
      await settle();
      expect(open.items.map((i) => i.text), ['milk']);
      expect(open.canEdit, isTrue);

      await open.addItem('bread');
      await settle();

      final stored = MemberDoc.fromJson(
        jsonDecode(dht.readDocs(rec.recordKey)[1]!) as Map<String, dynamic>,
      );
      expect(
        foldDocs([stored]).items.map((i) => i.text),
        containsAll(['milk', 'bread']),
      );
      open.dispose();
    },
  );

  test('an owner whose doc failed to load must not overwrite it', () async {
    // the owner is always allowed to edit, without any check that the doc it is
    // about to overwrite was ever loaded. an open that could not read - the node
    // still resolving the record, an inspect that threw - leaves the doc empty
    // and the first edit destroys the list.
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()..addItem('a', 'milk', const LogicalTs(1, 0)),
    );

    final open = openAs(
      dht,
      rec,
      member: 0,
      owner: true,
      net: UnreadableNetwork(dht),
    );
    await open.open();
    await settle();
    await open.addItem('bread');
    await settle();

    final stored = MemberDoc.fromJson(
      jsonDecode(dht.readDocs(rec.recordKey)[0]!) as Map<String, dynamic>,
    );
    expect(
      foldDocs([stored]).items.map((i) => i.text),
      contains('milk'),
      reason: 'the edit overwrote the owner\'s whole contribution',
    );
    open.dispose();
  });

  // R12: a list that has synced before is editable at once, with no network.
  // a member who has only ever READ a list someone shared with them holds no
  // doc of their own, and that must not be what stops the first edit: the slot
  // such a write would go to has never been written, so there is nothing there
  // to publish less than.
  test(
    'a shared list is editable offline before this device has edited it',
    () async {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()
          ..addItem('a', 'milk', const LogicalTs(1, 0))
          ..addItem('b', 'eggs', const LogicalTs(2, 0)),
      );

      final open = openAs(
        dht,
        rec,
        member: 1,
        net: OfflineCachedNetwork(dht, cached: const {0}),
      );
      await open.open();
      await settle();

      // the cached list is on screen and the node is plainly offline.
      expect(open.items.map((i) => i.text), ['milk', 'eggs']);
      expect(open.syncStatus, SyncStatus.offline);
      expect(open.canEdit, isTrue);

      // ticking an item off and reordering both have to land locally, now.
      await open.setItemState(open.items.first.id, ItemState.complete);
      await open.reorder(0, 1);
      await settle();
      expect(open.items.map((i) => i.text), ['eggs', 'milk']);
      expect(open.items.last.state, ItemState.complete);
      open.dispose();
    },
  );

  // and the edit must not evaporate: it is kept on-device so it survives
  // leaving the list and goes out when the network comes back (R12).
  test(
    'an offline edit on a never-edited shared list is kept on-device',
    () async {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('a', 'milk', const LogicalTs(1, 0)),
      );

      String? saved;
      final open = OpenList(
        local: LocalList(
          recordKey: rec.recordKey,
          isOwner: false,
          writer: rec.pool[1],
          memberIndex: 1,
          title: '',
          addedAt: 0,
        ),
        network: OfflineCachedNetwork(dht, cached: const {0}),
        onDocChanged: (json) => saved = json,
      );
      await open.open();
      await settle();
      await open.setItemState(open.items.single.id, ItemState.complete);
      await settle();
      expect(saved, isNotNull);
      open.dispose();
    },
  );

  // the other half of letting the edit through: the write that was held back
  // must go out as a MERGE. the slot may already hold items this device has
  // never read - a second device sharing the slot (a non-creator who re-shared
  // theirs, see DESIGN.md limitations), or a doc published before this roster
  // entry was restored - and a snapshot over that is the R16 wipe.
  test('an edit held back offline publishes a merge, not a snapshot', () async {
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()..addItem('a', 'milk', const LogicalTs(1, 0)),
    );
    writeMember(
      dht,
      rec.recordKey,
      1,
      Contribution()..addItem('b', 'eggs', const LogicalTs(2, 1)),
    );

    // this node holds member 0's doc and has never read its own slot.
    final net = OfflineCachedNetwork(dht, cached: const {0});
    final open = openAs(dht, rec, member: 1, net: net);
    await open.open();
    await settle();
    expect(open.items.map((i) => i.text), ['milk']);
    expect(open.canEdit, isTrue);

    await open.addItem('bread');
    await settle();
    expect(open.items.map((i) => i.text), containsAll(['milk', 'bread']));
    // nothing published: the slot is still unaccounted for.
    expect(stored(dht, rec, 1), ['eggs']);

    // the node comes back. the resync reads the slot, merges what is there into
    // our doc, and only then releases the write.
    net.setReady(true);
    await settle();
    await settle();
    await settle();
    expect(stored(dht, rec, 1), containsAll(['eggs', 'bread']));
    open.dispose();
  });

  test('two devices sharing a member slot converge on both edits', () async {
    // opening the same share link on two devices (or a non-owner re-sharing)
    // puts both on the same memberIndex. previously OpenList ignored reads and
    // watch events for local.memberIndex once _mineResolved, so both devices
    // reported "synced" while holding different versions of the list.
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()..addItem('o', 'milk', const LogicalTs(1, 0)),
    );
    writeMember(
      dht,
      rec.recordKey,
      1,
      Contribution()..addItem('a', 'eggs', const LogicalTs(2, 1)),
    );

    final devA = openAs(dht, rec, member: 1, clock: HybridClock());
    final devB = openAs(dht, rec, member: 1, clock: HybridClock());
    await devA.open();
    await devB.open();
    await settle();

    await devA.addItem('from a');
    await settle();
    expect(
      devB.items.map((i) => i.text),
      containsAll(['milk', 'eggs', 'from a']),
    );

    // simulate a missed watch update so devB writes without seeing devA's next
    // edit first; both must still converge to the union once the write lands.
    dht.dropNextChanges(1);
    await devA.addItem('only a');
    await settle();
    await devB.addItem('only b');
    await settle();
    await settle();

    expect(
      devA.items.map((i) => i.text),
      containsAll(['milk', 'eggs', 'from a', 'only a', 'only b']),
    );
    expect(
      devB.items.map((i) => i.text),
      containsAll(['milk', 'eggs', 'from a', 'only a', 'only b']),
    );
    expect(
      stored(dht, rec, 1),
      containsAll(['eggs', 'from a', 'only a', 'only b']),
    );
    devA.dispose();
    devB.dispose();
  });

  test('local edits missing from the dht self-heal on open', () async {
    // an edit persisted to localDoc that never made it to the dht (closed
    // mid-write, transient write error, or offline edit reopened later) used to
    // leave this device showing the item + "synced" while peers never saw it.
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()..addItem('o', 'milk', const LogicalTs(1, 0)),
    );
    final ahead = MemberDoc(
      contribution: Contribution()
        ..addItem('m', 'lost write', const LogicalTs(5, 1)),
    );

    final open = openAs(
      dht,
      rec,
      member: 1,
      localDoc: jsonEncode(ahead.toJson()),
    );
    await open.open();
    await settle();
    await settle();

    expect(stored(dht, rec, 1), contains('lost write'));
    open.dispose();
  });

  test(
    'read-only open does not confirm an empty slot until first edit',
    () async {
      // confirming an empty slot via readMemberDoc runs a full 20-peer dht fanout
      // (8-15s on mobile/safari). a viewer who never edits must not pay for it.
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('o', 'owners', const LogicalTs(1, 0)),
      );
      final net = InspectBlindNetwork(dht, hidden: 2);
      final open = openAs(dht, rec, member: 1, net: net);
      await open.open();
      await settle();
      await settle();
      expect(net.confirms, 0);

      await open.addItem('first edit');
      await settle();
      await settle();
      expect(net.confirms, 1);
      expect(stored(dht, rec, 1), ['first edit']);
      open.dispose();
    },
  );

  test('a dht write conflict merges the network doc and retries', () async {
    // setDHTValue returns the network's winning doc when another writer (or a
    // higher sequence) beat us, rejecting our write without throwing. OpenList
    // must merge that conflicting doc and re-publish the union so neither edit
    // is silently dropped while the chip flips to "synced".
    final dht = FakeDht();
    final rec = dht.createRecord();
    writeMember(
      dht,
      rec.recordKey,
      0,
      Contribution()..addItem('o', 'milk', const LogicalTs(1, 0)),
    );
    final peerDoc = jsonEncode(
      MemberDoc(
        contribution: Contribution()
          ..addItem('p', 'from conflict', const LogicalTs(5, 1)),
      ).toJson(),
    );
    final net = _ConflictOnceNetwork(dht, conflictDoc: peerDoc);
    final open = openAs(dht, rec, member: 1, net: net);
    await open.open();
    await settle();

    await open.addItem('mine');
    await settle();
    await settle();

    expect(net.writes, 2);
    expect(stored(dht, rec, 1), containsAll(['from conflict', 'mine']));
    expect(
      open.items.map((i) => i.text),
      containsAll(['milk', 'from conflict', 'mine']),
    );
    open.dispose();
  });

  test('syncStatus stays syncing while a write is in flight or failed', () {
    // previously _updateSync only checked hasPendingWrites() and _liveSynced,
    // so an in-flight setDHTValue or a write that threw an error flipped the
    // chip right back to cloud_done ("synced") while the edit had not landed.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('o', 'milk', const LogicalTs(1, 0)),
      );
      final net = _GatedWriteNetwork(dht);
      final open = openAs(dht, rec, member: 0, net: net);
      unawaited(open.open());
      async.flushMicrotasks();
      expect(open.syncStatus, SyncStatus.synced);

      // hold the write in flight and let a tick run _updateSync().
      net.gate = Completer<void>();
      unawaited(open.addItem('in flight'));
      async.elapse(const Duration(seconds: 4));
      expect(
        open.syncStatus,
        SyncStatus.syncing,
        reason: 'must not show synced while a write is still in flight',
      );

      // fail the write; status must stay syncing until a later write succeeds.
      net.failNext = true;
      net.gate!.complete();
      net.gate = null;
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 4));
      expect(
        open.syncStatus,
        SyncStatus.syncing,
        reason: 'must not show synced after a write failed to reach the dht',
      );

      // next reconcile heals the missing write and only then flips to synced.
      async.elapse(const Duration(seconds: 12));
      expect(stored(dht, rec, 0), contains('in flight'));
      expect(open.syncStatus, SyncStatus.synced);
      open.dispose();
    });
  });

  test('reconnecting stays syncing until the reconnect read finishes', () {
    // after going offline and coming back, _liveSynced used to remain true from
    // the previous session so the chip showed synced before pulling missed edits.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('o', 'milk', const LogicalTs(1, 0)),
      );
      final net = SlowReadNetwork(dht);
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.flushMicrotasks();
      net.gate.complete();
      async.flushMicrotasks();
      expect(open.syncStatus, SyncStatus.synced);

      // drop offline, then come back while the reconnect read is still out.
      net.setReady(false);
      async.flushMicrotasks();
      expect(open.syncStatus, SyncStatus.offline);

      final reconnectGate = Completer<void>();
      net.nextGate = reconnectGate;
      net.setReady(true);
      async.elapse(const Duration(seconds: 4));
      expect(
        open.syncStatus,
        SyncStatus.syncing,
        reason: 'must not show synced before the reconnect read lands',
      );

      reconnectGate.complete();
      async.flushMicrotasks();
      expect(open.syncStatus, SyncStatus.synced);
      open.dispose();
    });
  });

  test('owner reconciles a newly written assigned slot missed by inspect', () {
    // when an owner stays on ListDetailPage after sharing slot 1, veilid's
    // patched inspect can still stop at 3 peers reporting slot 1 as NONE.
    // OpenList must check assignedSlots directly during reconcile so the owner
    // sees the peer's edit without backing out to the main screen.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('o', 'milk', const LogicalTs(1, 0)),
      );
      final net = InspectBlindNetwork(dht, hidden: 1);
      final open = OpenList(
        local: LocalList(
          recordKey: rec.recordKey,
          isOwner: true,
          writer: rec.pool[0],
          memberIndex: 0,
          title: 'groceries',
          addedAt: 0,
          assignedSlots: {0, 1},
        ),
        network: net,
      );
      unawaited(open.open());
      async.flushMicrotasks();
      expect(open.items.map((i) => i.text), ['milk']);

      // peer writes to slot 1 with watch dropped; inspect still hides slot 1.
      dht.dropNextChanges(1);
      writeMember(
        dht,
        rec.recordKey,
        1,
        Contribution()..addItem('p', 'from bob', const LogicalTs(5, 1)),
      );
      async.elapse(const Duration(seconds: 15));
      expect(
        open.items.map((i) => i.text),
        containsAll(['milk', 'from bob']),
        reason: 'reconcile must check assignedSlots when inspect misses them',
      );
      open.dispose();
    });
  });

  test(
    'reorder touches only the moved item instead of rewriting all items',
    () async {
      // fractional integer ordering keeps peer docs small: moving one item
      // should only assert an order for that item, not every untouched peer item.
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()
          ..addItem('a', 'alpha', const LogicalTs(1000, 0))
          ..addItem('b', 'beta', const LogicalTs(2000, 0))
          ..addItem('c', 'gamma', const LogicalTs(3000, 0))
          ..addItem('d', 'delta', const LogicalTs(4000, 0)),
      );
      final open = openAs(dht, rec, member: 1);
      await open.open();
      await settle();

      // move 'd' between 'a' and 'b'.
      await open.reorder(3, 1);
      await settle();
      expect(open.items.map((i) => i.text), [
        'alpha',
        'delta',
        'beta',
        'gamma',
      ]);

      final m1 = MemberDoc.fromJson(
        jsonDecode(dht.readDocs(rec.recordKey)[1]!) as Map<String, dynamic>,
      );
      expect(m1.contribution.items.keys.toList(), [
        'd',
      ], reason: 'only the moved item should receive an order assertion');
      open.dispose();
    },
  );

  test(
    'a bloated list over 32kb compacts deleted history to stay writable',
    () async {
      // veilid rejects subkey writes larger than 32768 bytes. a long-lived list
      // with hundreds of deleted items must compact dead fields and old tombstones
      // so new edits succeed instead of permanently bricking the list.
      final dht = FakeDht();
      final rec = dht.createRecord();
      final now = DateTime.now().microsecondsSinceEpoch;
      final oldTs = LogicalTs(now - const Duration(days: 14).inMicroseconds, 0);
      final c = Contribution()
        ..addItem('live', 'still here', LogicalTs(now, 0));
      for (var i = 0; i < 200; i++) {
        final id = '0-$i';
        c
          ..addItem(id, 'a long historical grocery item number $i', oldTs)
          ..setState(id, ItemState.complete, oldTs)
          ..removeItem(id, LogicalTs(oldTs.micros + 1, 0));
      }
      final bloatedJson = jsonEncode(MemberDoc(contribution: c).toJson());
      expect(utf8.encode(bloatedJson).length, greaterThan(32768));

      writeMember(
        dht,
        rec.recordKey,
        1,
        Contribution()..addItem('peer', 'from peer', LogicalTs(now, 1)),
      );
      final net = _SizeLimitedNetwork(dht, maxBytes: 32768);
      final open = openAs(
        dht,
        rec,
        member: 0,
        owner: true,
        net: net,
        localDoc: bloatedJson,
      );
      await open.open();
      await settle();
      await settle();

      await open.addItem('fresh item');
      await settle();
      await settle();

      expect(net.rejectedForSize, 0);
      expect(stored(dht, rec, 0), containsAll(['still here', 'fresh item']));
      expect(
        utf8.encode(dht.readDocs(rec.recordKey)[0]!).length,
        lessThan(28672),
      );
      open.dispose();
    },
  );

  test('idle background reconcile backs off to be a good network neighbor', () {
    // an open list with no activity must back off its reconcile interval
    // (12s -> 24s -> 48s -> 60s) rather than polling the dht every 12s forever.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('o', 'milk', const LogicalTs(1, 0)),
      );
      final net = _CountingReadNetwork(dht);
      final open = openAs(dht, rec, member: 1, net: net);
      unawaited(open.open());
      async.flushMicrotasks();
      net.forcedReads = 0;

      // over 2 minutes of idle time, 12s constant polling would do 10 reads;
      // backed-off polling (12s, +24s=36s, +48s=84s) does at most 4 reads.
      async.elapse(const Duration(seconds: 120));
      expect(
        net.forcedReads,
        lessThanOrEqualTo(4),
        reason: 'idle reconcile must back off instead of polling every 12s',
      );
      open.dispose();
    });
  });

  test(
    'online peers sync edits live over private routes without dht watches',
    () async {
      // drop all dht watch notifications: live edits must still land immediately
      // via direct peer-to-peer messages over announced private routes.
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(
        dht,
        rec.recordKey,
        0,
        Contribution()..addItem('o', 'milk', const LogicalTs(1, 0)),
      );
      writeMember(
        dht,
        rec.recordKey,
        1,
        Contribution()..addItem('b', 'eggs', const LogicalTs(2, 1)),
      );

      final aliceNet = FakeListNetwork(dht);
      final bobNet = FakeListNetwork(dht);
      final alice = openAs(dht, rec, member: 0, owner: true, net: aliceNet);
      final bob = openAs(dht, rec, member: 1, net: bobNet);
      await alice.open();
      await bob.open();
      await settle();
      await settle();

      // kill dht watches completely; only direct p2p routes can deliver edits now.
      dht.dropNextChanges(999);
      await alice.addItem('via p2p from alice');
      await settle();
      expect(
        bob.items.map((i) => i.text),
        contains('via p2p from alice'),
        reason: 'p2p route must deliver alice edit immediately without watch',
      );

      await bob.addItem('via p2p from bob');
      await settle();
      expect(
        alice.items.map((i) => i.text),
        contains('via p2p from bob'),
        reason: 'p2p route must deliver bob edit back without dht watch',
      );
      alice.dispose();
      bob.dispose();
    },
  );

  test('rapid edits debounce into one dht write and flush on dispose', () {
    // good-neighbor dht usage: multiple rapid taps coalesce into a single dht
    // fanout after writeDebounce, while leaving the screen flushes at once.
    fakeAsync((async) {
      final dht = FakeDht();
      final rec = dht.createRecord();
      writeMember(dht, rec.recordKey, 0, Contribution());
      final net = _CountingWriteNetwork(dht);
      final open = OpenList(
        local: LocalList(
          recordKey: rec.recordKey,
          isOwner: true,
          writer: rec.pool[0],
          memberIndex: 0,
          title: '',
          addedAt: 0,
        ),
        network: net,
        writeDebounce: const Duration(milliseconds: 600),
      );
      unawaited(open.open());
      async.flushMicrotasks();

      unawaited(open.addItem('one'));
      async.elapse(const Duration(milliseconds: 100));
      unawaited(open.addItem('two'));
      async.elapse(const Duration(milliseconds: 100));
      unawaited(open.addItem('three'));
      async.elapse(const Duration(milliseconds: 100));
      expect(net.writes, 0, reason: 'debounce holds the dht fanout');

      async.elapse(const Duration(milliseconds: 600));
      expect(
        net.writes,
        1,
        reason: 'three rapid edits coalesce into one write',
      );
      expect(stored(dht, rec, 0), containsAll(['one', 'two', 'three']));

      // an edit made right before dispose must still flush before close.
      unawaited(open.addItem('before leave'));
      open.dispose();
      async.flushMicrotasks();
      expect(net.writes, 2);
      expect(stored(dht, rec, 0), contains('before leave'));
    });
  });

  test(
    'opening an evicted old list auto-compacts and reseeds localDoc to the same record',
    () async {
      // if an old list aged out of the dht lru (network reports empty) while this
      // device still holds localDoc (even if bloated >32kb), opening it compacts
      // and reseeds the doc onto the same recordKey so existing share links keep
      // working without creating a new list.
      final dht = FakeDht();
      final rec = dht.createRecord();
      final now = DateTime.now().microsecondsSinceEpoch;
      final oldTs = LogicalTs(now - const Duration(days: 14).inMicroseconds, 0);
      final c = Contribution()
        ..addItem('keep', 'still alive', LogicalTs(now, 0));
      for (var i = 0; i < 200; i++) {
        final id = '0-$i';
        c
          ..addItem(id, 'deleted item number $i with extra text', oldTs)
          ..removeItem(id, LogicalTs(oldTs.micros + 1, 0));
      }
      final bloated = jsonEncode(MemberDoc(contribution: c).toJson());
      expect(utf8.encode(bloated).length, greaterThan(32768));

      final net = _EvictedOnceNetwork(dht, maxBytes: 32768);
      final open = openAs(
        dht,
        rec,
        member: 0,
        owner: true,
        net: net,
        localDoc: bloated,
      );
      await open.open();
      await settle();
      await settle();

      expect(net.rejectedForSize, 0);
      expect(stored(dht, rec, 0), ['still alive']);
      expect(
        utf8.encode(dht.readDocs(rec.recordKey)[0]!).length,
        lessThan(28672),
      );
      open.dispose();
    },
  );
}

// simulates a dht that evicted the record (returns empty until reseeded),
// while enforcing veilid's 32kb per-subkey size limit.
class _EvictedOnceNetwork extends _SizeLimitedNetwork {
  _EvictedOnceNetwork(super.dht, {required super.maxBytes});

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async => (docs: dht.readDocs(recordKey), complete: true);
}

class _CountingWriteNetwork extends FakeListNetwork {
  _CountingWriteNetwork(super.dht);

  int writes = 0;

  @override
  Future<String?> writeDoc(String recordKey, int memberIndex, String json) {
    writes++;
    return super.writeDoc(recordKey, memberIndex, json);
  }
}

// enforces veilid's 32kb per-subkey size limit on writes.
class _SizeLimitedNetwork extends FakeListNetwork {
  _SizeLimitedNetwork(super.dht, {required this.maxBytes});

  final int maxBytes;
  int rejectedForSize = 0;

  @override
  Future<String?> writeDoc(
    String recordKey,
    int memberIndex,
    String json,
  ) async {
    if (utf8.encode(json).length > maxBytes) {
      rejectedForSize++;
      throw StateError('subkey value exceeds $maxBytes bytes');
    }
    return super.writeDoc(recordKey, memberIndex, json);
  }
}

class _CountingReadNetwork extends FakeListNetwork {
  _CountingReadNetwork(super.dht);

  int forcedReads = 0;

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) {
    if (forceRefresh) forcedReads++;
    return super.readDocs(
      recordKey,
      memberCount,
      forceRefresh: forceRefresh,
      verifyHeld: verifyHeld,
      onProgress: onProgress,
    );
  }
}

// holds writes behind [gate] and optionally throws on the next write.
class _GatedWriteNetwork extends FakeListNetwork {
  _GatedWriteNetwork(super.dht);

  Completer<void>? gate;
  bool failNext = false;

  @override
  Future<String?> writeDoc(
    String recordKey,
    int memberIndex,
    String json,
  ) async {
    await gate?.future;
    if (failNext) {
      failNext = false;
      throw StateError('TryAgain');
    }
    return super.writeDoc(recordKey, memberIndex, json);
  }
}

// rejects the first write with [conflictDoc] (as veilid's setDHTValue does on
// sequence conflict) and accepts subsequent writes.
class _ConflictOnceNetwork extends FakeListNetwork {
  _ConflictOnceNetwork(super.dht, {required this.conflictDoc});

  final String conflictDoc;
  int writes = 0;

  @override
  Future<String?> writeDoc(
    String recordKey,
    int memberIndex,
    String json,
  ) async {
    writes++;
    if (writes == 1) return conflictDoc;
    return super.writeDoc(recordKey, memberIndex, json);
  }
}
