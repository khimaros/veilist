// how a list is laid out across a veilid dht record's subkeys (see DESIGN.md).
//
// the record uses a SMPL schema with oCnt=0 (no owner subkeys) and MAX_MEMBERS
// pre-allocated member slots. member i owns the subkey range
// [i*SUBKEYS_PER_MEMBER, (i+1)*SUBKEYS_PER_MEMBER); v1 writes only the first
// subkey of the range. keeping every write inside one member's own range means
// a device never has to switch writers - it writes only its own slot.

import 'dart:convert';

import '../models/crdt.dart';

/// pre-allocated collaborator slots per list. the SMPL schema is immutable, so
/// this is the hard cap on distinct members (see DESIGN.md limitations).
const int kMaxMembers = 16;

/// subkeys reserved per member. subkey 0 of the range carries the member's crdt
/// doc; subkey 1 carries the member's ephemeral private route for live p2p sync.
const int kSubkeysPerMember = 2;

/// there are no owner subkeys; list metadata lives in the creator's member doc.
const int kOwnerSubkeys = 0;

/// veilid's hard per-subkey payload ceiling (MAX_SUBKEY_SIZE in veilid-core).
const int kMaxSubkeyBytes = 32768;

/// compaction budget kept safely under [kMaxSubkeyBytes] so new edits never
/// hit veilid's subkey size limit.
const int kTargetSubkeyBytes = 28672;

/// how long a tombstone is retained before age-based gc may drop it (once no
/// other member asserts `present: true`).
const Duration kTombstoneRetention = Duration(days: 7);

/// spacing between integer item orders when inserting at list ends or
/// re-spacing after adjacent-order collisions, so reorders touch 1 item.
const int kOrderStep = 1024;

/// the subkey a member writes its contribution to.
int memberDataSubkey(int memberIndex) => memberIndex * kSubkeysPerMember;

/// the subkey a member publishes its ephemeral private route blob to.
int memberRouteSubkey(int memberIndex) => memberIndex * kSubkeysPerMember + 1;

/// one member's on-the-wire payload: its item contributions plus an optional
/// list title, a last-writer-wins field any member may set. the fold takes the
/// greatest-ts title across all members.
class MemberDoc {
  MemberDoc({this.title, Contribution? contribution})
    : contribution = contribution ?? Contribution();

  Lww<String>? title;
  final Contribution contribution;

  /// merge a freshly read copy of this member's doc into the one we hold,
  /// per-field greatest ts, so a stale read cannot walk the view backwards.
  MemberDoc mergedWith(MemberDoc o) => MemberDoc(
    title: Lww.pick(title, o.title),
    contribution: contribution.mergedWith(o.contribution),
  );

  /// true if this doc holds any title or item assertion strictly newer than
  /// (or absent from) [o].
  bool hasNewerThan(MemberDoc? o) =>
      Lww.isAhead(title, o?.title) ||
      contribution.hasNewerThan(o?.contribution);

  /// compact deleted-item history to keep this doc small and safely under
  /// veilid's [kMaxSubkeyBytes] limit.
  ///
  /// - strips dead `text`/`state`/`order` fields from tombstoned items right away.
  /// - when [allDocs] is provided (a whole view), drops non-tombstone assertions
  ///   (and losing `present: true` entries) for dead items, and prunes
  ///   tombstones older than [retention] once no other member asserts
  ///   `present: true`.
  /// - if the encoded json still exceeds [maxBytes], drops the oldest safe
  ///   tombstones until it fits.
  ({MemberDoc doc, bool changed}) compact({
    required Map<int, MemberDoc> allDocs,
    required int selfMember,
    required int nowMicros,
    int maxBytes = kTargetSubkeyBytes,
    Duration retention = kTombstoneRetention,
  }) {
    final hasWholeView = allDocs.isNotEmpty;
    final foldedPresent = <String, Lww<bool>>{};
    final otherPresentTrue = <String>{};
    if (hasWholeView) {
      allDocs.forEach((member, doc) {
        doc.contribution.items.forEach((id, a) {
          final p = a.present;
          if (p == null) return;
          foldedPresent[id] = Lww.pick(foldedPresent[id], p)!;
          if (member != selfMember && p.value) otherPresentTrue.add(id);
        });
      });
    }

    var changed = false;
    final nextItems = <String, ItemAssertion>{};
    final retentionMicros = retention.inMicroseconds;

    contribution.items.forEach((id, a) {
      final isDead = hasWholeView
          ? foldedPresent[id]?.value != true
          : a.present?.value == false;
      if (!isDead) {
        nextItems[id] = a;
        return;
      }
      if (a.present?.value != false) {
        // orphan text/state/order or losing present:true beaten by a peer's
        // newer tombstone: safe to drop immediately.
        changed = true;
        return;
      }
      final tombTs = a.present!.ts;
      final canDrop = hasWholeView && !otherPresentTrue.contains(id);
      if (canDrop && nowMicros - tombTs.micros >= retentionMicros) {
        changed = true;
        return;
      }
      if (a.text != null || a.state != null || a.order != null) {
        changed = true;
        nextItems[id] = ItemAssertion(present: a.present);
      } else {
        nextItems[id] = a;
      }
    });

    final result = MemberDoc(
      title: title,
      contribution: Contribution(nextItems),
    );
    if (_encodedBytes(result) > maxBytes) {
      final droppable = <MapEntry<String, LogicalTs>>[];
      nextItems.forEach((id, a) {
        if (a.present?.value == false && !otherPresentTrue.contains(id)) {
          droppable.add(MapEntry(id, a.present!.ts));
        }
      });
      droppable.sort((x, y) => x.value.compareTo(y.value));
      for (final entry in droppable) {
        if (_encodedBytes(result) <= maxBytes) break;
        nextItems.remove(entry.key);
        changed = true;
      }
    }
    return (doc: changed ? result : this, changed: changed);
  }

  static int _encodedBytes(MemberDoc doc) =>
      utf8.encode(jsonEncode(doc.toJson())).length;

  /// every timestamp in this doc, for advancing a [HybridClock] past what we
  /// have seen from other devices.
  Iterable<LogicalTs> get timestamps => [
    if (title != null) title!.ts,
    ...contribution.timestamps,
  ];

  Map<String, dynamic> toJson() => {
    if (title != null) 't': {'v': title!.value, 't': title!.ts.toJson()},
    'i': contribution.toJson(),
  };

  factory MemberDoc.fromJson(Map<String, dynamic> j) {
    final t = j['t'];
    return MemberDoc(
      title: t == null
          ? null
          : Lww<String>(t['v'] as String, LogicalTs.fromJson(t['t'] as List)),
      contribution: Contribution.fromJson(
        (j['i'] ?? const {}) as Map<String, dynamic>,
      ),
    );
  }
}

/// fold a set of member docs into the visible list title and items. the title
/// is the greatest-ts assertion across docs (in practice the creator's).
({String title, List<ListItem> items}) foldDocs(Iterable<MemberDoc> docs) {
  Lww<String>? title;
  final contributions = <Contribution>[];
  for (final d in docs) {
    title = Lww.pick(title, d.title);
    contributions.add(d.contribution);
  }
  return (title: title?.value ?? '', items: foldList(contributions));
}
