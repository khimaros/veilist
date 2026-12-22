import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:veilist/data/dht_layout.dart';
import 'package:veilist/models/crdt.dart';
import 'package:veilist/models/item_state.dart';

// ts helper: bigger `m` => later. `member` is the tiebreak.
LogicalTs ts(int m, [int member = 0]) => LogicalTs(m, member);

void main() {
  group('foldList', () {
    test('a single member add shows one visible item', () {
      final c = Contribution()..addItem('a', 'milk', ts(1));
      final list = foldList([c]);
      expect(list.length, 1);
      expect(list.single.text, 'milk');
      expect(list.single.state, ItemState.unstarted);
    });

    test('later ts wins on the same field', () {
      final c = Contribution()
        ..addItem('a', 'milk', ts(1))
        ..setText('a', 'oat milk', ts(5));
      expect(foldList([c]).single.text, 'oat milk');
    });

    test('concurrent edits to different fields both survive', () {
      // member 0 renames the item; member 1 marks it complete, no field overlap.
      final a = Contribution()
        ..addItem('x', 'bread', ts(1, 0))
        ..setText('x', 'sourdough', ts(3, 0));
      final b = Contribution()..setState('x', ItemState.complete, ts(2, 1));
      final item = foldList([a, b]).single;
      expect(item.text, 'sourdough');
      expect(item.state, ItemState.complete);
    });

    test('member-index breaks equal-micros ties deterministically', () {
      final a = Contribution()..addItem('x', 'from-a', ts(9, 0));
      final b = Contribution()..addItem('x', 'from-b', ts(9, 1));
      // equal micros -> higher member index wins.
      expect(foldList([a, b]).single.text, 'from-b');
    });

    test('a remove tombstones the item across the fold', () {
      final a = Contribution()..addItem('x', 'eggs', ts(1, 0));
      final b = Contribution()..removeItem('x', ts(2, 1));
      expect(foldList([a, b]), isEmpty);
    });

    test('a re-add after a remove wins when its ts is greater', () {
      final a = Contribution()..addItem('x', 'eggs', ts(1, 0));
      final b = Contribution()..removeItem('x', ts(2, 1));
      a.addItem('x', 'eggs', ts(3, 0));
      expect(foldList([a, b]).length, 1);
    });

    test('items sort by order then id', () {
      final c = Contribution()
        ..addItem('b', 'second', ts(10))
        ..addItem('a', 'first', ts(5));
      final ids = foldList([c]).map((i) => i.id).toList();
      expect(ids, ['a', 'b']); // order defaults to creation micros
    });

    test('fold is independent of contribution order', () {
      final a = Contribution()..addItem('x', 'v-a', ts(1, 0));
      final b = Contribution()..setText('x', 'v-b', ts(2, 1));
      final forward = foldList([a, b]).single.text;
      final backward = foldList([b, a]).single.text;
      expect(forward, backward);
      expect(forward, 'v-b');
    });
  });

  group('json roundtrip', () {
    test('a contribution survives encode/decode unchanged', () {
      final c = Contribution()
        ..addItem('x', 'cheese', ts(1, 2))
        ..setState('x', ItemState.blocked, ts(4, 2))
        ..addItem('y', 'wine', ts(2, 2))
        ..removeItem('y', ts(6, 2));

      final wire = jsonEncode(c.toJson());
      final back = Contribution.fromJson(
        jsonDecode(wire) as Map<String, dynamic>,
      );

      final before = foldList([c]);
      final after = foldList([back]);
      expect(after.length, before.length);
      expect(after.single.id, 'x');
      expect(after.single.state, ItemState.blocked);
    });
  });

  group('HybridClock', () {
    test('an edit made after seeing a peer wins, however skewed our clock', () {
      // the whole point: our wall clock is an hour behind the peer's, but we
      // have SEEN their edit, so ours is causally later and must sort later.
      // under plain wall-clock ordering our edit would lose and vanish.
      final peerEdit = LogicalTs(3600 * 1000000, 1);
      final ours = HybridClock(physicalNow: () => 1000);
      ours.observe(peerEdit);
      expect(ours.now(0) > peerEdit, isTrue);
    });

    test('two edits in the same microsecond still order', () {
      final clock = HybridClock(physicalNow: () => 500);
      final first = clock.now(0);
      expect(clock.now(0) > first, isTrue);
    });

    test('the wall clock drives ordering once it moves on', () {
      var physical = 100;
      final clock = HybridClock(physicalNow: () => physical);
      final first = clock.now(0);
      physical = 200;
      final second = clock.now(0);
      expect(second > first, isTrue);
      expect(second.micros, 200);
      expect(second.counter, 0, reason: 'a fresh microsecond resets the count');
    });

    test('observing an older peer timestamp never moves us backwards', () {
      final clock = HybridClock(physicalNow: () => 5000);
      final ahead = clock.now(0);
      clock.observe(const LogicalTs(1, 9));
      expect(clock.now(0) > ahead, isTrue);
    });

    test('a timestamp round-trips, and a pre-clock one still parses', () {
      const stamped = LogicalTs(5, 1, 7);
      expect(LogicalTs.fromJson(stamped.toJson()).compareTo(stamped), 0);
      // written by a client built before hybrid clocks: two fields, no counter.
      final legacy = LogicalTs.fromJson([5, 1]);
      expect(legacy.micros, 5);
      expect(legacy.member, 1);
      expect(legacy.counter, 0);
      // and such a client reads ours as the wall-clock ts it understands.
      expect(stamped.toJson()[0], 5);
      expect(stamped.toJson()[1], 1);
    });
  });

  group('foldDigest', () {
    test('the same folded view always digests the same', () {
      final c = Contribution()
        ..addItem('a', 'milk', ts(1))
        ..addItem('b', 'eggs', ts(2));
      expect(foldDigest(foldList([c])), foldDigest(foldList([c])));
    });

    test('a change to an item or its state moves the digest', () {
      final c = Contribution()..addItem('a', 'milk', ts(1));
      final base = foldDigest(foldList([c]));

      final renamed = Contribution()
        ..addItem('a', 'milk', ts(1))
        ..setText('a', 'oat milk', ts(2));
      expect(foldDigest(foldList([renamed])), isNot(base));

      final ticked = Contribution()
        ..addItem('a', 'milk', ts(1))
        ..setState('a', ItemState.complete, ts(2));
      expect(foldDigest(foldList([ticked])), isNot(base));
    });

    test('adding and removing an item leaves the digest where it started', () {
      // an undone change reads as no change, which is the point of digesting
      // the view rather than comparing timestamps.
      final c = Contribution()..addItem('a', 'milk', ts(1));
      final base = foldDigest(foldList([c]));
      c.addItem('b', 'eggs', ts(2));
      expect(foldDigest(foldList([c])), isNot(base));
      c.removeItem('b', ts(3));
      expect(foldDigest(foldList([c])), base);
    });

    test('a reorder moves the digest', () {
      final c = Contribution()
        ..addItem('a', 'milk', ts(1))
        ..addItem('b', 'eggs', ts(2));
      final base = foldDigest(foldList([c]));
      c.setOrder('b', -1, ts(3));
      expect(foldDigest(foldList([c])), isNot(base));
    });

    test('field boundaries cannot be forged by item text', () {
      // one item reading "ab" must not digest like one reading "a" whose id
      // absorbed the "b", or a rename shuffling characters across the two
      // would go unnoticed.
      final joined = Contribution()..addItem('i', 'ab', ts(1));
      final split = Contribution()..addItem('ib', 'a', ts(1));
      expect(
        foldDigest(foldList([joined])),
        isNot(foldDigest(foldList([split]))),
      );
    });
  });

  group('MemberDoc.compact', () {
    const day = Duration(days: 1);
    final now = const Duration(days: 30).inMicroseconds;

    test('strips dead text/state/order fields from tombstones immediately', () {
      final recent = LogicalTs(now - day.inMicroseconds, 0);
      final doc = MemberDoc(
        contribution: Contribution()
          ..addItem('a', 'milk', recent)
          ..setState('a', ItemState.complete, recent)
          ..removeItem('a', LogicalTs(recent.micros + 1, 0)),
      );
      final res = doc.compact(allDocs: {0: doc}, selfMember: 0, nowMicros: now);
      expect(res.changed, isTrue);
      final a = res.doc.contribution.items['a']!;
      expect(a.present?.value, isFalse);
      expect(a.text, isNull);
      expect(a.state, isNull);
      expect(a.order, isNull);
    });

    test('prunes old tombstones only when no other member asserts present', () {
      final old = LogicalTs(now - (day * 10).inMicroseconds, 0);
      final peerOld = LogicalTs(now - (day * 11).inMicroseconds, 1);
      final mine = MemberDoc(
        contribution: Contribution()
          ..removeItem('solo', old)
          ..removeItem('peer_created', old),
      );
      final peer = MemberDoc(
        contribution: Contribution()
          ..addItem('peer_created', 'still in peer doc', peerOld),
      );

      final res = mine.compact(
        allDocs: {0: mine, 1: peer},
        selfMember: 0,
        nowMicros: now,
      );
      expect(res.doc.contribution.items.containsKey('solo'), isFalse);
      expect(
        res.doc.contribution.items['peer_created']?.present?.value,
        isFalse,
        reason: 'must keep tombstone while peer still asserts present: true',
      );
    });

    test(
      'drops losing present:true and orphan fields for peer-deleted items',
      () {
        final t1 = LogicalTs(now - day.inMicroseconds, 0);
        final t2 = LogicalTs(t1.micros + 10, 1);
        final alice = MemberDoc(
          contribution: Contribution()
            ..addItem('x', 'eggs', t1)
            ..setOrder('orphan', 5, t1),
        );
        final bob = MemberDoc(
          contribution: Contribution()..removeItem('x', t2),
        );

        final res = alice.compact(
          allDocs: {0: alice, 1: bob},
          selfMember: 0,
          nowMicros: now,
        );
        expect(res.doc.contribution.items, isEmpty);
      },
    );

    test('enforces byte budget by pruning oldest safe tombstones first', () {
      final c = Contribution()..addItem('live', 'keep me', LogicalTs(now, 0));
      for (var i = 0; i < 60; i++) {
        final t = LogicalTs(now - (60 - i) * 1000, 0);
        c.removeItem('dead-$i', t);
      }
      final doc = MemberDoc(contribution: c);
      final res = doc.compact(
        allDocs: {0: doc},
        selfMember: 0,
        nowMicros: now,
        maxBytes: 1200,
      );
      expect(
        utf8.encode(jsonEncode(res.doc.toJson())).length,
        lessThanOrEqualTo(1200),
      );
      expect(res.doc.contribution.items.containsKey('live'), isTrue);
      // newest tombstone survives longer than oldest.
      expect(res.doc.contribution.items.containsKey('dead-0'), isFalse);
    });
  });
}
