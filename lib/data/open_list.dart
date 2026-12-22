// a single open list: opens its dht record, folds every member's doc into the
// visible list, watches for live changes, and applies this device's edits to
// its own member doc. a ChangeNotifier so the detail screen rebuilds on any
// local edit or remote change.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/crdt.dart';
import '../models/item_state.dart';
import 'dht_layout.dart';
import 'list_network.dart';
import 'local_list.dart';

/// whether this device's edits have reached the network yet. `local` is a list
/// created here but not yet shared: it lives only on-device (nothing published).
enum SyncStatus { synced, syncing, offline, local }

/// user-visible detail for an active or waiting sync (R13). when [totalSteps]
/// is positive, [fraction] gives determinate progress in 0..1.
class SyncProgress {
  const SyncProgress({
    required this.label,
    this.completedSteps,
    this.totalSteps,
  });

  final String label;
  final int? completedSteps;
  final int? totalSteps;

  double? get fraction {
    final done = completedSteps;
    final total = totalSteps;
    if (done == null || total == null || total <= 0) return null;
    return (done / total).clamp(0.0, 1.0);
  }
}

/// how often the open list does upkeep (sync indicator + reconcile reads).
const Duration _kTickInterval = Duration(seconds: 3);

/// after the first live sync, re-read every Nth tick as a background reconcile.
/// the watch is the fast path, but it can silently drop a change (a coalesced
/// value notification, or a burst of writes a peer flushed on reconnect), so
/// without this a live view could stay stranded an edit behind forever.
const int _kReconcileEveryTicks = 4;

/// every Nth background reconcile forces a network fetch of all held member
/// subkeys so same-sequence split values and stale inspect consensus heal
/// without adding extra traffic to every 12s tick.
const int _kDeepReconcileEvery = 3;

/// bounded conflict-merge retries per write loop if setDHTValue reports a
/// concurrent writer won the sequence.
const int _kMaxConflictRetries = 3;

class OpenList extends ChangeNotifier {
  OpenList({
    required this.local,
    required ListNetwork network,
    this.onTitleChanged,
    this.onDocChanged,
    this.onContentRead,
    this.onClosed,
    HybridClock? clock,
  }) : _net = network,
       _clock = clock ?? HybridClock.device;

  final LocalList local;
  final ListNetwork _net;

  // shared across this device's lists by default, so a timestamp seen in one
  // list still orders edits made in another.
  final HybridClock _clock;

  /// called when the folded title changes, so the roster cache stays current.
  final void Function(String title)? onTitleChanged;

  /// called with this device's own member doc whenever it changes, so the
  /// roster keeps a copy that does not depend on the dht record store.
  final void Function(String json)? onDocChanged;

  /// called with the folded content digest whenever a whole read or live
  /// change lands, so the roster tracks content without a competing read.
  final void Function(String digest)? onContentRead;

  /// called once the list is disposed, so the roster knows it is no longer open.
  final VoidCallback? onClosed;

  // memberIndex -> that member's latest doc.
  final Map<int, MemberDoc> _docs = {};

  String _title = '';
  List<ListItem> _items = const [];
  bool _loading = true;
  Object? _error;
  int _idSeq = 0;
  int _memberCount = 0;
  // content is available to show and edit: either loaded from the local cache
  // on open (a list synced before) or received live this session. a first-ever
  // join with nothing cached stays read-only until this flips.
  bool _loadedFromCache = false;
  // a live network read (or watch change) has landed this session, so the sync
  // indicator can read "synced" rather than "syncing".
  bool _liveSynced = false;
  // this device's own slot is accounted for: we hold the doc already published
  // there, or the network confirmed it empty. every write carries a FULL
  // snapshot of that doc, so PUBLISHING before this is known puts a doc holding
  // only the newest edit over it - and since an absent assertion is not a
  // tombstone, everything this device ever contributed ceases to exist for
  // every member (see DESIGN.md "losing a member doc").
  bool _mineResolved = false;
  // an edit was made before that was known. the edit itself lands at once, on
  // screen and on disk (R12) - only the publish waits, because resolving the
  // slot merges whatever is already there into our doc first.
  bool _publishPending = false;
  // this list holds a ref on the record, so dispose owes it a close. closing
  // without one would take the ref of whoever does hold it (the roster's watch).
  bool _recordHeld = false;
  // the first read landed and the change subscription is up. a write before
  // this would go to a record veilid does not have open, so it waits too.
  bool _attached = false;
  bool _attaching = false;
  bool _openingRecord = false;
  bool _confirmingMine = false;
  ReadProgress? _readProgress;
  SyncStatus _sync = SyncStatus.offline;
  // ticks since the last network read started, whether or not it is still out.
  int _ticksSinceRead = 0;
  int _reconcileCount = 0;
  bool _wasReady = false;
  // the running write loop (null when idle), and whether an edit arrived while
  // it was writing and so needs another pass. see _flush.
  Future<void>? _writes;
  bool _writeAgain = false;
  // the same for network reads: the running read loop, and whether a reconnect
  // asked for another read while it was out. see refresh.
  Future<void>? _reads;
  bool _readAgain = false;
  bool _verifyAgain = false;
  bool _disposed = false;
  Timer? _syncTimer;
  VoidCallback? _onReadinessChanged;
  StreamSubscription<DocChange>? _changeSub;

  SyncStatus get syncStatus => _sync;

  /// detailed sync stage while waiting on the network, or null once settled.
  SyncProgress? get syncProgress {
    if (!local.published) return null;
    if (!_net.isReady) {
      if (awaitingInitialSync || _writes != null || _publishPending) {
        return SyncProgress(
          label: _net.connectingDetail ?? 'waiting for connection...',
        );
      }
      return null;
    }
    if (_openingRecord || (!_attached && _error != null)) {
      return const SyncProgress(label: 'finding shared list...');
    }
    final progress = _readProgress;
    if (_reads != null && progress != null && !_liveSynced) {
      switch (progress.stage) {
        case ReadStage.inspecting:
          return const SyncProgress(label: 'checking member slots...');
        case ReadStage.fetching:
          if (progress.total > 0) {
            return SyncProgress(
              label:
                  'fetching updates (${progress.fetched} of '
                  '${progress.total})...',
              completedSteps: progress.fetched,
              totalSteps: progress.total,
            );
          }
          return const SyncProgress(label: 'verifying list...');
      }
    }
    if (_writes != null || _publishPending) {
      return const SyncProgress(label: 'publishing your changes...');
    }
    if (!_liveSynced) {
      return const SyncProgress(label: 'waiting for peers...');
    }
    if (_sync == SyncStatus.syncing) {
      return const SyncProgress(label: 'publishing your changes...');
    }
    return null;
  }

  String get title => _title;
  List<ListItem> get items => _items;

  /// digest of the view as it stands, for the roster's unseen-change mark
  /// (R17): the detail page reports it so looking at a list clears the mark.
  String get digest => foldDigest(_items);
  bool get loading => _loading;

  /// why there is nothing to show. a list with content has no error to report:
  /// it stays usable while attaching is retried (R12).
  Object? get error => canEdit ? null : _error;

  /// the tick is running, so a failed attach comes back by itself and [error]
  /// is not final.
  bool get retrying => _syncTimer != null;
  bool get isOwner => local.isOwner;

  /// a list is editable once there is something to edit - loaded from cache or
  /// synced live - so a re-opened list is usable at once while it revalidates,
  /// and only a first-ever join (nothing cached) waits. an owner needs no data
  /// of anyone else's.
  ///
  /// deliberately does NOT wait on the slot being resolved. a member who has
  /// only ever read a list someone shared with them holds no doc of their own,
  /// and offline nothing can resolve the slot - so gating here made every such
  /// list read-only until the network came back, against R12. the write is what
  /// waits instead (see [_flush]).
  bool get canEdit => local.isOwner || _loadedFromCache || _liveSynced;

  /// true while a shared list with nothing to show is still fetching.
  bool get awaitingInitialSync => !canEdit && !_loadedFromCache;

  MemberDoc get _mine => _docs.putIfAbsent(local.memberIndex, MemberDoc.new);

  // a published record always holds at least the creator's doc, so a read that
  // came back with nothing never reached it - however complete the layer below
  // believed it was. trusting such a read is what let a device conclude it was
  // synced with a list it had not read a byte of.
  bool _isWhole(DocsRead read) => read.complete && read.docs.isNotEmpty;

  /// load what this device holds, start the upkeep, and attach to the record.
  Future<void> open() async {
    try {
      // an unshared list has no dht record and no other member: the on-device
      // doc IS the list, so there is no published slot to write less than.
      if (!local.published) _resolveMine();
      // this device's own doc as of its last edit, kept on-device so the dht
      // record store is not the only copy of it. it is what makes the slot
      // resolved before a single read lands, so an unreachable network can
      // never turn the next edit into a wipe.
      final cached = local.localDoc;
      if (cached != null) {
        _receive(local.memberIndex, cached);
        _loadedFromCache = true;
        _refold();
        // this device has the list, so the network lookup below, which can take
        // a minute, is no reason to spin. a write waits for it instead. the
        // notify is deferred because the page calls this from initState.
        _loading = false;
        scheduleMicrotask(_notify);
      }
    } catch (e) {
      _error = e;
      _loading = false;
      _notify();
      return;
    }
    // keep the sync indicator current, and retry until a live sync lands (a
    // record just opened on a fresh node may not be reachable on the first try).
    _syncTimer = Timer.periodic(_kTickInterval, (_) => _tick());
    // resync when the node (re)connects: the watch only delivers changes that
    // arrive live, so a peer's edit made while we were closed or offline is
    // otherwise never pulled in.
    _onReadinessChanged = _resyncIfReconnected;
    _net.readiness.addListener(_onReadinessChanged!);
    await _attach();
  }

  // take out the record and do the first read. a record this node does not hold
  // needs a network lookup for that, and veilid raises KeyNotFound when one
  // comes back empty, which a fresh or weak node does at random. so a failure
  // here is routine and not the end of the list: the tick and a reconnect come
  // back through refresh until this lands.
  Future<void> _attach() async {
    if (_attaching) return;
    _attaching = true;
    try {
      if (!_recordHeld) {
        _openingRecord = true;
        // deferred because open() runs from ListDetailPage.initState.
        scheduleMicrotask(_notify);
        final count = await _net.openRecord(
          local.recordKey,
          writer: local.writer,
        );
        _openingRecord = false;
        if (_disposed) {
          unawaited(_net.closeRecord(local.recordKey).catchError((_) {}));
          return;
        }
        _memberCount = count;
        _recordHeld = true;
      }
      final read = await _net.readDocs(local.recordKey, _memberCount);
      if (_disposed) return;
      read.docs.forEach(_receive);
      // cached data (a list synced before) means we can show it and allow edits
      // immediately; a first-ever join with nothing cached waits for the sync.
      if (read.docs.isNotEmpty) _loadedFromCache = true;
      if (_isWhole(read) && _publishPending) await _confirmMine();
      _changeSub = _net.changes
          .where((c) => c.recordKey == local.recordKey)
          .listen(_onRemoteChange);
      _refold();
      _attached = true;
      _error = null;
      _releasePublish();
      unawaited(_updateSync());
      // a plain read only sees locally-populated subkeys, so a freshly-joined
      // list would show empty. force a network read so shared data loads on
      // open and the indicator reflects real sync, not just "no pending writes".
      unawaited(refresh().catchError((Object _) {}));
    } catch (e) {
      debugPrint('VEILIST_OPEN_FAIL ${local.recordKey}: $e');
      if (_net.isReady) {
        _error = e;
      } else {
        unawaited(_updateSync());
      }
    } finally {
      _openingRecord = false;
      _attaching = false;
      _loading = false;
      _notify();
    }
  }

  // periodic upkeep while open: refresh the sync indicator, and re-read - every
  // tick until the first live sync lands, then a slower background reconcile so a
  // change the watch dropped is still pulled in rather than stranding the view.
  void _tick() {
    unawaited(_updateSync());
    if (!_net.isReady) return;
    // the period runs from when the last read STARTED: a forced read takes
    // 10-12s even on a good link, and counting only idle ticks added that to
    // every period. a tick finding a read still out has nothing to add - that
    // read is the re-read it would have started.
    _ticksSinceRead++;
    if (_reads != null) return;
    if (!_liveSynced) {
      unawaited(refresh().catchError((Object _) {}));
    } else if (_ticksSinceRead >= _kReconcileEveryTicks) {
      _reconcileCount++;
      final verify = _reconcileCount % _kDeepReconcileEvery == 0;
      unawaited(refresh(verifyHeld: verify).catchError((Object _) {}));
    }
  }

  // the node reconnected: pull anything that changed while we were offline. the
  // watch only delivers live changes, so a reconnect after any offline gap must
  // re-read - not only before the first live sync. fire on the actual
  // not-ready -> ready edge, not every readiness ping.
  void _resyncIfReconnected() {
    final ready = _net.isReady;
    if (ready && !_wasReady) {
      unawaited(refresh(verifyHeld: true).catchError((Object _) {}));
    } else if (!ready && awaitingInitialSync) {
      _notify();
    }
    _wasReady = ready;
  }

  // a read or a write can outlive the page that started it (see dispose), and
  // renaming from the listing disposes moments after open() kicked off its
  // refresh - so the flag has to be re-checked at the notify itself, not once
  // before the awaits that get us there.
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // synced once local writes have flushed to the network; syncing while any are
  // still pending; offline when not connected and nothing is pending.
  Future<void> _updateSync() async {
    if (_disposed) return;
    // a list that has not been shared lives only on this device.
    if (!local.published) {
      if (_sync != SyncStatus.local) {
        _sync = SyncStatus.local;
        _notify();
      }
      return;
    }
    bool pending;
    try {
      pending = await _net.hasPendingWrites(local.recordKey);
    } catch (_) {
      pending = false;
    }
    final SyncStatus next;
    if (!_net.isReady) {
      next = SyncStatus.offline;
    } else if (pending || !_liveSynced) {
      // connected, but either pushing local writes or still receiving the
      // initial data - not yet fully in sync.
      next = SyncStatus.syncing;
    } else {
      next = SyncStatus.synced;
    }
    if (next != _sync) {
      _sync = next;
      _notify();
    }
  }

  /// force a fresh read of every member's doc from the network and re-fold.
  /// used to pull writes that landed before this device was watching (e.g. a
  /// peer wrote while offline to us, so no change event arrives).
  ///
  /// one read at a time: a forced read on a weak link outlasts several ticks,
  /// and stacking more reads of the same record onto a struggling node only
  /// makes each one slower. a call while a read is out (a reconnect, which may
  /// have happened after that read started) asks for one more pass instead.
  Future<void> refresh({bool verifyHeld = false}) {
    if (!_attached) return _attach();
    if (_reads != null) {
      _readAgain = true;
      if (verifyHeld) _verifyAgain = true;
      return _reads!;
    }
    return _reads = _readUntilQuiet(verifyHeld: verifyHeld);
  }

  Future<void> _readUntilQuiet({bool verifyHeld = false}) async {
    var verify = verifyHeld;
    try {
      do {
        _readAgain = false;
        _verifyAgain = false;
        _ticksSinceRead = 0;
        await _readOnce(verifyHeld: verify);
        verify = _verifyAgain;
      } while (_readAgain && !_disposed);
    } finally {
      _reads = null;
      _readProgress = null;
      _notify();
    }
  }

  void _onReadProgress(ReadProgress progress) {
    _readProgress = progress;
    if (!_liveSynced) _notify();
  }

  Future<void> _readOnce({bool verifyHeld = false}) async {
    _readProgress = (stage: ReadStage.inspecting, fetched: 0, total: 0);
    if (!_liveSynced) _notify();
    final read = await _net.readDocs(
      local.recordKey,
      _memberCount,
      forceRefresh: true,
      verifyHeld: verifyHeld,
      onProgress: _onReadProgress,
    );
    MemberDoc? netMine;
    var mineGrew = false;
    read.docs.forEach((i, json) {
      final incoming = _decodeDoc(json);
      if (i == local.memberIndex) {
        netMine = incoming;
        if (_mergeDoc(i, incoming)) mineGrew = true;
      } else {
        _mergeDoc(i, incoming);
      }
    });
    _refold();
    if (mineGrew) {
      onDocChanged?.call(jsonEncode(_mine.toJson()));
    }
    // only a read that got EVERY member's subkey means the list is whole. a
    // partial read is a fragment - the remaining members' docs land over the
    // next few reads and visibly rewrite the list - so claiming "synced" here
    // would be a lie, and would drop a first-ever join's spinner onto a
    // half-built list.
    if (_isWhole(read)) {
      _loadedFromCache = true;
      if (_net.isReady) _liveSynced = true;
      if (_publishPending) unawaited(_confirmMine());
      onContentRead?.call(digest);
      // heal local-ahead state: if our own slot holds edits absent from the
      // network copy (a lost write, close mid-write, offline edit reopened, or
      // shared-slot merge), publish the merged superset so peers converge.
      if (local.published &&
          _mineResolved &&
          _attached &&
          _writes == null &&
          !_disposed &&
          _mine.hasNewerThan(netMine)) {
        unawaited(_flush().catchError((Object _) {}));
      }
    }
    _notify();
    unawaited(_updateSync());
  }

  void _onRemoteChange(DocChange c) {
    final incoming = _decodeDoc(c.json);
    final grew = _mergeDoc(c.memberIndex, incoming);
    final isMine = c.memberIndex == local.memberIndex;
    // ignore a no-op watch echo of our own write so it cannot falsely mark an
    // unread list as live-synced or trigger redundant rebuilds.
    if (isMine && !grew && !_mine.hasNewerThan(incoming)) return;
    if (!isMine || grew) _liveSynced = true;
    _refold();
    if (isMine) {
      if (grew) onDocChanged?.call(jsonEncode(_mine.toJson()));
      if (local.published &&
          _mineResolved &&
          _attached &&
          _writes == null &&
          !_disposed &&
          _mine.hasNewerThan(incoming)) {
        unawaited(_flush().catchError((Object _) {}));
      }
    }
    if (!isMine || grew) {
      onContentRead?.call(digest);
      _notify();
      unawaited(_updateSync());
    }
  }

  Future<void> addItem(String text) async {
    if (!canEdit || text.trim().isEmpty) return;
    _mine.contribution.addItem(_newId(), text.trim(), _now());
    await _flush();
  }

  /// a plain checkbox tap: complete an item, or re-open a completed one.
  Future<void> toggleState(String id) => setItemState(id, _stateOf(id).toggled);

  /// set an item's state outright, from the press-and-hold picker.
  Future<void> setItemState(String id, ItemState state) async {
    if (!canEdit) return;
    _mine.contribution.setState(id, state, _now());
    await _flush();
  }

  ItemState _stateOf(String id) {
    for (final item in _items) {
      if (item.id == id) return item.state;
    }
    return ItemState.unstarted;
  }

  Future<void> setText(String id, String text) async {
    if (!canEdit || text.trim().isEmpty) return;
    _mine.contribution.setText(id, text.trim(), _now());
    await _flush();
  }

  /// move the item at [oldIndex] to [newIndex] (ReorderableListView.onReorderItem
  /// convention: newIndex already accounts for the removed item). reassigns
  /// every item's order in this device's contribution; a fresh ts means this
  /// ordering wins the fold. any member may reorder any item.
  Future<void> reorder(int oldIndex, int newIndex) async {
    if (!canEdit) return;
    final ids = _items.map((i) => i.id).toList();
    if (oldIndex < 0 || oldIndex >= ids.length) return;
    final moved = ids.removeAt(oldIndex);
    ids.insert(newIndex.clamp(0, ids.length), moved);
    final ts = _now();
    for (var i = 0; i < ids.length; i++) {
      _mine.contribution.setOrder(ids[i], i, ts);
    }
    await _flush();
  }

  Future<void> removeItem(String id) async {
    if (!canEdit) return;
    _mine.contribution.removeItem(id, _now());
    await _flush();
  }

  /// any member can rename a list they can edit; the title is a last-writer-wins
  /// field like item fields, so the latest rename across members wins the fold.
  Future<void> setTitle(String title) async {
    if (!canEdit || title.trim().isEmpty) return;
    _mine.title = Lww(title.trim(), _now());
    await _flush();
  }

  // fold, notify, then push our doc to the network.
  //
  // one write at a time: the dht stamps a write with the sequence number of the
  // value the writer held when the write STARTED, so two overlapping writes to
  // our subkey both go out at the same sequence and only the first survives -
  // the later, newer doc is discarded and nothing tells us. our doc is a full
  // snapshot, so an edit made while a write is in flight does not need a write
  // of its own: re-sending the latest doc once that write lands carries it.
  Future<void> _flush() {
    _refold();
    // persist our own doc before it goes anywhere: an edit that never reaches
    // the network still survives on this device, and the copy is what keeps the
    // next open from having to trust the network about our own slot.
    onDocChanged?.call(jsonEncode(_mine.toJson()));
    // the edit is done - folded, on screen, saved. but a snapshot of a slot we
    // have not accounted for must not go out over what is already there, so the
    // publish waits for a read to resolve it, which merges that content into
    // ours on the way. the chip reads offline meanwhile, which is where this
    // happens in practice.
    if (!_mineResolved || !_attached) {
      _publishPending = true;
      if (!_mineResolved && _attached && _liveSynced) {
        unawaited(_confirmMine());
      }
      _notify();
      unawaited(_updateSync());
      return Future<void>.value();
    }
    _sync = SyncStatus.syncing;
    _notify();
    if (_writes != null) {
      _writeAgain = true;
      return _writes!;
    }
    return _writes = _writeUntilQuiet();
  }

  Future<void> _writeUntilQuiet() async {
    var conflicts = 0;
    try {
      do {
        _writeAgain = false;
        final conflict = await _net.writeDoc(
          local.recordKey,
          local.memberIndex,
          jsonEncode(_mine.toJson()),
        );
        if (conflict != null) {
          final incoming = _decodeDoc(conflict);
          final grew = _mergeDoc(local.memberIndex, incoming);
          if (grew) {
            _refold();
            onDocChanged?.call(jsonEncode(_mine.toJson()));
            _notify();
          }
          if (_mine.hasNewerThan(incoming) &&
              conflicts < _kMaxConflictRetries) {
            conflicts++;
            _writeAgain = true;
          }
        } else {
          conflicts = 0;
        }
      } while (_writeAgain);
    } finally {
      _writes = null;
      _notify();
    }
    unawaited(_updateSync());
  }

  // the slot is accounted for now: whatever was published there has been merged
  // into our doc, so an edit held back for exactly that reason can go out.
  // a whole read that did not carry our slot suggests it is empty, but no more
  // than that: the inspect behind it stops at three peers agreeing a subkey is
  // unwritten, and peers past those may hold the doc. the view can take that
  // risk, since the next reconcile corrects it. a publish cannot: it replaces
  // the doc outright (R16). so the slot is asked for directly, which runs the
  // whole fanout, and a failure leaves it unresolved for the next whole read.
  Future<void> _confirmMine() async {
    if (_mineResolved || _confirmingMine) return;
    _confirmingMine = true;
    try {
      final json = await _net.readMemberDoc(local.recordKey, local.memberIndex);
      if (_disposed) return;
      if (json != null) {
        _receive(local.memberIndex, json);
        _refold();
      }
      _resolveMine();
      _notify();
    } catch (e) {
      debugPrint('VEILIST_CONFIRM_FAIL ${local.recordKey}: $e');
    } finally {
      _confirmingMine = false;
    }
  }

  void _resolveMine() {
    if (_mineResolved) return;
    _mineResolved = true;
    _releasePublish();
  }

  void _releasePublish() {
    if (!_publishPending || !_mineResolved || !_attached) return;
    _publishPending = false;
    unawaited(_flush());
  }

  void _refold() {
    final folded = foldDocs(_docs.values);
    final next = folded.title.isEmpty ? local.title : folded.title;
    if (next != _title) {
      _title = next;
      onTitleChanged?.call(next);
    }
    _items = folded.items;
  }

  // decode another member's doc and merge it into the copy we already hold. a
  // dht read can return an OLDER version of a subkey (whichever replica
  // answers), so replacing would walk the view backwards and then forwards
  // again as reads alternate - the "bouncing" this fold exists to prevent.
  // observing the doc's timestamps also advances our clock past anything the
  // peer has done, so our next edit sorts after it however skewed the clocks.
  MemberDoc _decodeDoc(String json) =>
      MemberDoc.fromJson(jsonDecode(json) as Map<String, dynamic>);

  bool _receive(int member, String json) => _mergeDoc(member, _decodeDoc(json));

  bool _mergeDoc(int member, MemberDoc incoming) {
    for (final ts in incoming.timestamps) {
      _clock.observe(ts);
    }
    final held = _docs[member];
    final changed = held == null || incoming.hasNewerThan(held);
    _docs[member] = held == null ? incoming : held.mergedWith(incoming);
    if (member == local.memberIndex) _resolveMine();
    return changed;
  }

  // ids are unique per device: member index + creation micros + a local seq
  // guards against two adds within the same microsecond.
  String _newId() =>
      '${local.memberIndex}-${DateTime.now().microsecondsSinceEpoch}-${_idSeq++}';

  LogicalTs _now() => _clock.now(local.memberIndex);

  @override
  void dispose() {
    _disposed = true;
    _syncTimer?.cancel();
    if (_onReadinessChanged != null) {
      _net.readiness.removeListener(_onReadinessChanged!);
    }
    _changeSub?.cancel();
    // let a queued write go out before releasing the record: leaving the list
    // right after an edit is ordinary (edit, then straight back to the listing),
    // and a write issued after the record closes fails outright - losing the
    // edit with nothing left to retry it. best-effort: ignore a node already
    // gone.
    final pending = _writes;
    if (_recordHeld) {
      unawaited(
        (pending == null
                ? _net.closeRecord(local.recordKey)
                : pending.then((_) => _net.closeRecord(local.recordKey)))
            .catchError((_) {}),
      );
    }
    onClosed?.call();
    super.dispose();
  }
}
