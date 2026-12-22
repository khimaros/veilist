// tests VeilidListNetwork's dht interaction: narrow subkey inspection,
// sequence-aware local vs network reads, parallel stale fetches, coalesced
// concurrent forced reads, and fast failure when unready.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:veilid/veilid.dart';
import 'package:veilist/data/dht_layout.dart';
import 'package:veilist/data/list_network.dart';
import 'package:veilist/veilid/veilid_service.dart';

const String _kRecordKey = 'VLD0:aXQtaXMtYS1yZWNvcmQta2V5';
const String _kWriterKey = 'VLD0:cHVibGljLWtleQ:c2VjcmV0LWtleQ';
const String _kOwnerKey = 'VLD0:b3duZXIta2V5';

// minimal routing context fake recording inspect and get calls.
class _FakeRoutingContext implements VeilidRoutingContext {
  List<ValueSubkeyRange>? lastInspectedSubkeys;
  List<ValueSubkeyRange>? lastWatchedSubkeys;
  int inspectCalls = 0;
  int openCalls = 0;
  int closeCalls = 0;
  Completer<void>? openGate;
  final List<({int subkey, bool forceRefresh})> gets = [];
  int inFlightGets = 0;
  int maxInFlightGets = 0;
  Duration getDelay = Duration.zero;
  Completer<void>? inspectGate;
  bool failOpenWithTryAgain = false;

  Map<int, int> localSeqs = {};
  Map<int, int> networkSeqs = {};
  Map<int, String> values = {};
  ValueData? setResult;
  final List<({int subkey, Uint8List data})> sets = [];
  final List<({Target target, Uint8List message})> sentMessages = [];
  bool failAppMessage = false;

  @override
  Future<ValueData?> setDHTValue(
    RecordKey key,
    int subkey,
    Uint8List data, {
    SetDHTValueOptions? options,
  }) async {
    sets.add((subkey: subkey, data: data));
    return setResult;
  }

  @override
  Future<void> appMessage(Target target, Uint8List message) async {
    if (failAppMessage) {
      throw const VeilidAPIExceptionNoConnection('dead route');
    }
    sentMessages.add((target: target, message: message));
  }

  @override
  Future<DHTRecordDescriptor> openDHTRecord(
    RecordKey key, {
    KeyPair? writer,
    OpenDHTRecordOptions? options,
  }) async {
    if (failOpenWithTryAgain) {
      throw const VeilidAPIExceptionTryAgain('offline');
    }
    openCalls++;
    await openGate?.future;
    return DHTRecordDescriptor(
      key: key,
      owner: PublicKey.fromString(_kOwnerKey),
      schema: DHTSchema.smpl(
        oCnt: kOwnerSubkeys,
        members: [
          for (var i = 0; i < kMaxMembers; i++)
            DHTSchemaMember(
              mKey: BareMemberId.fromBytes(Uint8List(32)),
              mCnt: kSubkeysPerMember,
            ),
        ],
      ),
    );
  }

  @override
  Future<bool> watchDHTValues(
    RecordKey key, {
    List<ValueSubkeyRange>? subkeys,
    Timestamp? expiration,
    int? count,
  }) async {
    lastWatchedSubkeys = subkeys;
    return true;
  }

  @override
  Future<DHTRecordReport> inspectDHTRecord(
    RecordKey key, {
    List<ValueSubkeyRange>? subkeys,
    DHTReportScope scope = DHTReportScope.local,
  }) async {
    inspectCalls++;
    lastInspectedSubkeys = subkeys;
    await inspectGate?.future;
    final ranges =
        subkeys ??
        [
          const ValueSubkeyRange(
            low: 0,
            high: kMaxMembers * kSubkeysPerMember - 1,
          ),
        ];
    final local = <int?>[];
    final network = <int?>[];
    for (final r in ranges) {
      for (var sk = r.low; sk <= r.high; sk++) {
        local.add(localSeqs[sk]);
        network.add(scope == DHTReportScope.local ? null : networkSeqs[sk]);
      }
    }
    return DHTRecordReport(
      subkeys: ranges,
      offlineSubkeys: const [],
      localSeqs: local,
      networkSeqs: network,
    );
  }

  @override
  Future<ValueData?> getDHTValue(
    RecordKey key,
    int subkey, {
    bool forceRefresh = false,
  }) async {
    gets.add((subkey: subkey, forceRefresh: forceRefresh));
    inFlightGets++;
    if (inFlightGets > maxInFlightGets) maxInFlightGets = inFlightGets;
    try {
      if (getDelay > Duration.zero) await Future<void>.delayed(getDelay);
      final text = values[subkey];
      if (text == null) return null;
      return ValueData(
        seq: networkSeqs[subkey] ?? localSeqs[subkey] ?? 0,
        data: Uint8List.fromList(utf8.encode(text)),
        writer: PublicKey.fromString(_kOwnerKey),
      );
    } finally {
      inFlightGets--;
    }
  }

  @override
  Future<void> closeDHTRecord(RecordKey key) async {
    closeCalls++;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('forced readDocs inspects only member data subkeys', () async {
    final rc = _FakeRoutingContext()
      ..networkSeqs = {0: 0}
      ..values = {0: '{"i":{}}'};
    final net = VeilidListNetwork(
      VeilidService.instance,
      routingContext: () => rc,
    );

    await net.readDocs(_kRecordKey, kMaxMembers, forceRefresh: true);

    expect(rc.lastInspectedSubkeys, [
      for (var i = 0; i < kMaxMembers; i++)
        ValueSubkeyRange.single(memberDataSubkey(i)),
    ]);
  });

  test('forced readDocs reads locally when localSeq matches networkSeq and '
      'fetches stale subkeys in parallel', () async {
    final rc = _FakeRoutingContext()
      ..localSeqs = {0: 3, 2: 1}
      ..networkSeqs = {0: 3, 2: 2, 4: 0}
      ..values = {0: '{"i":{}}', 2: '{"i":{}}', 4: '{"i":{}}'}
      ..getDelay = const Duration(milliseconds: 20);
    final net = VeilidListNetwork(
      VeilidService.instance,
      routingContext: () => rc,
    );

    final read = await net.readDocs(
      _kRecordKey,
      kMaxMembers,
      forceRefresh: true,
    );

    expect(read.complete, isTrue);
    expect(read.docs.keys, containsAll([0, 1, 2]));
    // subkey 0 already has seq 3 locally, so it must not fan out to the dht.
    expect(rc.gets.where((g) => g.subkey == 0).single.forceRefresh, isFalse);
    // subkeys 2 and 4 are stale/missing locally and must fetch concurrently.
    expect(rc.maxInFlightGets, greaterThan(1));
  });

  test(
    'concurrent forced readDocs on one record coalesce into one inspect',
    () async {
      final gate = Completer<void>();
      final rc = _FakeRoutingContext()
        ..inspectGate = gate
        ..networkSeqs = {0: 0}
        ..values = {0: '{"i":{}}'};
      final net = VeilidListNetwork(
        VeilidService.instance,
        routingContext: () => rc,
      );

      final a = net.readDocs(_kRecordKey, kMaxMembers, forceRefresh: true);
      final b = net.readDocs(_kRecordKey, kMaxMembers, forceRefresh: true);
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      final results = await Future.wait([a, b]);

      expect(rc.inspectCalls, 1);
      expect(results[0].docs, results[1].docs);
    },
  );

  test('openRecord fails immediately instead of sleeping when unready', () {
    fakeAsync((async) {
      final rc = _FakeRoutingContext()..failOpenWithTryAgain = true;
      // a fresh VeilidService starts in stopped (!isReady).
      final net = VeilidListNetwork(
        VeilidService.instance,
        routingContext: () => rc,
      );

      Object? caught;
      unawaited(
        net.openRecord(_kRecordKey, writer: _kWriterKey).catchError((Object e) {
          caught = e;
          return 0;
        }),
      );
      async.flushMicrotasks();

      expect(caught, isA<VeilidAPIExceptionTryAgain>());
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('openRecord watches only member data subkeys', () async {
    final rc = _FakeRoutingContext();
    final net = VeilidListNetwork(
      VeilidService.instance,
      routingContext: () => rc,
    );

    await net.openRecord(_kRecordKey, writer: _kWriterKey);

    expect(rc.lastWatchedSubkeys, [
      for (var i = 0; i < kMaxMembers; i++)
        ValueSubkeyRange.single(memberDataSubkey(i)),
    ]);
  });

  test(
    'writeDoc returns conflicting network json when setDHTValue rejects',
    () async {
      final conflictJson = '{"i":{"a":{"p":{"v":true,"t":[1,0,0]}}}}';
      final rc = _FakeRoutingContext()
        ..setResult = ValueData(
          seq: 2,
          data: Uint8List.fromList(utf8.encode(conflictJson)),
          writer: PublicKey.fromString(_kOwnerKey),
        );
      final net = VeilidListNetwork(
        VeilidService.instance,
        routingContext: () => rc,
      );

      final returned = await net.writeDoc(_kRecordKey, 0, '{"i":{}}');
      expect(returned, conflictJson);

      // returning our own bytes (majority win on split seq) is not a divergence.
      final same = await net.writeDoc(_kRecordKey, 0, conflictJson);
      expect(same, isNull);
    },
  );

  test(
    'verifyHeld refreshes held subkeys even when localSeq equals networkSeq',
    () async {
      final rc = _FakeRoutingContext()
        ..localSeqs = {0: 3, 2: 1}
        ..networkSeqs = {0: 3, 2: 1}
        ..values = {0: '{"i":{}}', 2: '{"i":{}}'};
      final net = VeilidListNetwork(
        VeilidService.instance,
        routingContext: () => rc,
      );

      await net.readDocs(
        _kRecordKey,
        kMaxMembers,
        forceRefresh: true,
        verifyHeld: true,
      );

      expect(rc.gets.where((g) => g.subkey == 0).single.forceRefresh, isTrue);
      expect(rc.gets.where((g) => g.subkey == 2).single.forceRefresh, isTrue);
    },
  );

  test(
    'concurrent openRecord calls coalesce and keep accurate refcount',
    () async {
      final gate = Completer<void>();
      final rc = _FakeRoutingContext()..openGate = gate;
      final net = VeilidListNetwork(
        VeilidService.instance,
        routingContext: () => rc,
      );

      final a = net.openRecord(_kRecordKey, writer: _kWriterKey);
      final b = net.openRecord(_kRecordKey, writer: _kWriterKey);
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await Future.wait([a, b]);

      expect(rc.openCalls, 1);
      await net.closeRecord(_kRecordKey);
      expect(rc.closeCalls, 0, reason: 'second holder still holds a ref');
      await net.closeRecord(_kRecordKey);
      expect(rc.closeCalls, 1);
    },
  );

  test(
    'announceRoute shares one private route across records and cleans up dead routes',
    () async {
      final rc = _FakeRoutingContext();
      var allocs = 0;
      var imports = 0;
      final released = <String>[];
      final appMsgs = StreamController<VeilidAppMessage>.broadcast();
      final routeChanges =
          StreamController<VeilidUpdateRouteChange>.broadcast();
      final net = VeilidListNetwork(
        VeilidService.instance,
        routingContext: () => rc,
        newPrivateRoute: () async {
          allocs++;
          return RouteBlob(
            routeId: RouteId.fromString('VLD0:cm91dGUtbG9jYWw'),
            blob: Uint8List.fromList([1, 2, 3, 4]),
          );
        },
        importRemotePrivateRoute: (blob) async {
          imports++;
          return RouteId.fromString('VLD0:cm91dGUtcmVtb3Rl');
        },
        releasePrivateRoute: (id) async => released.add(id.toString()),
        appMessages: appMsgs.stream,
        routeChanges: routeChanges.stream,
      );

      await net.openRecord(_kRecordKey, writer: _kWriterKey);
      final b1 = await net.announceRoute(_kRecordKey, 0);
      final b2 = await net.announceRoute(_kRecordKey, 0);
      expect(b1, isNotNull);
      expect(b2, b1);
      expect(allocs, 1, reason: 'must allocate only one shared private route');
      // second announce for same record+member must not rewrite dht subkey.
      expect(rc.sets.where((s) => s.subkey == memberRouteSubkey(0)).length, 1);

      // sendPeerMessage caches imported remote route and releases it on failure.
      final msg = (
        recordKey: _kRecordKey,
        memberIndex: 0,
        docJson: '{"i":{}}',
        routeBlob: b1,
        digest: 'abc',
      );
      expect(await net.sendPeerMessage('AQIDBA', msg), isTrue);
      expect(await net.sendPeerMessage('AQIDBA', msg), isTrue);
      expect(imports, 1);
      expect(rc.sentMessages.length, 2);

      rc.failAppMessage = true;
      expect(await net.sendPeerMessage('AQIDBA', msg), isFalse);
      expect(released, contains('VLD0:cm91dGUtcmVtb3Rl'));

      // closing last open record releases the shared local route.
      await net.closeRecord(_kRecordKey);
      expect(released, contains('VLD0:cm91dGUtbG9jYWw'));

      await appMsgs.close();
      await routeChanges.close();
    },
  );
}
