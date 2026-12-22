// the network surface a list needs: create a record, open it as a writer, read
// every member's doc, write our own, and receive live changes. an interface so
// widget/integration tests run against an in-memory fake while production uses
// veilid dht records (see DESIGN.md).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:veilid/veilid.dart';

import 'dht_layout.dart';
import '../veilid/veilid_service.dart';

/// a live change to one member's doc, delivered from a watch.
typedef DocChange = ({String recordKey, int memberIndex, String json});

/// a direct peer-to-peer message delivered over a veilid private route.
/// [docJson] carries a live crdt doc push; [routeBlob] lets the receiver reply
/// without a dht lookup; [digest] lets a hello message trigger a delta push.
typedef PeerMessage = ({
  String recordKey,
  int memberIndex,
  String? docJson,
  String? routeBlob,
  String? digest,
});

/// the result of creating a record: its key and the full member keypair pool
/// (the creator keeps every slot's keypair to hand out on sharing).
typedef CreatedRecord = ({String recordKey, List<String> pool});

/// the result of reading a record: the member docs this read could fetch, and
/// whether that is everything the network holds. a read is INCOMPLETE when some
/// member's subkey could not be fetched this time - a fresh joiner's network
/// inspect comes back TryAgain until the record is reachable, and each subkey
/// read can fail on its own. an incomplete read is a fragment of the list, so a
/// reader must not present it as fully synced (see OpenList).
typedef DocsRead = ({Map<int, String> docs, bool complete});

/// stage of a network [ListNetwork.readDocs] pass.
enum ReadStage { inspecting, fetching }

/// progress of an in-flight network read: inspecting subkey sequences, then
/// fetching the [total] member subkeys whose network sequence moved ahead.
typedef ReadProgress = ({ReadStage stage, int fetched, int total});

typedef ReadProgressCallback = void Function(ReadProgress progress);

/// retries for an online openDHTRecord that transiently returns TryAgain.
const int _kOpenReadyRetries = 2;
const Duration _kOpenRetryDelay = Duration(milliseconds: 500);

/// peer route blobs published to odd subkeys older than this are treated as
/// stale and ignored without wasting an appMessage into a dead route.
const Duration _kPeerRouteTtl = Duration(minutes: 15);

/// wire version for direct p2p PeerMessage envelopes.
const int _kPeerProtoVersion = 1;

/// only the even member data subkeys carry docs (see dht_layout.dart); skipping
/// the reserved odd subkeys halves the subkeys an inspect must gather consensus
/// across.
final List<ValueSubkeyRange> _kMemberDataSubkeys = List.unmodifiable([
  for (var i = 0; i < kMaxMembers; i++)
    ValueSubkeyRange.single(memberDataSubkey(i)),
]);

typedef _SubkeySeqs = ({
  Map<int, int> local,
  Map<int, int> network,
  bool fromNetwork,
});

abstract class ListNetwork {
  bool get isReady;

  /// human-readable connection stage while not yet [isReady], or null when
  /// ready.
  String? get connectingDetail;

  /// notifies when [isReady] may have changed, so an open list can resync when
  /// the node (re)connects and pull changes it missed while offline or closed.
  Listenable get readiness;

  Future<CreatedRecord> createRecord();

  /// open [recordKey] with [writer]; returns the schema's member count.
  Future<int> openRecord(String recordKey, {required String writer});

  /// read each member's doc json (only members that have written appear), plus
  /// whether the read got everything. set [forceRefresh] to pull the latest
  /// from the network rather than local; only a network read can be complete.
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  });

  /// one member's doc, asked of the network directly, or null if it holds none.
  /// slower than [readDocs] on an empty slot, and the only answer strong enough
  /// to publish over: see OpenList._confirmMine.
  Future<String?> readMemberDoc(String recordKey, int memberIndex);

  /// write [memberIndex]'s doc to [recordKey]. returns null when the write was
  /// accepted (or queued offline), or the network's winning doc json when the
  /// dht held a newer sequence or a conflicting value at the same sequence.
  Future<String?> writeDoc(String recordKey, int memberIndex, String json);

  /// changes from all open records; consumers filter by record key.
  Stream<DocChange> get changes;

  /// direct peer-to-peer messages received on this node's shared private route.
  Stream<PeerMessage> get peerMessages;

  /// allocate/reuse this node's single shared private route and publish it to
  /// [memberIndex]'s reserved route subkey if changed. returns the base64url
  /// route blob, or null if offline/unavailable.
  Future<String?> announceRoute(String recordKey, int memberIndex);

  /// read fresh peer route blobs for [memberIndices] from their route subkeys.
  Future<Map<int, String>> readPeerRoutes(
    String recordKey,
    Iterable<int> memberIndices,
  );

  /// send [message] directly to a peer's [routeBlob]. returns false (and
  /// releases the cached remote route) if the route is dead or unreachable.
  Future<bool> sendPeerMessage(String routeBlob, PeerMessage message);

  /// true if this record has local writes not yet flushed to the network.
  Future<bool> hasPendingWrites(String recordKey);

  Future<void> closeRecord(String recordKey);
  Future<void> deleteRecord(String recordKey);
}

/// veilid dht implementation. one SMPL record per list; member i reads/writes
/// subkey `memberDataSubkey(i)`.
class VeilidListNetwork implements ListNetwork {
  VeilidListNetwork(
    this._service, {
    VeilidRoutingContext Function()? routingContext,
    Future<RouteBlob> Function()? newPrivateRoute,
    Future<RouteId> Function(Uint8List blob)? importRemotePrivateRoute,
    Future<void> Function(RouteId id)? releasePrivateRoute,
    Stream<VeilidAppMessage>? appMessages,
    Stream<VeilidUpdateRouteChange>? routeChanges,
  }) : _routingContext = routingContext,
       _newPrivateRoute = newPrivateRoute,
       _importRemotePrivateRoute = importRemotePrivateRoute,
       _releasePrivateRoute = releasePrivateRoute,
       _appMessagesOverride = appMessages,
       _routeChangesOverride = routeChanges {
    _routeChangeSub = (_routeChangesOverride ?? _service.routeChanges).listen(
      _onRouteChange,
    );
  }

  final VeilidService _service;
  final VeilidRoutingContext Function()? _routingContext;
  final Future<RouteBlob> Function()? _newPrivateRoute;
  final Future<RouteId> Function(Uint8List blob)? _importRemotePrivateRoute;
  final Future<void> Function(RouteId id)? _releasePrivateRoute;
  final Stream<VeilidAppMessage>? _appMessagesOverride;
  final Stream<VeilidUpdateRouteChange>? _routeChangesOverride;

  // veilid keys opened_records by record key with no refcount: a second
  // openDHTRecord overwrites the entry, and a single closeDHTRecord removes it
  // and cancels its watch. refcounting here lets the foreground sync and an
  // open detail page watch the same record without one's close tearing down the
  // other's watch. the underlying record opens once and closes on the last ref.
  final Map<String, int> _openRefs = {};
  final Map<String, int> _memberCounts = {};
  final Map<String, Future<int>> _inFlightOpens = {};
  final Map<String, _InFlightRead> _inFlightReads = {};

  // single shared local private route for all open lists (good neighbor: at
  // most one route allocated per node, released when no records remain open).
  RouteBlob? _localRoute;
  String? _localRouteBlob;
  Future<String?>? _allocatingRoute;
  // "$recordKey/$memberIndex" -> routeBlob already published to that subkey.
  final Map<String, String> _publishedRoutes = {};
  // remote base64url routeBlob -> imported RouteId.
  final Map<String, RouteId> _remoteRoutes = {};
  StreamSubscription<VeilidUpdateRouteChange>? _routeChangeSub;

  VeilidRoutingContext get _rc =>
      _routingContext != null ? _routingContext() : _service.routingContext;

  @override
  bool get isReady => _service.isReady;

  @override
  String? get connectingDetail => _service.connectingDetail;

  // the service is a ChangeNotifier that notifies on every phase change.
  @override
  Listenable get readiness => _service;

  @override
  Future<CreatedRecord> createRecord() async {
    final pool = <KeyPair>[
      for (var i = 0; i < kMaxMembers; i++)
        await Veilid.instance.generateKeyPair(bestCryptoKind),
    ];
    final members = <DHTSchemaMember>[
      for (final kp in pool)
        await DHTSchemaMember.fromPublicKey(
          Veilid.instance,
          kp.key,
          kSubkeysPerMember,
        ),
    ];
    final schema = DHTSchema.smpl(oCnt: kOwnerSubkeys, members: members);
    final desc = await _rc.createDHTRecord(bestCryptoKind, schema);
    // release the create-time (owner) open; the list opens fresh as a member
    // writer, since with oCnt=0 we never write owner subkeys.
    await _rc.closeDHTRecord(desc.key);
    return (
      recordKey: desc.key.toString(),
      pool: [for (final kp in pool) kp.toString()],
    );
  }

  @override
  Future<int> openRecord(String recordKey, {required String writer}) async {
    if ((_openRefs[recordKey] ?? 0) > 0) {
      _openRefs[recordKey] = _openRefs[recordKey]! + 1;
      return _memberCounts[recordKey] ?? 0;
    }
    var pending = _inFlightOpens[recordKey];
    if (pending == null) {
      pending = _openOnce(recordKey, writer);
      _inFlightOpens[recordKey] = pending;
    }
    try {
      final count = await pending;
      _openRefs[recordKey] = (_openRefs[recordKey] ?? 0) + 1;
      return count;
    } finally {
      if (identical(_inFlightOpens[recordKey], pending)) {
        _inFlightOpens.remove(recordKey);
      }
    }
  }

  Future<int> _openOnce(String recordKey, String writer) async {
    final key = RecordKey.fromString(recordKey);
    final kp = KeyPair.fromString(writer);
    // opening a record this node has never seen requires a network inspect,
    // which returns TryAgain until the record is reachable. a fresh joiner
    // hits this every time, so retry rather than give up (which would leave
    // us with zero members and read nothing).
    final desc = await _openWithRetry(key, kp);
    // watch only the even member data subkeys we actually write to.
    await _rc.watchDHTValues(key, subkeys: _kMemberDataSubkeys);
    final schema = desc.schema;
    final count = schema is DHTSchemaSMPL ? schema.members.length : 0;
    debugPrint('VEILIST_OPEN members=$count schema=${schema.runtimeType}');
    _memberCounts[recordKey] = count;
    return count;
  }

  Future<DHTRecordDescriptor> _openWithRetry(RecordKey key, KeyPair kp) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _rc.openDHTRecord(key, writer: kp);
      } on VeilidAPIExceptionTryAgain {
        // fail fast when offline; OpenList and ListRepository retry on
        // readiness and periodic ticks instead of blocking callers for 60s.
        if (!isReady || attempt >= _kOpenReadyRetries) rethrow;
        await Future<void>.delayed(_kOpenRetryDelay);
      }
    }
  }

  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async {
    if (!forceRefresh) {
      return _readDocsOnce(
        recordKey,
        memberCount,
        forceRefresh: false,
        verifyHeld: false,
        onProgress: onProgress,
      );
    }
    final existing = _inFlightReads[recordKey];
    if (existing != null && (existing.verifyHeld || !verifyHeld)) {
      existing.attach(onProgress);
      return _sliceDocs(await existing.future!, memberCount);
    }
    final flight = _InFlightRead(verifyHeld: verifyHeld)..attach(onProgress);
    final future = _readDocsOnce(
      recordKey,
      kMaxMembers,
      forceRefresh: true,
      verifyHeld: verifyHeld,
      onProgress: flight.emit,
    );
    flight.future = future;
    _inFlightReads[recordKey] = flight;
    try {
      return _sliceDocs(await future, memberCount);
    } finally {
      if (identical(_inFlightReads[recordKey], flight)) {
        _inFlightReads.remove(recordKey);
      }
    }
  }

  DocsRead _sliceDocs(DocsRead read, int memberCount) {
    if (memberCount >= kMaxMembers) return read;
    return (
      docs: {
        for (final e in read.docs.entries)
          if (e.key < memberCount) e.key: e.value,
      },
      complete: read.complete,
    );
  }

  Future<DocsRead> _readDocsOnce(
    String recordKey,
    int memberCount, {
    required bool forceRefresh,
    required bool verifyHeld,
    ReadProgressCallback? onProgress,
  }) async {
    final key = RecordKey.fromString(recordKey);
    final watch = Stopwatch()..start();
    if (forceRefresh) {
      onProgress?.call((stage: ReadStage.inspecting, fetched: 0, total: 0));
    }
    final populated = await _populatedSubkeys(key, network: forceRefresh);
    // read every subkey EITHER view knows to hold a value. storage nodes keep
    // other people's records under an lru, so a list nobody has written to for
    // days is evicted from every node holding it; reading only what the network
    // still knows about would make that list come back empty even though this
    // node holds every doc.
    final held = {...populated.local.keys, ...populated.network.keys};
    // the whole picture only when the network answered AND knew about
    // everything this node does.
    final completeInspect =
        populated.fromNetwork &&
        held.isNotEmpty &&
        populated.network.keys.toSet().containsAll(populated.local.keys);
    final fetched = await _fetchHeldDocs(
      key,
      memberCount,
      held: held,
      populated: populated,
      forceRefresh: forceRefresh,
      verifyHeld: verifyHeld,
      onProgress: onProgress,
    );
    final complete = completeInspect && fetched.complete;
    debugPrint(
      'VEILIST_READ ${_short(recordKey)} force=$forceRefresh '
      'verify=$verifyHeld docs=${fetched.docs.length} complete=$complete '
      'local=${populated.local.length} '
      'network=${populated.fromNetwork ? populated.network.length : '-'} '
      'ms=${watch.elapsedMilliseconds}',
    );
    return (docs: fetched.docs, complete: complete);
  }

  // fetch every held member slot in parallel. normally hits the network only
  // for subkeys whose network sequence moved past what this node holds;
  // [verifyHeld] forces a network fetch of all held slots to detect same-seq
  // split values and lagging inspect consensus.
  Future<DocsRead> _fetchHeldDocs(
    RecordKey key,
    int memberCount, {
    required Set<int> held,
    required _SubkeySeqs populated,
    required bool forceRefresh,
    required bool verifyHeld,
    ReadProgressCallback? onProgress,
  }) async {
    bool needsNetwork(int sk) {
      if (!forceRefresh || !populated.fromNetwork) return false;
      if (verifyHeld) return true;
      final netSeq = populated.network[sk];
      if (netSeq == null) return false;
      final localSeq = populated.local[sk];
      return localSeq == null || netSeq > localSeq;
    }

    final slots = [
      for (var i = 0; i < memberCount; i++)
        if (held.contains(memberDataSubkey(i))) i,
    ];
    final total = slots.where((i) => needsNetwork(memberDataSubkey(i))).length;
    if (forceRefresh) {
      onProgress?.call((stage: ReadStage.fetching, fetched: 0, total: total));
    }
    var complete = true;
    var done = 0;
    final raw = <int, String>{};
    await Future.wait(
      slots.map((i) async {
        final sk = memberDataSubkey(i);
        final fromNet = needsNetwork(sk);
        try {
          var v = await _rc.getDHTValue(key, sk, forceRefresh: fromNet);
          if (v == null && !fromNet && forceRefresh && populated.fromNetwork) {
            v = await _rc.getDHTValue(key, sk, forceRefresh: true);
          }
          if (v != null) {
            raw[i] = utf8.decode(v.data);
          } else {
            complete = false;
          }
        } on VeilidAPIExceptionTryAgain {
          complete = false;
        } finally {
          if (fromNet) {
            done++;
            onProgress?.call((
              stage: ReadStage.fetching,
              fetched: done,
              total: total,
            ));
          }
        }
      }),
    );
    return (
      docs: {
        for (final i in slots)
          if (raw.containsKey(i)) i: raw[i]!,
      },
      complete: complete,
    );
  }

  @override
  Future<String?> readMemberDoc(String recordKey, int memberIndex) async {
    final v = await _rc.getDHTValue(
      RecordKey.fromString(recordKey),
      memberDataSubkey(memberIndex),
      forceRefresh: true,
    );
    return v == null ? null : utf8.decode(v.data);
  }

  // enough of a record key to tell lists apart in a log, and no more of it.
  String _short(String recordKey) => recordKey.substring(recordKey.length - 6);

  // sequence numbers per populated subkey, locally and on the network.
  Future<_SubkeySeqs> _populatedSubkeys(
    RecordKey key, {
    required bool network,
  }) async {
    DHTRecordReport report;
    var useNetwork = network;
    try {
      report = await _rc.inspectDHTRecord(
        key,
        subkeys: _kMemberDataSubkeys,
        scope: network ? DHTReportScope.syncGet : DHTReportScope.local,
      );
    } on VeilidAPIExceptionTryAgain {
      useNetwork = false;
      report = await _rc.inspectDHTRecord(key, subkeys: _kMemberDataSubkeys);
    }
    return (
      local: _seqBySubkey(report, report.localSeqs),
      network: useNetwork
          ? _seqBySubkey(report, report.networkSeqs)
          : const <int, int>{},
      fromNetwork: useNetwork,
    );
  }

  Map<int, int> _seqBySubkey(DHTRecordReport report, List<int?> seqs) {
    final result = <int, int>{};
    var j = 0;
    for (final range in report.subkeys) {
      for (var sk = range.low; sk <= range.high; sk++, j++) {
        final seq = j < seqs.length ? seqs[j] : null;
        if (seq != null) result[sk] = seq;
      }
    }
    return result;
  }

  @override
  Future<String?> writeDoc(
    String recordKey,
    int memberIndex,
    String json,
  ) async {
    final key = RecordKey.fromString(recordKey);
    final watch = Stopwatch()..start();
    final bytes = Uint8List.fromList(utf8.encode(json));
    final conflict = await _rc.setDHTValue(
      key,
      memberDataSubkey(memberIndex),
      bytes,
    );
    final conflictJson = conflict == null ? null : utf8.decode(conflict.data);
    final diverged = conflictJson != null && conflictJson != json;
    debugPrint(
      'VEILIST_WRITE ${_short(recordKey)} member=$memberIndex '
      'bytes=${bytes.length} conflict=$diverged ms=${watch.elapsedMilliseconds}',
    );
    return diverged ? conflictJson : null;
  }

  @override
  Stream<DocChange> get changes =>
      _service.valueChanges.asyncExpand(_toChanges);

  @override
  Stream<PeerMessage> get peerMessages =>
      (_appMessagesOverride ?? _service.appMessages).asyncExpand(
        _toPeerMessage,
      );

  Stream<PeerMessage> _toPeerMessage(VeilidAppMessage msg) async* {
    try {
      final decoded = jsonDecode(utf8.decode(msg.message));
      if (decoded is! Map<String, dynamic>) return;
      if (decoded['v'] != _kPeerProtoVersion) return;
      final rk = decoded['k'];
      final m = decoded['m'];
      if (rk is! String || m is! int) return;
      final d = decoded['d'];
      final r = decoded['r'];
      final h = decoded['h'];
      yield (
        recordKey: rk,
        memberIndex: m,
        docJson: d is String ? d : null,
        routeBlob: r is String ? r : null,
        digest: h is String ? h : null,
      );
    } catch (_) {
      // ignore malformed or foreign app messages.
    }
  }

  Future<String?> _ensureLocalRoute() async {
    if (_localRouteBlob != null) return _localRouteBlob;
    final inflight = _allocatingRoute;
    if (inflight != null) return inflight;
    final future = () async {
      try {
        final alloc = _newPrivateRoute ?? Veilid.instance.newPrivateRoute;
        final rb = await alloc();
        _localRoute = rb;
        _localRouteBlob = base64UrlEncode(rb.blob);
        return _localRouteBlob;
      } catch (e) {
        debugPrint('VEILIST_ROUTE_ALLOC_FAIL $e');
        return null;
      }
    }();
    _allocatingRoute = future;
    try {
      return await future;
    } finally {
      if (identical(_allocatingRoute, future)) _allocatingRoute = null;
    }
  }

  @override
  Future<String?> announceRoute(String recordKey, int memberIndex) async {
    final blob = await _ensureLocalRoute();
    if (blob == null) return null;
    final slotKey = '$recordKey/$memberIndex';
    if (_publishedRoutes[slotKey] == blob) return blob;
    try {
      final payload = jsonEncode({
        'r': blob,
        't': DateTime.now().microsecondsSinceEpoch,
      });
      await _rc.setDHTValue(
        RecordKey.fromString(recordKey),
        memberRouteSubkey(memberIndex),
        Uint8List.fromList(utf8.encode(payload)),
      );
      _publishedRoutes[slotKey] = blob;
    } catch (e) {
      debugPrint('VEILIST_ROUTE_PUBLISH_FAIL ${_short(recordKey)}: $e');
    }
    return blob;
  }

  @override
  Future<Map<int, String>> readPeerRoutes(
    String recordKey,
    Iterable<int> memberIndices,
  ) async {
    final slots = memberIndices.toSet().toList();
    if (slots.isEmpty) return const {};
    final key = RecordKey.fromString(recordKey);
    final cutoff =
        DateTime.now().microsecondsSinceEpoch - _kPeerRouteTtl.inMicroseconds;
    final results = await Future.wait(
      slots.map((i) async {
        try {
          final v = await _rc.getDHTValue(
            key,
            memberRouteSubkey(i),
            forceRefresh: true,
          );
          if (v == null) return null;
          final j = jsonDecode(utf8.decode(v.data));
          if (j is! Map<String, dynamic>) return null;
          final blob = j['r'];
          final ts = j['t'];
          if (blob is! String || ts is! int || ts < cutoff) return null;
          return MapEntry(i, blob);
        } catch (_) {
          return null;
        }
      }),
    );
    return {
      for (final e in results)
        if (e != null) e.key: e.value,
    };
  }

  @override
  Future<bool> sendPeerMessage(String routeBlob, PeerMessage message) async {
    RouteId? routeId = _remoteRoutes[routeBlob];
    if (routeId == null) {
      try {
        final raw = base64Url.decode(base64Url.normalize(routeBlob));
        final imp =
            _importRemotePrivateRoute ??
            Veilid.instance.importRemotePrivateRoute;
        routeId = await imp(raw);
        _remoteRoutes[routeBlob] = routeId;
      } catch (_) {
        return false;
      }
    }
    final payload = jsonEncode({
      'v': _kPeerProtoVersion,
      'k': message.recordKey,
      'm': message.memberIndex,
      if (message.docJson != null) 'd': message.docJson,
      if (message.routeBlob != null) 'r': message.routeBlob,
      if (message.digest != null) 'h': message.digest,
    });
    final bytes = Uint8List.fromList(utf8.encode(payload));
    if (bytes.length > kMaxSubkeyBytes) return false;
    try {
      await _rc.appMessage(TargetRouteId(routeId: routeId), bytes);
      return true;
    } catch (_) {
      _remoteRoutes.remove(routeBlob);
      await _releaseRoute(routeId);
      return false;
    }
  }

  void _onRouteChange(VeilidUpdateRouteChange u) {
    final local = _localRoute;
    if (local != null && u.deadRoutes.contains(local.routeId.toString())) {
      _localRoute = null;
      _localRouteBlob = null;
      _publishedRoutes.clear();
    }
    if (u.deadRemoteRoutes.isNotEmpty) {
      final dead = u.deadRemoteRoutes.toSet();
      final staleKeys = <String>[];
      _remoteRoutes.forEach((blob, id) {
        if (dead.contains(id.toString())) staleKeys.add(blob);
      });
      for (final k in staleKeys) {
        _remoteRoutes.remove(k);
      }
    }
  }

  Future<void> _releaseRoute(RouteId id) async {
    try {
      final rel = _releasePrivateRoute ?? Veilid.instance.releasePrivateRoute;
      await rel(id);
    } catch (_) {
      // best-effort cleanup.
    }
  }

  Future<void> _releaseAllRoutes() async {
    final local = _localRoute;
    _localRoute = null;
    _localRouteBlob = null;
    _publishedRoutes.clear();
    if (local != null) await _releaseRoute(local.routeId);
    final remotes = _remoteRoutes.values.toList();
    _remoteRoutes.clear();
    for (final id in remotes) {
      await _releaseRoute(id);
    }
  }

  // map a watch update to per-member doc changes. veilid includes the changed
  // value inline only for a single-subkey change; when it coalesces several
  // subkeys changed within one flush window (two members editing at once) it
  // sends no inline value and expects the reader to re-read the range. fetch
  // those subkeys in parallel rather than serially or dropping the update.
  Stream<DocChange> _toChanges(VeilidUpdateValueChange u) async* {
    final key = u.key;
    final keyStr = key.toString();
    if (u.count == 0 && _openRefs.containsKey(keyStr)) {
      unawaited(
        _rc
            .watchDHTValues(key, subkeys: _kMemberDataSubkeys)
            .catchError((_) => false),
      );
    }
    final inline = u.value?.data;
    final subkeys = [
      for (final range in u.subkeys)
        for (var sk = range.low; sk <= range.high; sk++)
          if (sk % kSubkeysPerMember == 0) sk,
    ];
    if (subkeys.isEmpty) return;
    if (inline != null) {
      final decoded = utf8.decode(inline);
      for (final sk in subkeys) {
        debugPrint(
          'VEILIST_CHANGE ${_short(keyStr)} '
          'member=${sk ~/ kSubkeysPerMember} inline=true got=true',
        );
        yield (
          recordKey: keyStr,
          memberIndex: sk ~/ kSubkeysPerMember,
          json: decoded,
        );
      }
      return;
    }
    final fetched = await Future.wait(
      subkeys.map((sk) async {
        Uint8List? data;
        try {
          data = (await _rc.getDHTValue(key, sk, forceRefresh: true))?.data;
        } on VeilidAPIExceptionTryAgain {
          // transient; retried on the next update or a periodic refresh.
        }
        debugPrint(
          'VEILIST_CHANGE ${_short(keyStr)} '
          'member=${sk ~/ kSubkeysPerMember} inline=false got=${data != null}',
        );
        return (sk: sk, data: data);
      }),
    );
    for (final entry in fetched) {
      if (entry.data != null) {
        yield (
          recordKey: keyStr,
          memberIndex: entry.sk ~/ kSubkeysPerMember,
          json: utf8.decode(entry.data!),
        );
      }
    }
  }

  @override
  Future<bool> hasPendingWrites(String recordKey) async {
    try {
      final report = await _rc.inspectDHTRecord(
        RecordKey.fromString(recordKey),
      );
      return report.offlineSubkeys.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> closeRecord(String recordKey) async {
    final refs = _openRefs[recordKey] ?? 0;
    if (refs == 0) return;
    if (refs > 1) {
      _openRefs[recordKey] = refs - 1;
      return;
    }
    _openRefs.remove(recordKey);
    _memberCounts.remove(recordKey);
    _publishedRoutes.removeWhere((k, _) => k.startsWith('$recordKey/'));
    await _rc.closeDHTRecord(RecordKey.fromString(recordKey));
    if (_openRefs.isEmpty) await _releaseAllRoutes();
  }

  @override
  Future<void> deleteRecord(String recordKey) async {
    final key = RecordKey.fromString(recordKey);
    _openRefs.remove(recordKey);
    _memberCounts.remove(recordKey);
    _publishedRoutes.removeWhere((k, _) => k.startsWith('$recordKey/'));
    await _rc.closeDHTRecord(key);
    await _rc.deleteDHTRecord(key);
    if (_openRefs.isEmpty) await _releaseAllRoutes();
  }

  void dispose() {
    _routeChangeSub?.cancel();
    _routeChangeSub = null;
  }
}

class _InFlightRead {
  _InFlightRead({required this.verifyHeld});

  final bool verifyHeld;
  Future<DocsRead>? future;
  final List<ReadProgressCallback> _listeners = [];
  ReadProgress? _latest;

  void attach(ReadProgressCallback? cb) {
    if (cb == null) return;
    _listeners.add(cb);
    if (_latest != null) cb(_latest!);
  }

  void emit(ReadProgress progress) {
    _latest = progress;
    for (final cb in _listeners) {
      cb(progress);
    }
  }
}
