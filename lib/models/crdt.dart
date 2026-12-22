// the collaborative list crdt (see DESIGN.md "the crdt"). every member writes
// only its own contribution map; any reader folds all members' maps into the
// visible list. item fields are independent last-writer-wins registers, so one
// member toggling a state never clobbers another's concurrent text edit.

import 'item_state.dart';

/// fnv-1a offset basis and prime, 32 bit.
const int _kDigestBasis = 0x811c9dc5;
const int _kDigestPrime = 0x01000193;

/// a hybrid logical timestamp: wall-clock microseconds, a counter, and the
/// member index as a final tiebreak, compared lexicographically in that order.
///
/// the counter is what frees ordering from the devices' clocks agreeing. a
/// device advances its clock past every timestamp it observes (see
/// [HybridClock]), so an edit made after seeing a peer's edit always carries a
/// greater ts even if this device's wall clock runs behind. only genuinely
/// concurrent edits - where neither side had seen the other - fall through to
/// the arbitrary member tiebreak, which no clock could have ordered anyway.
class LogicalTs implements Comparable<LogicalTs> {
  const LogicalTs(this.micros, this.member, [this.counter = 0]);

  final int micros;
  final int member;
  final int counter;

  @override
  int compareTo(LogicalTs o) {
    if (micros != o.micros) return micros.compareTo(o.micros);
    if (counter != o.counter) return counter.compareTo(o.counter);
    return member.compareTo(o.member);
  }

  bool operator >(LogicalTs o) => compareTo(o) > 0;

  // the counter is APPENDED, so a client built before hybrid clocks reads the
  // first two fields exactly as it always did and ignores the third: it falls
  // back to wall-clock ordering rather than misreading the timestamp.
  List<dynamic> toJson() => [micros, member, counter];

  factory LogicalTs.fromJson(List<dynamic> j) =>
      LogicalTs(j[0] as int, j[1] as int, j.length > 2 ? j[2] as int : 0);
}

/// this device's hybrid logical clock, shared by every list it has open.
///
/// `now()` never returns a timestamp lower than one already issued or observed,
/// so causally-later edits sort later regardless of clock skew between devices.
/// note this ratchets: a peer whose wall clock is wildly ahead drags every
/// device that reads its edits forward with it, and that cannot be undone.
class HybridClock {
  HybridClock({int Function()? physicalNow})
    : _physicalNow =
          physicalNow ?? (() => DateTime.now().microsecondsSinceEpoch);

  /// the device-wide clock. lists share it so a timestamp seen in one list
  /// still orders edits made in another.
  static final HybridClock device = HybridClock();

  final int Function() _physicalNow;

  int _micros = 0;
  int _counter = 0;

  /// stamp a local edit by [member].
  LogicalTs now(int member) {
    final physical = _physicalNow();
    if (physical > _micros) {
      _micros = physical;
      _counter = 0;
    } else {
      _counter++;
    }
    return LogicalTs(_micros, member, _counter);
  }

  /// take note of a timestamp seen from another device, so our next edit sorts
  /// after it.
  void observe(LogicalTs ts) {
    final physical = _physicalNow();
    final highest = [
      _micros,
      ts.micros,
      physical,
    ].reduce((a, b) => a > b ? a : b);
    if (highest == _micros && highest == ts.micros) {
      _counter = (_counter > ts.counter ? _counter : ts.counter) + 1;
    } else if (highest == _micros) {
      _counter++;
    } else if (highest == ts.micros) {
      _counter = ts.counter + 1;
    } else {
      _counter = 0;
    }
    _micros = highest;
  }
}

/// a single last-writer-wins register: a value stamped with the ts at which it
/// was asserted. [pick] keeps whichever of two registers has the greater ts.
class Lww<T> {
  const Lww(this.value, this.ts);

  final T value;
  final LogicalTs ts;

  static Lww<T>? pick<T>(Lww<T>? a, Lww<T>? b) {
    if (a == null) return b;
    if (b == null) return a;
    return b.ts > a.ts ? b : a;
  }

  /// true when [a] holds a value strictly newer than (or absent from) [b].
  static bool isAhead<T>(Lww<T>? a, Lww<T>? b) {
    if (a == null) return false;
    if (b == null) return true;
    return a.ts > b.ts;
  }
}

/// one member's assertions about one item. each field is independent so
/// concurrent edits to different fields all survive the fold.
class ItemAssertion {
  ItemAssertion({this.present, this.text, this.state, this.order});

  Lww<bool>? present;
  Lww<String>? text;
  Lww<ItemState>? state;
  Lww<int>? order;

  /// merge [o] into a new assertion, taking the greater-ts value per field.
  ItemAssertion mergedWith(ItemAssertion o) => ItemAssertion(
    present: Lww.pick(present, o.present),
    text: Lww.pick(text, o.text),
    state: Lww.pick(state, o.state),
    order: Lww.pick(order, o.order),
  );

  /// true if any field in this assertion is strictly newer than in [o].
  bool hasNewerThan(ItemAssertion? o) =>
      Lww.isAhead(present, o?.present) ||
      Lww.isAhead(text, o?.text) ||
      Lww.isAhead(state, o?.state) ||
      Lww.isAhead(order, o?.order);

  Iterable<LogicalTs> get timestamps => [
    for (final f in [present, text, state, order])
      if (f != null) f.ts,
  ];

  Map<String, dynamic> toJson() => {
    if (present != null) 'p': {'v': present!.value, 't': present!.ts.toJson()},
    if (text != null) 'x': {'v': text!.value, 't': text!.ts.toJson()},
    if (state != null) 's': {'v': state!.value.code, 't': state!.ts.toJson()},
    if (order != null) 'o': {'v': order!.value, 't': order!.ts.toJson()},
  };

  factory ItemAssertion.fromJson(Map<String, dynamic> j) {
    Lww<V>? read<V>(String k, V Function(dynamic) conv) {
      final f = j[k];
      if (f == null) return null;
      return Lww<V>(conv(f['v']), LogicalTs.fromJson(f['t'] as List<dynamic>));
    }

    return ItemAssertion(
      present: read('p', (v) => v as bool),
      text: read('x', (v) => v as String),
      state: read('s', (v) => ItemState.fromCode(v as String)),
      order: read('o', (v) => v as int),
    );
  }
}

/// one member's whole contribution: a map of item id to that member's latest
/// assertions. this is the payload written to the member's dht subkey. it is
/// self-compacting - it only ever holds the latest assertion per field.
class Contribution {
  Contribution([Map<String, ItemAssertion>? items])
    : items = items ?? <String, ItemAssertion>{};

  final Map<String, ItemAssertion> items;

  ItemAssertion _at(String id) => items.putIfAbsent(id, ItemAssertion.new);

  void addItem(String id, String text, LogicalTs ts) {
    final a = _at(id)
      ..present = Lww(true, ts)
      ..text = Lww(text, ts)
      ..order = Lww(ts.micros, ts);
    a.state ??= Lww(ItemState.unstarted, ts);
  }

  void setText(String id, String text, LogicalTs ts) =>
      _at(id).text = Lww(text, ts);

  void setState(String id, ItemState state, LogicalTs ts) =>
      _at(id).state = Lww(state, ts);

  void setOrder(String id, int order, LogicalTs ts) =>
      _at(id).order = Lww(order, ts);

  void removeItem(String id, LogicalTs ts) => _at(id).present = Lww(false, ts);

  /// merge [o] into a new contribution, per item and per field. a reader uses
  /// this to fold a freshly read copy of a member's doc into the copy it holds:
  /// a dht read can return an OLDER version of a subkey (whichever replica
  /// answers), and replacing rather than merging would step the view backwards.
  Contribution mergedWith(Contribution o) {
    final merged = <String, ItemAssertion>{...items};
    o.items.forEach((id, a) {
      final cur = merged[id];
      merged[id] = cur == null ? a : cur.mergedWith(a);
    });
    return Contribution(merged);
  }

  /// true if any item field here is strictly newer than (or absent from) [o].
  bool hasNewerThan(Contribution? o) {
    final other = o?.items;
    for (final entry in items.entries) {
      if (entry.value.hasNewerThan(other?[entry.key])) return true;
    }
    return false;
  }

  Iterable<LogicalTs> get timestamps =>
      items.values.expand((a) => a.timestamps);

  Map<String, dynamic> toJson() => items.map((k, v) => MapEntry(k, v.toJson()));

  factory Contribution.fromJson(Map<String, dynamic> j) => Contribution(
    j.map(
      (k, v) => MapEntry(k, ItemAssertion.fromJson(v as Map<String, dynamic>)),
    ),
  );
}

/// a materialized item after folding every member's contributions.
class ListItem {
  const ListItem({
    required this.id,
    required this.text,
    required this.state,
    required this.order,
  });

  final String id;
  final String text;
  final ItemState state;
  final int order;
}

/// fold every member's contribution into the visible, ordered list. pure and
/// deterministic: the same set of contributions always yields the same list,
/// regardless of merge order.
List<ListItem> foldList(Iterable<Contribution> contributions) {
  final merged = <String, ItemAssertion>{};
  for (final c in contributions) {
    c.items.forEach((id, a) {
      final cur = merged[id];
      merged[id] = cur == null ? a : cur.mergedWith(a);
    });
  }

  final items = <ListItem>[];
  merged.forEach((id, a) {
    if (a.present?.value != true) return; // absent or tombstoned
    items.add(
      ListItem(
        id: id,
        text: a.text?.value ?? '',
        state: a.state?.value ?? ItemState.unstarted,
        order: a.order?.value ?? 0,
      ),
    );
  });

  items.sort(
    (x, y) =>
        x.order != y.order ? x.order.compareTo(y.order) : x.id.compareTo(y.id),
  );
  return items;
}

/// a stable digest of the folded items, for telling whether a list changed
/// since the user last had it on screen (R17).
///
/// the title is deliberately left out: the listing already renders it, so a
/// rename is visible there without a mark - and including it would make your
/// own rename from the listing come back as somebody else's change.
///
/// rolled by hand because it is PERSISTED: dart's string hashing is not
/// promised to be stable across vm versions, and a digest that shifts under the
/// app would mark every list changed after an upgrade. comparing digests rather
/// than timestamps also means a change and its undo read as no change at all,
/// and needs nothing to be true about the devices' clocks.
String foldDigest(Iterable<ListItem> items) {
  var h = _kDigestBasis;
  // a field boundary that item text cannot forge, so "ab" + "c" and "a" + "bc"
  // do not digest alike.
  void mix(String s) {
    for (var i = 0; i < s.length; i++) {
      h = ((h ^ s.codeUnitAt(i)) * _kDigestPrime) & 0xffffffff;
    }
    h = ((h ^ 0) * _kDigestPrime) & 0xffffffff;
  }

  for (final item in items) {
    mix(item.id);
    mix(item.text);
    mix(item.state.code);
  }
  return h.toRadixString(16);
}
