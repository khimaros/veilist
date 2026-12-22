// a local-only ListNetwork for a list created on this device but not yet shared
// (R8): edits persist on-device and nothing touches the veilid dht. the backing
// store is the creator's single MemberDoc json; on the first share the
// repository publishes it to a real record and swaps in the veilid network.

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'list_network.dart';

class LocalListNetwork implements ListNetwork {
  LocalListNetwork({required String? doc, required this.onWrite}) : _doc = doc;

  String? _doc;

  /// called with the creator's doc json whenever it changes, so the repository
  /// can persist it.
  final void Function(String json) onWrite;

  // a purely local list never changes remotely, so this notifier never fires.
  static final ChangeNotifier _never = ChangeNotifier();

  @override
  bool get isReady => true;

  @override
  String? get connectingDetail => null;

  @override
  Listenable get readiness => _never;

  @override
  Stream<DocChange> get changes => const Stream<DocChange>.empty();

  @override
  Stream<PeerMessage> get peerMessages => const Stream<PeerMessage>.empty();

  @override
  Future<String?> announceRoute(String recordKey, int memberIndex) async =>
      null;

  @override
  Future<Map<int, String>> readPeerRoutes(
    String recordKey,
    Iterable<int> memberIndices,
  ) async => const {};

  @override
  Future<bool> sendPeerMessage(String routeBlob, PeerMessage message) async =>
      false;

  // the creator is the sole member; the doc always lives at subkey 0.
  @override
  Future<int> openRecord(String recordKey, {required String writer}) async => 1;

  // the on-device doc IS the whole list, so a read here is always complete.
  @override
  Future<DocsRead> readDocs(
    String recordKey,
    int memberCount, {
    bool forceRefresh = false,
    bool verifyHeld = false,
    ReadProgressCallback? onProgress,
  }) async =>
      (docs: _doc == null ? const <int, String>{} : {0: _doc!}, complete: true);

  @override
  Future<String?> readMemberDoc(String recordKey, int memberIndex) async =>
      memberIndex == 0 ? _doc : null;

  @override
  Future<String?> writeDoc(
    String recordKey,
    int memberIndex,
    String json,
  ) async {
    _doc = json;
    onWrite(json);
    return null;
  }

  @override
  Future<bool> hasPendingWrites(String recordKey) async => false;

  @override
  Future<void> closeRecord(String recordKey) async {}

  @override
  Future<void> deleteRecord(String recordKey) async {}

  @override
  Future<CreatedRecord> createRecord() async =>
      throw UnsupportedError('a local list has no dht record');
}
