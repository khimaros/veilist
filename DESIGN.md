# design

how veilist maps "a shared, collaborative list" onto veilid primitives.

## overview

veilist is a single flutter codebase targeting android, ios, linux, and web.
there is no server. every list lives as one veilid dht record. peers read and
write it directly; the web build runs veilid in the browser via wasm, so the
browser fallback is also serverless (R3, R8).

layers (see `lib/`):

- `models/` - pure data and the crdt. no veilid imports, no io. unit-testable.
- `veilid/` - `VeilidService` owns core lifecycle, attach state, the update
  stream, and a routing context.
- `data/` - `ListRepository` maps lists to dht records: create, open, watch,
  write op-logs, materialize. persists the roster via veilid table_db.
  `share_link.dart` builds and parses share links.
- `ui/` - listing page and list detail (state via `ChangeNotifier`), plus
  deep-link/url handling (`link_handler.dart`, `web_url*.dart`).

## why an operation-log crdt

the collaboration model (R4) is "everyone with the link can edit, edits are
attributable and can be ignored". veilid's multi-writer schema (SMPL) gives
each writer an exclusive range of subkeys - two writers never write the same
subkey. that rules out a single shared mutable blob and points straight at a
per-writer log that readers merge.

so each member writes only its own subkeys, and any reader folds all members'
logs into the visible list. attribution is intrinsic (a change is in exactly
one member's subkeys) and ignoring a member is just skipping their subkeys.

## dht record layout

one list = one dht record with a SMPL schema, allocated at creation:

```
DHTSchema.smpl(oCnt: 0, members: [ M_0, M_1, ... M_{N-1} ])
M_i = DHTSchemaMember(mKey: memberPubKey_i, mCnt: kSubkeysPerMember)
```

- N = `kMaxMembers` member slots, pre-allocated. the SMPL schema is immutable
  after creation, so membership capacity is fixed up front. the creator
  generates N member keypairs and keeps every secret locally.
- there are no owner subkeys (`oCnt: 0`); list metadata lives in the creator's
  member doc, not a separate owner range.
- the list **title** is a last-writer-wins field carried in each member's doc;
  the fold takes the greatest-ts title, so any member (not just the creator) can
  rename the list.
- member i owns subkeys `[i*K, (i+1)*K)` where K = `kSubkeysPerMember` (2).
  even subkey `2*i` (`memberDataSubkey`) holds member i's **contribution map**
  (below); odd subkey `2*i + 1` (`memberRouteSubkey`) holds member i's ephemeral
  private route blob (`{"r": "<base64url>", "t": <micros>}`) for live p2p sync
  while the list is open.

sharing hands a distinct unused member keypair to each invitee, so every
collaborator writes a different slot and is individually attributable and
ignorable. capacity is bounded by N; see limitations.

## the crdt (models/)

item fields are independent last-writer-wins registers, so toggling a state
never clobbers a concurrent text edit.

a member's contribution map is `itemId -> { field -> {value, ts} }` for the
fields `present` (bool), `text` (string), `state` (enum), `order` (int). this
map stays compact and safely under veilid's 32,768-byte per-subkey limit
(`kMaxSubkeyBytes`):

- `reorder()` picks a midpoint integer order between the moved item's new
  neighbors (spacing ends by `kOrderStep = 1024`), updating only the 1 moved
  item instead of all N items unless two adjacent orders have no integer gap.
- `MemberDoc.compact` strips dead `text`/`state`/`order` fields from tombstoned
  items immediately, drops orphan assertions and losing `present: true` entries
  for dead items once a whole read is loaded, prunes tombstones older than
  `kTombstoneRetention` (7 days) when no other member asserts `present: true`,
  and enforces a `kTargetSubkeyBytes` (28 KB) safety budget oldest-first.

`ts` is a **hybrid logical timestamp**: `(wallClockMicros, counter,
memberIndex)`, compared lexicographically in that order. plain wall-clock
last-writer-wins would make conflict resolution depend on the devices' clocks
agreeing - an edit made after seeing a peer's change loses whenever the peer's
clock runs ahead - so each device keeps a `HybridClock` that advances past every
timestamp it observes from another member. an edit that could have seen a peer's
edit therefore always carries a greater ts, whatever the skew. edits that are
genuinely concurrent (neither side had seen the other) fall through to the
counter and then the member index: an arbitrary but deterministic order, which
is all any scheme can offer without synchronised clocks. the clock ratchets, so
one peer with a wildly fast clock pulls every device that reads its edits
forward with it.

on the wire the counter is appended - `[micros, member, counter]` - so a client
built before hybrid clocks reads the first two fields as it always did and
ignores the third, degrading to wall-clock ordering rather than misparsing.

a reader **merges** each member's doc into the copy it already holds rather than
replacing it (`MemberDoc.mergedWith`, per-field greatest ts). a dht read is
answered by whichever replica responds, so it can return an older version of a
subkey; replacing would step that member's contribution backwards and the view
would visibly bounce between states as reads alternated. merging makes a view
monotonic: it only ever moves forward.

**fold** (deterministic, pure): merge all members' maps; for each item id and
field pick the assertion with the greatest `ts`. an item is visible iff its
latest `present` is true. its text/state/order come from the latest of each.
items sort by `(order, id)`.

editing = update the field's register in *this device's* map with a fresh ts,
then write the map to this member's subkey.

## item states (R7)

`ItemState` is an enum whose glyphs match the plain-text notation:
`[ ]` new, `[@]` active, `[x]` complete, `[~]` obsolete, `[?]` undecided,
`[!]` blocked, `[>]` deferred. ticking an item off is by far the common case, so
a checkbox tap only moves between complete and new (`toggled`); every other
state is a deliberate choice, made by pressing and holding the item - anywhere
on the row, not just the checkbox - and picking from `ItemState.selectable`
(new, active, complete, blocked). the
remaining states stay in the enum and wire format, so surfacing them later
touches no dht data and no links (R7).

## sharing and links (R1, R2, R3)

a share link carries the record key and one member keypair:

```
app:  veilist://l/<recordKey>?w=<memberKeypair>&m=<memberIndex>
web:  https://<host>/#/l/<recordKey>?w=<memberKeypair>&m=<memberIndex>
```

the web form keeps the capability in the url fragment so it never reaches the
static host. on a device with the app registered for the https host, the os
opens the app (R2); otherwise the browser loads the flutter web build, which
runs veilid in wasm, reads the list, and offers "open in app" (R3). `recordKey`
is a `VLD0:` typed key; `w` is the invitee's writer keypair; `m` is the member
slot it occupies, so the joiner writes the right subkey without inspecting the
schema.

the share dialog renders the https web link as the qr code and primary copy row
(with the `veilist://` app link below it), so scanning from any phone camera
opens either the installed app or the web fallback over https, and the listing
offers a camera scanner (`ui/scan_page.dart`) that reads either form back, so
joining a list can be a point-and-shoot rather than a copy-paste. camera capture
has no
standard-library route, so `qr_code_dart_scan` is the one plugin here (R10): it
drives the flutter camera plugin and decodes in *pure dart* (a zxing port). the
obvious alternative, mobile_scanner, decodes with google's ml kit, which ships
closed-source blobs (`libbarhopper_v3.so`, tflite models) in the apk - barred
from f-droid and izzyondroid, so it is barred here (DISTRIBUTION.md). the
browser cannot stream camera frames to dart, so web scans a still the user
captures while native decodes the live preview. the affordance appears only
where a camera exists (android/ios/web); a refused or absent camera - including
a page served over plain http, where the browser withholds it - lands on the "no
camera available" state, with pasting still open. serving over https (via
veilid's WebTransport + WSS browser transports) unlocks camera scanning in the
web fallback too.

opening a launch link shows a loading screen rather than the listing: on web,
`web/index.html` captures `window.__veilistLaunchUrl` before flutter's router
initializes, `MaterialApp` handles `onGenerateInitialRoutes` and
`didPushRouteInformation` so `/l/...` routes never hit a null `onUnknownRoute`,
and `main` resolves the link (`LinkHandler.initialLink`) before starting the
node, covers the app with a spinner (`MaterialApp.builder`) while the node
attaches and the join runs, then pushes the detail page with a zero-duration
transition and drops the cover.
the cover - so an incoming shared list goes loading -> list without the listing
flashing behind it. a normal launch drops the cover as soon as boot finds no
link and shows the listing immediately while the node connects (local-first).

## persistence

the roster of known lists is stored with veilid's own `openTableDB` (no extra
storage dependency, R10). per list we persist role (owner or member), this
device's writer keypair, this device's own member doc, and - for the creator -
the full member keypair pool and which slots have been handed out, so the
creator can keep inviting across restarts. `loadAll` tolerates a single
unreadable row (e.g. one whose device encryption key was rotated by a reinstall)
rather than dropping the whole roster.

`LocalList.localDoc` holds this device's own `MemberDoc` for every list, not
only unshared ones. `OpenList` writes it before each network write and seeds it
into the fold at open. that is what makes the dht record store not the only copy
of our own contribution (R16): see "losing a member doc" below for what it
costs when it is.

## local until share (R8, R12)

a list created on this device is not published to the dht until it is first
shared. `createList` does no network work: it writes an owner `MemberDoc` (title
only) into `LocalList.localDoc`, under a `local:` placeholder key, and marks the
list `published: false`. an unpublished list is opened with a `LocalListNetwork`
- a `ListNetwork` whose reads/writes hit that on-device doc and never touch
veilid - so creating and editing are instant and leave no network footprint. the
sync chip reads "saved on this device".

the first `shareList` publishes: it creates the real record, writes the
accumulated doc to slot 0, keeps that doc in `localDoc`, and swaps the
placeholder key for the record key, setting `published: true`. because
publishing always writes slot 0, a published record always holds at least one
member doc - which is why a read that comes back with nothing is treated as a
failed read rather than an empty list. the open detail page listens to the repository and, on that
transition, rebuilds its `OpenList` so it switches from the local network to the
dht one and begins syncing. joined lists are always published.

## web / wasm (R3, R8)

the veilid rust core is compiled to `veilid_flutter_bg.wasm` +
`veilid_flutter.js` (via the veilid repo's `wasm_build.sh`) and placed under
`web/wasm/`. the flutter web build loads it and runs a full veilid node in the
page, so the browser talks to the dht directly with no gateway. routing uses
url fragments so share links resolve client-side. a link pasted into an
already-open tab changes only the fragment, which neither flutter nor app_links
reports, so `web_url_web.dart` listens for `hashchange` (pure `dart:js_interop`)
and feeds the new url to the link handler.

loading the wasm node takes a moment, so `web/index.html` paints a dark
background inline on `<html>`/`<body>` (before any css parses, to avoid a white
flash) and shows a spinner splash that reports engine/node progress; the flutter
app removes it once it paints.

## native builds (android/linux)

the veilid rust core is compiled from source into the app during the flutter
build, by the plugin's dart build hook (`hook/build.dart`, through
`native_toolchain_rust`), for android and linux alike; web uses the wasm blob.
the hook can bundle a prebuilt library instead, but only for windows and only
when the environment names one with its sha-256, so our builds always compile
the patched source below.

one patch remains, `scripts/patch_veilid_inspect.sh`, applied after every
`flutter pub get` (`make deps`, both ci jobs) and by `scripts/build_wasm.sh`. a
rebuilder (f-droid) has to run it too to reproduce a release. in veilid
`inspect_dht_record` seeds
`consensus_nodes` with the first peer even when a subkey is unwritten
(`ValueSeqNum::NONE`), then skips every later peer on `if answer_seq.is_some()`
in `inspect_record.rs`. any sparse record with unwritten member slots therefore
never reaches its three-node consensus count on those subkeys and never exits
early (`DoneEarly`), forcing every online inspect to wait out the full 20-peer
fanout (~8-15s). letting `NONE` enter the `Option<u32>` comparison allows three
storage peers agreeing on `NONE` to finish in one round-trip, which took forced
reads from ~11s to under a second. the cost is that a `Some(seq)` supersedes
`NONE` only until consensus: a subkey at consensus takes no more updates and the
fanout stops once all of them are, so an inspect can report a written subkey as
unwritten. a missed peer doc corrects itself on a later reconcile. a missed doc
in this device's own slot would not, because a publish replaces it, so
`OpenList._confirmMine` asks for that slot directly with a full `getDHTValue`
fanout before it treats the slot as empty (R16), in the background so the view
does not wait on it. the script fails loudly if a future veilid release changes
that anchor.

`VeilidService.startup` adds our own bootstrap node, veilid.tech (a
`veilid-server` with direct bootstrap on), to veilid's default list, so a
veilid.net bootstrap outage does not strand the app. veilid expands a bare
hostname (`veilid.tech`) over `bootstrap_protocols` (WSS + WebTransport on port
5150); native builds also add `tcp://veilid.tech:5150`, and non-https web pages
also add `ws://veilid.tech:5150/ws` (omitted on https pages where browsers block
clear `ws://` as mixed content). it serves the foundation-signed records it
bootstrapped from, so it adds a route onto the network rather than a new trust
root (`veilistBootstraps`).

`VeilidService.startup` also opens its shared routing context via
`safeRoutingContext(stability: Stability.lowLatency, sequencing: Sequencing.preferUnordered)`,
which keeps full sender safety routing (R8) while preferring low-rtt UDP relays
over ordered TCP circuits.

the node's own log is the only place network startup failures are named, so
`VeilidService` prints veilid's log at info and above in every build, plus a
`VEILIST_ATTACH` line per attachment change; `adb logcat -s flutter` on a
release install is enough to see why a device will not connect.
`VeilidListNetwork` adds the app's side of sync: `VEILIST_READ` (what a read
found, whether it was complete, how long it took), `VEILIST_WRITE` and
`VEILIST_CHANGE` (each watch update and whether its value arrived).
`--dart-define=VEILIST_VERBOSE=true` lowers it to debug, and
`VEILIST_APP_ID_SUFFIX=.diag` in the environment builds that apk under a second
application id so it installs beside a release whose signing key it lacks.

the android toolchain pins live in `android/settings.gradle.kts` and
`android/gradle/wrapper/gradle-wrapper.properties` (matching the pinned flutter
sdk's defaults, with `android.newDsl=false` and `android.builtInKotlin=false` in
`android/gradle.properties`).

release apks are signed with a persistent key (from `android/key.properties` or
`VEILIST_KEYSTORE*` in ci) rather than the debug key, and the app's version comes
only from `pubspec.yaml`. both exist so a release can be reproduced from its tag
and updated in place; see DISTRIBUTION.md.

`scripts/build_icons.sh` renders every platform icon (android legacy mipmaps,
ios appiconset, web, and the linux hicolor theme) from `docs/media/icon.svg`
(with `docs/media/icon-mono.svg` mirroring the android 13+ monochrome adaptive
layer), so the icon is edited in one place rather than as two dozen pngs.

on linux the icon and the app's NAME come out of the same mechanism: a shell
matches a window to a desktop entry by application id - gtk takes both the
wayland app_id and the x11 WM_CLASS from `g_set_prgname`, which the runner sets
to `com.khimaros.veilist` - and reads the name and icon off that entry. so the
bundle carries `data/applications/com.khimaros.veilist.desktop` and `data/icons`
laid out as they sit under `$PREFIX/share`, generated by cmake from the
application id, and `scripts/install_linux.sh` copies them into `~/.local/share`
and rewrites Exec to the bundle it installed. the bundle ships that script as
`install.sh`, since the release tarball IS the bundle. with no entry to match,
gnome falls back to printing the application id under a generic icon, which is
what it did. the runner also points gtk's icon theme at the bundle's own copy of
the icons, so an uninstalled bundle still gets one under x11; wayland has no
per-window icon protocol, so installing the entry is the only route there.

## surviving a network change

a phone loses signal, leaves airplane mode, or moves between wifi and mobile
data, and the os takes every interface away and hands back new ones. veilid does
not reliably rebuild its network state when that happens: the node stays
attached but cannot reach anything, flaps online/offline for a few seconds, and
then sits bootstrapping forever. measured on an emulator, it never recovered -
the edits queued while it was gone stayed queued, and only restarting the app
brought it back.

so `VeilidService` runs a watchdog. if the node is unusable for `_kStuckAfter`
while we mean to be online, it calls veilid's `debug("network restart")`, which
rebuilds interfaces and sockets with the node still attached, so open records
and their watches survive. it retries no more than every `_kRecoveryRetry`, each
attempt bounded by `_kRecoveryTimeout`, and logs every attempt.

a detach/attach is the wrong tool for this and was tried first: `detach()` does
not return while the network is in this state, so the re-attach never happens,
and it would drop every open record. the watchdog is gated on `_wantOnline`, so
a deliberate detach (the e2e harness's offline hook) is never undone.

## opening a record as a joiner

`createDHTRecord` is local-only, and the creator's `setDHTValue` calls publish
the record and its subkeys to the network. a joiner opening the record for the
first time has never seen it, so `openDHTRecord` must do a network inspect,
which returns the retryable `TryAgain` until the record is reachable.
`VeilidListNetwork.openRecord` therefore retries briefly on `TryAgain` when the
node is online, and fails fast without sleeping when the node is offline so
joining a link with no connection goes straight to the detail screen rather
than blocking for a minute; `OpenList` and `ListRepository` then retry on the
readiness edge and periodic ticks. reads (`getDHTValue`) tolerate `TryAgain`
per subkey and are re-tried on the next refresh.

a joiner also starts read-only, but only the first time. a plain open sees only
locally-populated subkeys, so a *first-ever* join would render empty and invite
edits the real data then overwrites. `OpenList` tracks two flags:
`_loadedFromCache` (the open-time local read or the stored `localDoc` returned
data, i.e. this list synced before) and `_liveSynced` (a network read or watch
change has landed this session). `canEdit` needs one of those so a re-opened
list loads from cache and is editable immediately while it revalidates, and
only a first-ever join with nothing cached waits. until the live read confirms,
the sync chip reads "syncing"; `awaitingInitialSync` covers any list that has
nothing to show and cannot yet be edited, rendering the current `SyncProgress`
stage (`waiting for connection...`, `finding shared list...`, `checking member
slots...`, `fetching updates (k of n)...`) and a determinate progress bar once
the stale subkey count is known (R13). while an already-editable list is
syncing, the stage appears beneath the app-bar title and in the sync chip's
snackbar.

### losing a member doc

each write publishes the WHOLE of this device's member doc, so a doc we have not
loaded is a doc we must not write: the snapshot would carry only the newest
edit, and since an absent assertion is not a tombstone (the fold drops any item
with no `present`), everything this device ever contributed would cease to exist
for every member - permanently, since we are our slot's only writer and
`refresh` does not merge our own slot back. this is how a real list was emptied
on two devices at once (ROADMAP phase 25).

so `OpenList` will not write until `_mineResolved`: either it holds the doc
already published in the slot (from `localDoc`, the open-time read, or a watch
change) or a read it can trust says the slot is empty. "trust" excludes a read
that returned no docs at all, however complete the layer below believed it was.

that is a bar on the WRITE, not on the edit. gating `canEdit` on it too made
every list a member had only ever read go read-only offline: they hold no
`localDoc`, nothing is published at their slot, and offline nothing can account
for it, so the whole list refused to be touched - against R12, and reported from
real use (ROADMAP phase 27). an edit now always lands: folded, on screen, and
saved to `localDoc`. `_flush` sets `_publishPending` instead of writing, and
`_confirmMine` runs lazily on the first edit rather than on every read-only open
(avoiding an 8-15s 20-peer empty-slot fanout for viewers who never edit).
`_resolveMine` releases the publish once a read accounts for the slot. that read
merges whatever was published there into our doc on the way in, so the write
that finally goes out is a superset of both - which matters because a
non-creator who re-shares (or opening the same link on two devices) shares one
slot, so two devices can genuinely be writing it.

for the same reason `OpenList` merges incoming reads and watch events for its
own `local.memberIndex` rather than ignoring them (per-field LWW merge by
greatest `LogicalTs` can never step a newer in-memory edit backwards), and
automatically re-publishes when a whole read or shared-slot update shows local
state is strictly ahead of the dht copy (healing lost writes, closes mid-write,
offline edits reopened later, or evicted records). `ListRepository._syncOnce`
performs the same merge and local-ahead self-heal during foreground sync.

## hybrid p2p live sync and good-neighbor dht usage

the dht is the durable async backing store (offline edits, cold open, R4
attribution/revocation, R8 privacy), while live edits between online peers take
a direct p2p fast path over veilid private routes:

- **one shared private route per node**: `VeilidListNetwork` allocates at most
  one local `PrivateRoute` for the whole app, publishes its blob to
  `memberRouteSubkey(i)` only for open lists (and only when changed), listens to
  `VeilidUpdateRouteChange` for dead routes, and releases all local and imported
  remote routes when the last open record closes.
- **direct `appMessage` push**: when `OpenList` discovers peers' non-expired
  routes (within 15 minutes), it sends a lightweight hello carrying our route
  blob and folded digest; if digests differ the peer replies with its doc. on
  every local edit, `OpenList` broadcasts the compacted doc directly to active
  peer routes immediately (evicting any dead route on the first failed send).
- **debounced dht writes**: rapid taps on a published list are debounced
  (`kDhtWriteDebounce = 600ms`) into a single 20-peer dht write while still
  persisting locally and pushing via p2p immediately; `dispose()` flushes any
  pending debounced write before closing the record.
- **adaptive idle reconcile backoff**: background reconcile starts at 12s (4
  ticks) and doubles up to 60s (`_kMaxReconcileTicks = 20`) when idle, resetting
  to 12s on any local edit, remote update, peer message, reconnect, or manual
  pull-to-refresh. empty `assignedSlots` are probed on the first reconcile or
  after a new share rather than every idle tick.
- **truthful sync status (R13)**: `OpenList._updateSync` stays `syncing` while
  writes are debounced, in flight, pending confirmation, or unconfirmed after a
  transient error, and resets `_liveSynced` across offline disconnects so
  `cloud_done` only appears once a fresh whole read and all local writes land.

## staying in sync while open and in the roster

the watch only delivers changes that arrive *live*. a change a peer made while
this client was closed or offline is otherwise missed, because the one-shot
open-time read runs before the node has attached (isReady false) and never
retries. so `OpenList` resyncs when `ListNetwork.readiness` fires (the node
reconnected) and its periodic tick keeps calling `refresh()` until the first
live read lands.

both of those, and the roster's resync below, act on the not-ready -> ready
EDGE, never on every readiness notify: `VeilidService` also notifies for each
attachment level a ready node reports, which on a weak mobile link is every few
seconds (`attachedFull` <-> `attachedStrong`). answering each ping with a full
roster re-read kept the node busy re-reading every list, and the list the user
had open waited behind all of them - it synced only if the roster was left to
finish first. for the same reason a list keeps one network read out at a time:
a forced read there outlasts several ticks, a tick that finds one out skips,
and a reconnect during it asks for a single further pass. a forced read takes
10-12s even on a good desktop link, so the background reconcile's period runs
from when the last read started; counting only the ticks with no read out added
the read time to every period and let a change the watch dropped miss the 20s
concurrent-edit budget.

attaching to the record is retried the same way. a record this node does not
hold needs a network lookup to open, and veilid raises `KeyNotFound` (not
`TryAgain`) when that lookup comes back empty, which a fresh or weak node does
at random. `open()` therefore starts the tick and the readiness listener before
it touches the network, and `refresh()` routes to `_attach` until attaching has
landed. a list with cached content shows at once and stays editable meanwhile
(R12), with the publish held back the same way as for an unresolved slot, since
a write to a record veilid does not have open is rejected. dispose only closes a
record this list took a ref on, so a failed open cannot release the roster's
ref. the roster has the same exposure: a list whose sync failed has no watch up,
so nothing would bring it back before a reconnect. it goes in `_unreached`, and
`kRosterRetryInterval` later those lists alone are tried again, under the same
pause as a pass.

a live watch update usually carries the changed member's new doc inline, but
veilid coalesces several subkey changes made within one flush window (two members
editing at once) into a single value-change with no inline value, expecting the
reader to re-read. `VeilidListNetwork.openRecord` narrows `watchDHTValues` to
the 16 even member data subkeys (`_kMemberDataSubkeys`), and
`VeilidListNetwork.changes` fetches coalesced subkeys in parallel (and re-arms
expired watches when `count == 0`) rather than serially or dropping the update.

a read can also come back *incomplete*: veilid's network inspect returns
TryAgain until a freshly opened record is reachable (the layer then falls back to
the local view of which subkeys hold data), and each subkey read can fail on its
own. `readDocs` therefore returns `(docs, complete)`, and `OpenList` treats only
a complete read as a live sync. `complete` means the network answered AND knew
about every subkey this node does; a network missing one we hold is serving a
fragment, and an answer of nothing at all is not a sync however cleanly it came
back. the read itself covers the union of both views, so a record the network
has forgotten still reads back from this node instead of coming back empty.
`VeilidListNetwork.readDocs` narrows `inspectDHTRecord` to the 16 even member
data subkeys (`0, 2, ..., 30`), compares `localSeqs` against `networkSeqs` so
subkeys already current on disk are read locally without a network fanout,
fetches stale subkeys concurrently via `Future.wait`, and coalesces overlapping
forced reads of the same record into a single inspect + fetch pass. on
reconnect, app resume, and every third background reconcile, `OpenList` passes
`verifyHeld: true` so held slots are refreshed directly from the network even
when `localSeq == networkSeq` (catching same-sequence split values and lagging
inspect consensus). while an
`OpenList` is active on a record, `ListRepository._syncOnce` keeps its watch
reference open and skips its own forced read because `OpenList` already
refreshes on open/reconnect and reports folded titles and content digests back
to the roster. on web, roster sync concurrency is capped lower
(`kForegroundSyncConcurrencyWeb = 2`) so a browser node's single relay and
safari's wss connection pool are not saturated, and `web/index.html` starts
fetching and compiling the veilid wasm blob in parallel with flutter engine
initialization. opening a link from the ui or deep-link handler calls
`joinList(warm: false)` to navigate straight into `ListDetailPage` without
blocking on a throwaway open/close cycle. without the `complete` distinction a joiner declared
itself synced on the first fragment and then visibly rewrote the list as the
remaining members' docs arrived - which reads as the app replaying history, when
it is really the fold gaining one member at a time. a first-ever join also keeps
its spinner until a complete read, so a scanned link never lands on a half-built
list.

writes go out one at a time. veilid stamps a write with the sequence number of
the value the writer held when the write *started*, and the dht keeps the first
value it receives at a given sequence - so two overlapping writes to one subkey
both go out at the same sequence and the later one is discarded, however much
newer. when `setDHTValue` detects a newer sequence or conflicting value on the
network, it returns that winning `ValueData` and updates the local sequence
number; `VeilidListNetwork.writeDoc` surfaces any divergent network doc back to
`OpenList._writeUntilQuiet`, which merges it into `_mine`, persists the union,
and retries at the incremented sequence (bounded by `_kMaxConflictRetries`).
`_flush` therefore keeps a single write loop: an edit made while a write is in
flight sets a flag instead of starting its own write, and the loop re-sends the
doc when the current write lands. coalescing is safe because each write carries
the whole member doc, so the latest send subsumes every skipped one. for the
same reason `OpenList.dispose` defers `closeRecord` until that loop drains: a
write issued after the record closes is rejected outright, and leaving a list
straight after an edit is ordinary use.

the same staleness applies to lists you have not opened. while the app is
foregrounded, `ListRepository` keeps one watch per roster list (via
`startForegroundSync`): a change marks a list dirty and the repository re-reads
just that list, refreshing its cached title and warming the local store so the
next open is instant and current. veilid keys `opened_records` by record with no
refcount - a second open overwrites the entry and a single close cancels the
watch - so `VeilidListNetwork` refcounts open/close itself, letting the
foreground sync and an open detail page watch the same record without one
tearing down the other. the watch set is capped (`kMaxForegroundWatches`) to
stay under veilid's per-node open-record limit; lists beyond the cap still sync
when opened.

backgrounding closes every watch, so every resume rebuilds all of them. syncing
the roster one list at a time left the last one a full round trip behind every
earlier one, so `_syncAll` runs a bounded worker pool
(`kForegroundSyncConcurrency`) - bounded because opening the whole roster at
once would swamp the node. that makes two syncs of one record overlap routinely
rather than rarely (a watch update landing mid-pass), and since the open is
refcounted a double open leaves behind a ref the single close on background
never releases: a watch outliving the foreground, and a record that never
closes. so a record syncs one at a time.

such an update must not simply be dropped, though. the in-flight read may have
started before that write landed, and a watch fires once per change - so
dropping it leaves the roster sitting on a view the peer has already moved past,
with nothing else coming to correct it. it is remembered instead, and the sync
runs again as soon as the one in flight finishes (the same shape as `_flush`'s
write loop).

a roster pass starts nothing new while any list is open. every resume rebuilds
the whole roster, and on web every page load is a resume from cold; with forced
reads at 10-12s each, that pass is the heaviest load the node carries while the
user is looking at a list. the benefit is unmeasured: the roster's limit does
not apply to an open list's read, and veilid's own limit
(`max_concurrent_operations`, 16) is not reached by it, so the read does not
queue behind the pass except when both read the same record. the reads already
out finish, the pass waits for the last open list to close, then carries on.
watch-driven resyncs of single lists still run meanwhile, since they answer a
real change. each pass carries a
number, bumped by the next pass and by backgrounding, so a pass left paused
across a trip to background stops instead of running beside the fresh one.

### telling the user what changed (R17)

the listing renders a title and nothing else, so a peer's edits to a list you
have not opened are invisible - the roster read them, folded them, took the
title and threw the rest away. each list carries two digests of the folded view
(`foldDigest`: the title, then every item's id, text and state in order): what
the roster last read, and what the user last had on screen. they disagree
exactly when someone changed the list since you looked, which is what the
listing marks.

digests rather than timestamps because the question is what the list looks like,
not when it last moved: a change and its undo read as no change, and nothing has
to be true about the two devices' clocks. it is a hand-rolled fnv-1a because the
value is persisted and dart does not promise its string hashing is stable across
vm versions - a digest that shifted under an upgrade would mark the whole roster
changed.

the detail page reports the digest on every fold, so a list clears while it is
on screen even as a peer keeps editing it. creating and joining mark seen too:
the creator has seen everything in a list they just made, and a join is
deliberate and opens the list next.

### keeping a record on the network

a dht record is not stored forever. the nodes holding it keep other people's
records under an lru capped at `remote_max_records` (128 a node off-web), so a
record nobody writes to is eventually evicted from every node that had it. each
member still holds its own copy, but they can no longer reach each other: reads
find nothing, and no edit either side makes ever arrives.

nothing else refreshes a record, so the foreground sync re-writes this device's
own doc every `kRepublishInterval` (6h). it is skipped while the list is open,
because a republish racing that list's own write would put two writes on one
subkey at the same sequence and the dht would silently keep only the first.

## testing

the network and store sit behind the `ListNetwork` and `ListStore` interfaces,
so the whole app runs headlessly against in-memory fakes. a single shared fake
dht lets one test play multiple actors, which is how alice/bob convergence is
proven deterministically without a network. the matrix's web frontend (python +
playwright against the real chrome, `make test-e2e`) then confirms the same
behaviour over the live veilid dht running in wasm, driven through a
`window.veilistTest` hook that exists only in e2e builds. see CONTRIBUTING.md for
the layers.

the true-ui layer (`test/e2e/appium/`, python + appium flutter-driver) drives the
real widgets on android emulators, with no test hook and no fakes, so it
exercises the app exactly as a person does. single-device tests cover every
local-first flow (create, open without an endless spinner, add, set state,
edit, reorder, swipe-delete, share dialog with qr, open-link, delete from
listing); a two-device test boots two emulators and proves deep-link join plus
bidirectional convergence over the live dht. the driven build uses
`test/driver/app.dart`, which calls `enableFlutterDriverExtension()` before any
binding exists (otherwise the driver binding assertion fails and appium cannot
attach). flutter paints to a canvas, so locators are widget keys/types/text via
the driver extension, not a native view tree. see test/scripts/appium_e2e_run.sh.

the driver extension only exists in debug/profile builds, so the appium suite
cannot run against a release apk - which means release-only startup failures are
invisible to it. the veilid protected store is one such case: its keystore-backed
secure storage fails to initialize in a release build, so startup must allow a
file-storage fallback (`protectedStore.allowInsecureFallback`). a separate
release smoke test (`make test-release-smoke`) builds a real release apk, launches
it on an emulator, and fails if veilid cannot start - closing that gap.

the compliance matrix (`test/e2e/matrix/`, `make test-compliance`) is the single
cross-platform compliance suite: one set of flows (`flows.py`) written against a
`Frontend` action abstraction and run against linux, android, and web by one
driver that prints a frontend x flow matrix. because every frontend runs the
*same* flow code, the platforms cannot drift - which is how a share-modal
regression that only manifested on the linux desktop is caught rather than
shipped. linux drives the app over its vm service (`flutter_vm.py`) on a private
headless display, android reuses the appium emulator/driver infrastructure
(`test/e2e/appium/flutter_ui.py`), and web drives the served build through the
`window.veilistTest` hook (flutter web renders to a canvas, so there is no view
tree). a flow a frontend cannot perform (a ui-only gesture on web) reports skip.

## limitations (tracked in ROADMAP "later")

- membership capacity is fixed at `kMaxMembers` per list (immutable schema).
- only the creator holds unassigned slots, so only the creator can invite new
  *distinct* members; a non-creator who re-shares shares their own slot (edits
  then co-attribute to that slot).
- last-writer-wins is per field, not a full text-merge crdt.
