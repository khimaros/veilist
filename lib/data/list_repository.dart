// the roster of lists this device knows, and the operations over it: create,
// join from a share link, share (allocate a fresh member slot), open, delete.
// a ChangeNotifier so the listing page rebuilds as the roster changes.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/crdt.dart';
import 'dht_layout.dart';
import 'list_network.dart';
import 'list_store.dart';
import 'local_list.dart';
import 'local_list_network.dart';
import 'open_list.dart';
import 'share_link.dart';

/// cap on records watched for foreground background-sync at once, to stay under
/// veilid's per-node open-record limit; the rest still sync when opened.
const int kMaxForegroundWatches = 32;

/// how long a published list may go without this device re-writing its own doc.
/// veilid's storage nodes hold other people's records under an lru (128 records
/// a node by default), so a record nobody writes to is eventually evicted from
/// every node holding it and the members can no longer reach each other, each
/// still holding its own copy. nothing else refreshes it.
const Duration kRepublishInterval = Duration(hours: 6);

/// how many roster lists foreground sync opens and reads at once. a resume from
/// background rebuilds every watch, and one at a time put the last list in the
/// roster a full round trip behind every earlier one; opening the whole roster
/// at once would instead swamp the node.
const int kForegroundSyncConcurrency = 6;

/// lower roster sync concurrency on web so a browser node's single relay and
/// limited wss connection pool (especially on safari) are not saturated.
const int kForegroundSyncConcurrencyWeb = 2;

/// how long after a failed sync the roster tries that list again. an empty
/// lookup is routine on a weak node, and with no watch up for the list nothing
/// else would bring it back before the next reconnect.
const Duration kRosterRetryInterval = Duration(seconds: 30);

/// debounce window for dht writes on published veilid lists so rapid taps
/// coalesce into one dht fanout while p2p peer messages still send immediately.
const Duration kDhtWriteDebounce = Duration(milliseconds: 600);

class ListRepository extends ChangeNotifier {
  ListRepository({required ListStore store, required ListNetwork network})
    : _store = store,
      _network = network;

  final ListStore _store;
  final ListNetwork _network;
  final List<LocalList> _lists = [];

  // distinguishes placeholder keys for unshared local lists created in the same
  // microsecond.
  int _localSeq = 0;

  // foreground background-sync: while the app is foregrounded we watch one
  // record per list (a change marks the list "dirty") and resync each dirty
  // list, so the roster stays current without opening every list by hand.
  bool _foreground = false;
  final Set<String> _watched = {};
  // records with a live OpenList, counted: one list can have two (an open
  // detail page, and a rename from the listing opening its own). a republish
  // must not race a list's own writes - two writes to one subkey go out at the
  // same sequence and the dht silently keeps only the first (see OpenList).
  final Map<String, int> _openCounts = {};
  // completes when the last open list closes, resuming a paused roster pass.
  Completer<void>? _allClosed;
  // bumped per roster pass and on background, so a pass left paused behind an
  // open list stops rather than running beside the one started after it.
  int _pass = 0;
  // records with a sync in flight. VeilidListNetwork refcounts opens, so two
  // concurrent syncs of one record open it twice and the single close on
  // background leaves a ref behind - a watch outliving the foreground and a
  // record that never closes. a watch event landing mid-pass was enough for
  // that serially; syncing the roster concurrently makes it routine.
  final Set<String> _syncing = {};
  // records whose sync must run again once the one in flight finishes.
  final Set<String> _resync = {};
  // records whose last sync failed, and the timer bringing them back.
  final Set<String> _unreached = {};
  Timer? _retryTimer;
  StreamSubscription<DocChange>? _dirtySub;
  VoidCallback? _onReadinessChanged;
  bool _wasReady = false;

  List<LocalList> get lists => List.unmodifiable(_lists);
  bool get isReady => _network.isReady;

  Future<void> load() async {
    _lists
      ..clear()
      ..addAll(await _store.loadAll());
    _sort();
    notifyListeners();
  }

  /// create a list owned by this device. local and instant (R12): nothing is
  /// published to the dht until the first share (R8), so the creator holds the
  /// list in an on-device doc under a `local:` placeholder key.
  Future<LocalList> createList(String title) async {
    final now = _nowMicros();
    final local = LocalList(
      recordKey: 'local:$now-${_localSeq++}',
      isOwner: true,
      writer: '',
      memberIndex: 0,
      title: title,
      addedAt: now,
      published: false,
      localDoc: jsonEncode(
        MemberDoc(title: Lww(title, LogicalTs(now, 0))).toJson(),
      ),
      // the creator has by definition seen everything in a list they just made,
      // so it must not appear as changed the first time the roster reads it.
      seenDigest: foldDigest(const []),
    );
    await _store.save(local);
    _lists.add(local);
    _sort();
    notifyListeners();
    return local;
  }

  // publish a local-only list to a fresh dht record on its first share: create
  // the record, write the accumulated doc to slot 0, and swap the placeholder
  // identity for the real record.
  Future<void> _publish(LocalList list) async {
    final created = await _network.createRecord();
    final doc =
        list.localDoc ??
        jsonEncode(
          MemberDoc(
            title: Lww(list.title, LogicalTs(_nowMicros(), 0)),
          ).toJson(),
        );
    await _network.openRecord(created.recordKey, writer: created.pool[0]);
    await _network.writeDoc(created.recordKey, 0, doc);
    await _network.closeRecord(created.recordKey);

    final oldKey = list.recordKey;
    list
      ..recordKey = created.recordKey
      ..writer = created.pool[0]
      ..memberPool = created.pool
      ..published = true
      // the doc stays on-device after publishing: it is this device's copy of
      // its own slot, and the record store is no longer the only place it lives.
      ..localDoc = doc
      ..republishedAt = _nowMicros();
    list.assignedSlots.add(0);
    await _store.remove(oldKey);
    await _store.save(list);
    notifyListeners();
  }

  /// join a list from a share link. idempotent: re-joining returns the known
  /// entry. set [warm] to false when the caller opens [ListDetailPage] right
  /// away so navigation is instant and avoids duplicate open/close work.
  Future<LocalList> joinList(ShareLink link, {bool warm = true}) async {
    final known = _byKey(link.recordKey);
    if (known != null) return known;

    final local = LocalList(
      recordKey: link.recordKey,
      isOwner: false,
      writer: link.writer,
      memberIndex: link.memberIndex,
      title: '',
      addedAt: _nowMicros(),
    );
    // register synchronously before any await so concurrent joins for the same
    // link (e.g. browser hashchange + route notification) never duplicate.
    _lists.add(local);
    _sort();
    notifyListeners();
    if (warm && _network.isReady) {
      var opened = false;
      try {
        final memberCount = await _network.openRecord(
          local.recordKey,
          writer: local.writer,
        );
        opened = true;
        final read = await _network.readDocs(local.recordKey, memberCount);
        // a partial read is fine here: this only warms the roster's cached
        // title, which the open list refreshes anyway.
        final folded = foldDocs(read.docs.values.map(_decodeDoc));
        local.title = folded.title;
        if (read.docs.length > local.knownMembers) {
          local.knownMembers = read.docs.length;
        }
        // joining is a deliberate act and the joiner opens the list next, so
        // what came back with the invitation does not count as an unseen change.
        local.seenDigest = local.contentDigest = foldDigest(folded.items);
        if (_foreground &&
            !_watched.contains(local.recordKey) &&
            _watched.length < kMaxForegroundWatches) {
          _watched.add(local.recordKey);
        } else {
          await _network.closeRecord(local.recordKey);
        }
      } catch (_) {
        // offline or unreached join; the title fills in when the list opens.
        if (opened && !_watched.contains(local.recordKey)) {
          await _network.closeRecord(local.recordKey).catchError((_) {});
        }
      }
    }

    await _store.save(local);
    notifyListeners();
    // defer one microtask so a caller opening the joined list right away claims
    // _openCounts first and avoids launching a second forced read beside
    // OpenList's own.
    scheduleMicrotask(() => unawaited(_syncDirty(local.recordKey)));
    return local;
  }

  /// build a share link. the creator allocates a fresh unused slot so each
  /// invitee is an attributable, individually ignorable member; once the pool
  /// is exhausted (or for non-creators) it shares this device's own slot.
  Future<ShareLink> shareList(LocalList list) async {
    // the first share of a local-only list publishes it to a real dht record.
    if (list.isOwner && !list.published) await _publish(list);
    if (list.isOwner) {
      final slot = _nextFreeSlot(list);
      if (slot != null) {
        list.assignedSlots.add(slot);
        await _store.save(list);
        notifyListeners();
        return ShareLink(
          recordKey: list.recordKey,
          writer: list.memberPool[slot],
          memberIndex: slot,
        );
      }
    }
    return ShareLink(
      recordKey: list.recordKey,
      writer: list.writer,
      memberIndex: list.memberIndex,
    );
  }

  Future<void> deleteList(LocalList list) async {
    if (list.published) {
      try {
        await _network.deleteRecord(list.recordKey);
      } catch (_) {
        // local removal still proceeds even if the network delete fails.
      }
    }
    await _store.remove(list.recordKey);
    _lists.removeWhere((l) => l.recordKey == list.recordKey);
    notifyListeners();
  }

  OpenList open(LocalList list) {
    // the key is captured: publishing re-keys the list, and this open must be
    // released under the key it was taken out on.
    final key = list.recordKey;
    _openCounts.update(key, (n) => n + 1, ifAbsent: () => 1);
    return OpenList(
      local: list,
      network: _networkFor(list),
      onTitleChanged: (t) => _updateCachedTitle(list, t),
      onDocChanged: (json) => _saveDoc(list, json),
      onPublished: () => _notePublished(list),
      onContentRead: (d) => _noteContent(list, d),
      onMembersSeen: (n) => _noteMembers(list, n),
      onClosed: () => _release(key),
      writeDebounce: list.published && _network is VeilidListNetwork
          ? kDhtWriteDebounce
          : Duration.zero,
    );
  }

  void _release(String key) {
    final remaining = (_openCounts[key] ?? 0) - 1;
    if (remaining > 0) {
      _openCounts[key] = remaining;
    } else {
      _openCounts.remove(key);
      final list = _byKey(key);
      if (list != null &&
          list.published &&
          list.title.isEmpty &&
          list.contentDigest == null) {
        unawaited(_syncDirty(key));
      }
    }
    if (_openCounts.isEmpty) {
      _allClosed?.complete();
      _allClosed = null;
    }
  }

  Future<void> _untilNoneOpen() async {
    while (_openCounts.isNotEmpty) {
      await (_allClosed ??= Completer<void>()).future;
    }
  }

  // keep this device's own doc on-device, alongside the dht record rather than
  // only inside it. republishedAt is updated separately in _notePublished once
  // a write actually reaches the dht.
  void _saveDoc(LocalList list, String json) {
    list.localDoc = json;
    unawaited(_store.save(list));
  }

  void _notePublished(LocalList list) {
    list.republishedAt = _nowMicros();
    unawaited(_store.save(list));
  }

  // an unpublished list is backed by a local-only network so its edits persist
  // on-device without touching the dht; a published one uses the real network.
  ListNetwork _networkFor(LocalList list) => list.published
      ? _network
      : LocalListNetwork(
          doc: list.localDoc,
          onWrite: (json) {
            list.localDoc = json;
            _store.save(list);
          },
        );

  /// rename from the listing. any member may rename (the title is a last-writer-
  /// wins field). reuses OpenList so the write, fold and cache update match the
  /// detail page, and publishes so other clients see it via foreground sync.
  Future<void> renameList(LocalList list, String title) async {
    final opened = open(list);
    try {
      await opened.open();
      // a list must have synced at least once before it is editable: renaming
      // writes this device's whole doc, so it must hold that doc first.
      if (!opened.canEdit) await opened.refresh().catchError((_) {});
      await opened.setTitle(title);
    } finally {
      opened.dispose();
    }
  }

  // what the roster last read for this list. it differing from what the user
  // last had on screen is the whole of "this list has updates" (R17).
  void _noteContent(LocalList list, String digest) {
    if (list.contentDigest == digest) return;
    list.contentDigest = digest;
    _store.save(list);
    notifyListeners();
  }

  void _noteMembers(LocalList list, int count) {
    if (count <= list.knownMembers) return;
    list.knownMembers = count;
    _store.save(list);
    notifyListeners();
  }

  /// note that the user is looking at [list] as [digest] describes it, so it
  /// stops being flagged as changed. the content is marked read as well as
  /// seen: what is on screen IS what this device knows, and leaving the read
  /// side stale would keep the list flagged until the next sync pass.
  void markSeen(LocalList list, String digest) {
    if (list.seenDigest == digest && list.contentDigest == digest) return;
    list
      ..seenDigest = digest
      ..contentDigest = digest;
    _store.save(list);
    notifyListeners();
  }

  void _updateCachedTitle(LocalList list, String title) {
    if (title.isEmpty || list.title == title) return;
    list.title = title;
    _store.save(list);
    notifyListeners();
  }

  /// begin keeping every roster list synchronized while the app is foregrounded:
  /// watch one record per list (a change marks it dirty) and resync each dirty
  /// list, so the roster stays current without opening every list by hand.
  Future<void> startForegroundSync() async {
    if (_foreground) return;
    _foreground = true;
    _dirtySub ??= _network.changes.listen((c) => _syncDirty(c.recordKey));
    // resync on the not-ready -> ready edge only. readiness also notifies for
    // every attachment level a ready node reports - every few seconds on a weak
    // mobile link - and a full roster re-read per ping keeps the node too busy
    // to serve the list the user actually has open.
    _wasReady = _network.isReady;
    _onReadinessChanged ??= () {
      final reconnected = _network.isReady && !_wasReady;
      _wasReady = _network.isReady;
      if (_foreground && reconnected) unawaited(_syncAll());
    };
    _network.readiness.addListener(_onReadinessChanged!);
    await _syncAll();
  }

  /// stop foreground sync and release every watched record.
  Future<void> stopForegroundSync() async {
    if (!_foreground) return;
    _foreground = false;
    _pass++;
    _retryTimer?.cancel();
    _retryTimer = null;
    _unreached.clear();
    await _dirtySub?.cancel();
    _dirtySub = null;
    if (_onReadinessChanged != null) {
      _network.readiness.removeListener(_onReadinessChanged!);
    }
    for (final key in _watched.toList()) {
      await _network.closeRecord(key).catchError((_) {});
    }
    _watched.clear();
  }

  // sync every list (up to the watch cap) so each has a live watch and a warm
  // local cache. called on foreground and on reconnect. the pass starts nothing
  // new while a list is open: each forced read takes seconds, and the list on
  // screen would otherwise wait behind the rest of the roster for its own.
  Future<void> _syncAll() async {
    final pass = ++_pass;
    if (!_network.isReady) return;
    if (_lists.length > kMaxForegroundWatches) {
      debugPrint(
        'foreground sync watches $kMaxForegroundWatches of '
        '${_lists.length} lists; the rest sync when opened',
      );
    }
    // snapshot the keys: _syncDirty awaits network i/o, during which the roster
    // can be mutated (a create/join/share re-key, another readiness-triggered
    // sync), which would otherwise throw "concurrent modification".
    final keys = _lists
        .take(kMaxForegroundWatches)
        .map((l) => l.recordKey)
        .toList();
    await _syncEach(keys, pass);
  }

  Future<void> _syncEach(List<String> keys, int pass) => _eachLimited(
    keys,
    kIsWeb ? kForegroundSyncConcurrencyWeb : kForegroundSyncConcurrency,
    (key) async {
      await _untilNoneOpen();
      if (pass == _pass) await _syncDirty(key);
    },
  );

  // bring back the lists whose sync failed. offline nothing is lost by stopping
  // here: the reconnect runs a whole pass. it joins the running pass's number
  // rather than taking a new one, which would stop that pass partway.
  void _retryLater() {
    _retryTimer ??= Timer(kRosterRetryInterval, () {
      _retryTimer = null;
      if (_foreground && _network.isReady) {
        unawaited(_syncEach(_unreached.toList(), _pass));
      }
    });
  }

  // one sync per record at a time, because VeilidListNetwork refcounts opens:
  // two concurrent syncs of one record open it twice, and the single close on
  // background then leaves a ref behind - a watch outliving the foreground and
  // a record that never closes. a watch event landing mid-pass was enough for
  // that when the roster synced serially; syncing it at once makes it routine.
  //
  // such an event is remembered rather than dropped. the in-flight read may
  // have started before that write landed, and a watch fires once per change:
  // drop it and nothing else is coming, so the roster sits on a view of the
  // list the peer has already moved past.
  Future<void> _syncDirty(String recordKey) async {
    if (!_foreground || !_network.isReady) return;
    if (!_syncing.add(recordKey)) {
      _resync.add(recordKey);
      return;
    }
    try {
      do {
        _resync.remove(recordKey);
        await _syncOnce(recordKey);
      } while (_resync.contains(recordKey));
    } finally {
      _syncing.remove(recordKey);
    }
  }

  // open (and keep open, so the watch stays live) then re-read one list from the
  // network, refreshing its cached title and what the roster knows it holds.
  Future<void> _syncOnce(String recordKey) async {
    final list = _byKey(recordKey);
    // an unpublished list has no dht record to watch or read.
    if (list == null || !list.published) {
      _unreached.remove(recordKey);
      return;
    }
    try {
      if (!_watched.contains(recordKey)) {
        await _network.openRecord(recordKey, writer: list.writer);
        _watched.add(recordKey);
      }
      // an open list already folds live changes and refreshes its own view, so
      // skip a duplicate forced read while keeping the roster's watch ref.
      if (_openCounts.containsKey(recordKey)) {
        _unreached.remove(recordKey);
        return;
      }
      final read = await _network.readDocs(
        recordKey,
        kMaxMembers,
        forceRefresh: true,
      );
      final folded = foldDocs(read.docs.values.map(_decodeDoc));
      _updateCachedTitle(list, folded.title);
      _noteMembers(list, read.docs.length);
      // only a whole read describes the list. a partial or empty one folds to
      // less than is there, and noting that as the content would mark the list
      // changed on the strength of a read that reached nothing (see R16).
      if (read.complete) _noteContent(list, foldDigest(folded.items));
      await _republishIfNeeded(list, read);
      _unreached.remove(recordKey);
    } catch (e) {
      debugPrint('VEILIST_SYNC_FAIL $recordKey: $e');
      _unreached.add(recordKey);
      if (_foreground) _retryLater();
    }
  }

  // keep this device's own doc current and alive on the dht: merge any newer
  // shared-slot doc from the network into localDoc, and re-write when either
  // the lru keepalive interval has elapsed or localDoc holds edits absent from
  // the dht copy. skipped while the list is open so it never races OpenList.
  Future<void> _republishIfNeeded(LocalList list, DocsRead read) async {
    final raw = list.localDoc;
    if (raw == null || _openCounts.containsKey(list.recordKey)) return;
    var localDoc = _decodeDoc(raw);
    final netRaw = read.docs[list.memberIndex];
    final netDoc = netRaw == null ? null : _decodeDoc(netRaw);
    if (netDoc != null && netDoc.hasNewerThan(localDoc)) {
      localDoc = localDoc.mergedWith(netDoc);
      list.localDoc = jsonEncode(localDoc.toJson());
      await _store.save(list);
    }
    final now = _nowMicros();
    var compacted = false;
    if (read.complete && read.docs.isNotEmpty) {
      final allDocs = {
        for (final e in read.docs.entries) e.key: _decodeDoc(e.value),
        list.memberIndex: localDoc,
      };
      final res = localDoc.compact(
        allDocs: allDocs,
        selfMember: list.memberIndex,
        nowMicros: now,
      );
      if (res.changed) {
        localDoc = res.doc;
        compacted = true;
        list.localDoc = jsonEncode(localDoc.toJson());
        await _store.save(list);
      }
    }
    final stale = now - list.republishedAt >= kRepublishInterval.inMicroseconds;
    final ahead =
        read.complete && read.docs.isNotEmpty && localDoc.hasNewerThan(netDoc);
    if (!stale && !ahead && !compacted) return;
    var payload = jsonEncode(localDoc.toJson());
    final conflict = await _network.writeDoc(
      list.recordKey,
      list.memberIndex,
      payload,
    );
    if (conflict != null) {
      final incoming = _decodeDoc(conflict);
      localDoc = localDoc.mergedWith(incoming);
      payload = jsonEncode(localDoc.toJson());
      list.localDoc = payload;
      if (localDoc.hasNewerThan(incoming)) {
        await _network.writeDoc(list.recordKey, list.memberIndex, payload);
      }
    }
    list.republishedAt = now;
    await _store.save(list);
  }

  int? _nextFreeSlot(LocalList list) {
    for (var i = 0; i < list.memberPool.length; i++) {
      if (!list.assignedSlots.contains(i)) return i;
    }
    return null;
  }

  LocalList? _byKey(String recordKey) {
    for (final l in _lists) {
      if (l.recordKey == recordKey) return l;
    }
    return null;
  }

  MemberDoc _decodeDoc(String json) =>
      MemberDoc.fromJson(jsonDecode(json) as Map<String, dynamic>);

  void _sort() => _lists.sort((a, b) => b.addedAt.compareTo(a.addedAt));

  int _nowMicros() => DateTime.now().microsecondsSinceEpoch;
}

// run [work] over [items], at most [limit] at a time. syncing a record is
// almost entirely waiting on the network, so one at a time left the last list
// in the roster a round trip behind every earlier one.
Future<void> _eachLimited<T>(
  List<T> items,
  int limit,
  Future<void> Function(T) work,
) async {
  // dart runs to the next await without interruption, so this cursor is safe to
  // share between the workers without a lock.
  var next = 0;
  Future<void> worker() async {
    while (next < items.length) {
      await work(items[next++]);
    }
  }

  await Future.wait([
    for (var i = 0; i < limit && i < items.length; i++) worker(),
  ]);
}
