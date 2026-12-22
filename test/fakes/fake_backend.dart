// in-memory fakes for the store and network, so the whole app can be exercised
// headlessly. a single [FakeDht] shared between two [FakeListNetwork]s lets one
// test play multiple actors (alice, bob) collaborating on the same record.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:veilist/data/dht_layout.dart';
import 'package:veilist/data/list_network.dart';
import 'package:veilist/data/list_store.dart';
import 'package:veilist/data/local_list.dart';

/// a shared fake dht: many networks can point at one instance to collaborate.
class FakeDht {
  final Map<String, _Rec> _recs = {};
  final _changes = StreamController<DocChange>.broadcast();
  final Map<String, StreamController<PeerMessage>> _routes = {};
  int _seq = 0;
  int _routeSeq = 0;

  Stream<DocChange> get changes => _changes.stream;

  String registerRoute(StreamController<PeerMessage> inbox) {
    final blob = 'fake-route-${_routeSeq++}';
    _routes[blob] = inbox;
    return blob;
  }

  void unregisterRoute(String blob) => _routes.remove(blob);

  void writeRoute(String key, int index, String blob) {
    final rec = _recs[key];
    if (rec != null) rec.routes[index] = blob;
  }

  Map<int, String> readRoutes(String key) =>
      Map.of(_recs[key]?.routes ?? const {});

  bool deliverPeerMessage(String routeBlob, PeerMessage message) {
    final inbox = _routes[routeBlob];
    if (inbox == null || inbox.isClosed) return false;
    inbox.add(message);
    return true;
  }

  CreatedRecord createRecord() {
    final key = 'VLD0:fake${_seq++}';
    final pool = [for (var i = 0; i < kMaxMembers; i++) 'VLD0:pub$i:sec$i'];
    _recs[key] = _Rec(kMaxMembers);
    return (recordKey: key, pool: pool);
  }

  int memberCount(String key) => _recs[key]?.memberCount ?? 0;

  Map<int, String> readDocs(String key) => Map.of(_recs[key]?.docs ?? const {});

  // failure injection: drop this many upcoming change notifications (the write
  // still lands in the store), simulating watch updates the network silently
  // loses, so a reader only catches them by reconciling.
  int _dropChanges = 0;

  /// drop the next [count] change notifications (writes still store).
  void dropNextChanges(int count) => _dropChanges = count;

  void writeDoc(String key, int index, String json) {
    final rec = _recs[key];
    if (rec == null) return;
    rec.docs[index] = json;
    if (_dropChanges > 0) {
      _dropChanges--;
      return; // notification lost; only a reconcile read will see this write
    }
    _changes.add((recordKey: key, memberIndex: index, json: json));
  }

  void dispose() => _changes.close();
}

class _Rec {
  _Rec(this.memberCount);
  final int memberCount;
  final Map<int, String> docs = {};
  final Map<int, String> routes = {};
}

/// a network view onto a [FakeDht] for one actor.
class FakeListNetwork implements ListNetwork {
  FakeListNetwork(this.dht);

  final FakeDht dht;
  final _inbox = StreamController<PeerMessage>.broadcast();
  String? _myRoute;

  final _ready = _Readiness();

  @override
  bool get isReady => _ready.value;

  @override
  String? get connectingDetail => isReady ? null : 'waiting for connection...';

  @override
  Listenable get readiness => _ready;

  /// flip readiness (and notify), so tests can simulate a node attaching.
  void setReady(bool value) => _ready.value = value;

  /// notify without changing readiness, the way VeilidService does for every
  /// attachment level a ready node reports (attachedFull <-> attachedStrong
  /// every few seconds on a weak mobile link).
  void pingReady() => _ready.ping();

  @override
  Future<CreatedRecord> createRecord() async => dht.createRecord();

  @override
  Future<int> openRecord(String recordKey, {required String writer}) async =>
      dht.memberCount(recordKey);

  // the fake dht answers every read in full; tests that need a partial read
  // subclass this and say so (see open_list_sync_test.dart).
  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async => (docs: dht.readDocs(recordKey), complete: true);

  @override
  Future<String?> readMemberDoc(String recordKey, int memberIndex) async =>
      dht.readDocs(recordKey)[memberIndex];

  @override
  Future<String?> writeDoc(
    String recordKey,
    int memberIndex,
    String json,
  ) async {
    dht.writeDoc(recordKey, memberIndex, json);
    return null;
  }

  @override
  Stream<DocChange> get changes => dht.changes;

  @override
  Stream<PeerMessage> get peerMessages => _inbox.stream;

  @override
  Future<String?> announceRoute(String recordKey, int memberIndex) async {
    if (!isReady) return null;
    final blob = _myRoute ??= dht.registerRoute(_inbox);
    dht.writeRoute(recordKey, memberIndex, blob);
    return blob;
  }

  @override
  Future<Map<int, String>> readPeerRoutes(
    String recordKey,
    Iterable<int> memberIndices,
  ) async {
    if (!isReady) return const {};
    final all = dht.readRoutes(recordKey);
    return {
      for (final i in memberIndices)
        if (all.containsKey(i)) i: all[i]!,
    };
  }

  @override
  Future<bool> sendPeerMessage(String routeBlob, PeerMessage message) async {
    if (!isReady) return false;
    return dht.deliverPeerMessage(routeBlob, message);
  }

  @override
  Future<bool> hasPendingWrites(String recordKey) async => false;

  @override
  Future<void> closeRecord(String recordKey) async {}

  @override
  Future<void> deleteRecord(String recordKey) async {}
}

class _Readiness extends ValueNotifier<bool> {
  _Readiness() : super(true);

  void ping() => notifyListeners();
}

/// in-memory store that round-trips through json to mimic real persistence.
class FakeListStore implements ListStore {
  final Map<String, Map<String, dynamic>> _rows = {};

  @override
  Future<List<LocalList>> loadAll() async =>
      _rows.values.map(LocalList.fromJson).toList();

  @override
  Future<void> save(LocalList list) async =>
      _rows[list.recordKey] = list.toJson();

  @override
  Future<void> remove(String recordKey) async => _rows.remove(recordKey);
}
