// a single list: its items, each with a checkbox that toggles open/complete on
// a tap, and a press-and-hold anywhere on the row offering the other item
// states (R7), plus add/edit/delete and a share action. drives an [OpenList],
// which folds every member's contributions and pushes this device's edits.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../data/list_repository.dart';
import '../data/local_list.dart';
import '../data/open_list.dart';
import '../models/crdt.dart';
import '../models/item_state.dart';
import 'listing_page.dart' show showShareDialog;

/// how long the list takes to follow a freshly added item down.
const Duration kAddScrollDuration = Duration(milliseconds: 250);

/// how long after an add the list keeps re-aiming at its end. the keyboard
/// slides out and back in when the add button takes focus off the field, and
/// the end of the list moves on every frame of that; one second covers a slow
/// device's animation without holding the view down long enough to fight the
/// user.
const Duration kAddFollowWindow = Duration(seconds: 1);

class ListDetailPage extends StatefulWidget {
  const ListDetailPage({
    super.key,
    required this.repository,
    required this.local,
  });

  final ListRepository repository;
  final LocalList local;

  @override
  State<ListDetailPage> createState() => _ListDetailPageState();
}

class _ListDetailPageState extends State<ListDetailPage>
    with WidgetsBindingObserver {
  final _addController = TextEditingController();
  final _addFocus = FocusNode();
  final _scroll = ScrollController();

  // running while a just-added item is being followed down; see _scrollToEnd.
  Timer? _following;

  // a per-session view filter: hide items already marked complete. reordering
  // is disabled while this is on, so visible and full indices cannot diverge.
  bool _hideCompleted = false;

  // true while the first share is publishing the list to the dht, so the share
  // button can show progress.
  bool _publishing = false;

  late OpenList _open;
  late bool _wasPublished;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _open = widget.repository.open(widget.local);
    _wasPublished = widget.local.published;
    _open.addListener(_markSeen);
    _open.open();
    // sharing a local-only list publishes it, swapping its local network for
    // the dht one, so rebuild the OpenList when that transition happens.
    widget.repository.addListener(_onRepositoryChanged);
  }

  void _onRepositoryChanged() {
    if (widget.local.published != _wasPublished) {
      _wasPublished = widget.local.published;
      final previous = _open;
      _open = widget.repository.open(widget.local);
      previous
        ..removeListener(_markSeen)
        ..dispose();
      _open.addListener(_markSeen);
      _open.open();
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.repository.removeListener(_onRepositoryChanged);
    _addController.dispose();
    _addFocus.dispose();
    _following?.cancel();
    _scroll.dispose();
    _open
      ..removeListener(_markSeen)
      ..dispose();
    super.dispose();
  }

  // having a list on screen is what clears its unseen-change mark in the roster
  // (R17). the folded view is what the user actually sees, so every change to
  // it counts - ours, and a peer's arriving while we are watching. a list still
  // fetching shows nothing, so there is nothing yet to have seen.
  void _markSeen() {
    if (_open.awaitingInitialSync) return;
    widget.repository.markSeen(widget.local, _open.digest);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // the watch only delivers changes that arrive while we are connected, so
    // edits made by other devices while we were backgrounded are missed. force
    // a fresh read on resume to catch up.
    if (state == AppLifecycleState.resumed) {
      unawaited(_open.refresh(verifyHeld: true).catchError((Object _) {}));
    }
  }

  Future<void> _share() async {
    // the first share publishes to the dht, which takes a network round-trip;
    // turn the share button into a spinner so the delay is not silent.
    if (!widget.local.published) setState(() => _publishing = true);
    try {
      final link = await widget.repository.shareList(widget.local);
      if (mounted) await showShareDialog(context, link);
    } finally {
      if (mounted) setState(() => _publishing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _open,
      builder: (context, _) {
        final open = _open;
        return Scaffold(
          appBar: AppBar(
            // anyone who can edit renames by tapping the title; a not-yet-
            // editable shared list shows a plain title.
            title: _Title(open: open, onRename: () => _rename(open)),
            actions: [
              if (open.items.isNotEmpty)
                IconButton(
                  key: const Key('toggle_completed'),
                  tooltip: _hideCompleted ? 'show completed' : 'hide completed',
                  icon: Icon(
                    _hideCompleted ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: () =>
                      setState(() => _hideCompleted = !_hideCompleted),
                ),
              IconButton(
                tooltip: _publishing ? 'publishing...' : 'share',
                icon: _publishing
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : widget.local.isShared
                    ? Badge.count(
                        count: widget.local.participantCount,
                        child: const Icon(Icons.group),
                      )
                    : const Icon(Icons.share),
                onPressed: _publishing ? null : _share,
              ),
              // the sync/connection status sits at the far right on every screen.
              _SyncChip(open),
            ],
            bottom: _SyncBar(open),
          ),
          // the add bar lives in the body (not bottomNavigationBar, which stays
          // behind the keyboard) so resizeToAvoidBottomInset lifts it with the
          // keyboard and keeps it visible.
          body: Column(
            children: [
              Expanded(child: _body(open)),
              _addBar(open),
            ],
          ),
        );
      },
    );
  }

  Widget _body(OpenList open) {
    if (open.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (open.error != null && !open.retrying) {
      return Center(child: Text('could not open list:\n${open.error}'));
    }
    // a joined list stays read-only until its first sync lands, so the recipient
    // never edits an empty list that the real data then overwrites.
    if (open.awaitingInitialSync) {
      final progress = open.syncProgress;
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: LinearProgressIndicator(value: progress?.fraction),
              ),
              const SizedBox(height: 16),
              const Text('syncing the shared list...'),
              if (progress != null) ...[
                const SizedBox(height: 8),
                Text(
                  progress.label,
                  key: const Key('sync_stage'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }
    if (open.items.isEmpty) {
      return const Center(child: Text('no items yet - add one below'));
    }
    final visible = _hideCompleted
        ? open.items.where((i) => i.state != ItemState.complete).toList()
        : open.items;
    if (visible.isEmpty) {
      return const Center(child: Text('all items complete'));
    }
    // drag the handle to reorder; the tile itself stays free for tap-to-edit
    // and swipe-to-delete. reordering is off while completed items are hidden,
    // so the visible indices always match the full list.
    return RefreshIndicator(
      onRefresh: () => open.refresh(verifyHeld: true),
      child: ReorderableListView.builder(
        scrollController: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        buildDefaultDragHandles: false,
        itemCount: visible.length,
        onReorderItem: open.reorder,
        itemBuilder: (context, i) => _ItemTile(
          key: ValueKey(visible[i].id),
          index: i,
          item: visible[i],
          open: open,
          canReorder: !_hideCompleted,
          onEdit: () => _editItem(open, visible[i]),
          onPickState: () => _pickState(open, visible[i]),
        ),
      ),
    );
  }

  /// press-and-hold the checkbox to set any shipped state directly - the tap
  /// itself only toggles open/complete, which covers the common case (R7).
  Future<void> _pickState(OpenList open, ListItem item) async {
    final next = await showDialog<ItemState>(
      context: context,
      builder: (_) => SimpleDialog(
        key: const Key('state_picker'),
        title: const Text('item state'),
        children: [
          for (final state in ItemState.selectable)
            SimpleDialogOption(
              key: Key('state_${state.code}'),
              onPressed: () => Navigator.pop(context, state),
              child: Row(
                children: [
                  StateGlyph(state: state),
                  const SizedBox(width: 12),
                  Text(state.label),
                  // no Expanded/Spacer here: SimpleDialog measures its content's
                  // intrinsic width, which a flex child cannot answer.
                  if (state == item.state) ...[
                    const SizedBox(width: 8),
                    const Icon(Icons.check, size: 18),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
    if (next != null) open.setItemState(item.id, next);
  }

  Future<void> _editItem(OpenList open, ListItem item) async {
    final controller = TextEditingController(text: item.text);
    final next = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('edit item'),
        content: TextField(
          key: const Key('edit_field'),
          controller: controller,
          autofocus: true,
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('save'),
          ),
        ],
      ),
    );
    if (next != null && next.trim().isNotEmpty) open.setText(item.id, next);
  }

  Widget _addBar(OpenList open) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('add_field'),
                controller: _addController,
                focusNode: _addFocus,
                // a joined list is read-only until its first sync lands.
                enabled: open.canEdit,
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  hintText: open.canEdit ? 'add an item' : 'syncing...',
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
                onSubmitted: (_) => _add(open),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              key: const Key('add_button'),
              onPressed: open.canEdit ? () => _add(open) : null,
              icon: const Icon(Icons.add),
            ),
          ],
        ),
      ),
    );
  }

  void _add(OpenList open) {
    final text = _addController.text.trim();
    if (text.isEmpty) return;
    open.addItem(text);
    _addController.clear();
    // keep the field focused so the next item can be typed without re-tapping.
    _addFocus.requestFocus();
    _scrollToEnd();
  }

  // an added item goes to the end of the list, which on a list taller than the
  // screen is out of sight - so follow it down. aiming once is not enough: the
  // keyboard is still resizing the viewport after the add (the add button takes
  // focus off the field and it is handed straight back, so the keyboard slides
  // out and in), and every resize moves the end further down, leaving a single
  // scroll short of the new row by the height of the keyboard.
  void _scrollToEnd() {
    _following?.cancel();
    _following = Timer(kAddFollowWindow, () => _following = null);
    _aimAtEnd();
  }

  @override
  void didChangeMetrics() {
    if (_following != null) _aimAtEnd();
  }

  // the end is only where it will finally be once the frame that lays out the
  // new row - or the resized viewport - has run, so maxScrollExtent is read
  // after it rather than before.
  void _aimAtEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: kAddScrollDuration,
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _rename(OpenList open) async {
    final controller = TextEditingController(text: open.title);
    final next = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('rename list'),
        content: TextField(
          key: const Key('rename_field'),
          controller: controller,
          autofocus: true,
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('save'),
          ),
        ],
      ),
    );
    if (next != null && next.trim().isNotEmpty) open.setTitle(next.trim());
  }
}

// the app-bar title. anyone who can edit taps it to rename; a not-yet-editable
// shared list shows a plain, non-interactive title.
class _Title extends StatelessWidget {
  const _Title({required this.open, required this.onRename});

  final OpenList open;
  final VoidCallback onRename;

  @override
  Widget build(BuildContext context) {
    final text = open.title.isEmpty ? '(untitled list)' : open.title;
    final title = Text(
      text,
      key: const Key('list_title'),
      overflow: TextOverflow.ellipsis,
    );
    // anyone who can edit the list can rename it by tapping the title (owners
    // always; members once synced). a not-yet-editable shared list is plain.
    if (!open.canEdit) return title;
    final stage = open.syncStatus == SyncStatus.syncing
        ? open.syncProgress?.label
        : null;
    return InkWell(
      onTap: onRename,
      child: stage == null
          ? title
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                title,
                Text(
                  stage,
                  key: const Key('sync_stage'),
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
    );
  }
}

class _SyncBar extends StatelessWidget implements PreferredSizeWidget {
  const _SyncBar(this.open);

  final OpenList open;

  @override
  Size get preferredSize => const Size.fromHeight(4);

  @override
  Widget build(BuildContext context) {
    final fraction = open.awaitingInitialSync
        ? null
        : open.syncProgress?.fraction;
    if (fraction == null) return const SizedBox(height: 4);
    return LinearProgressIndicator(minHeight: 4, value: fraction);
  }
}

class _ItemTile extends StatelessWidget {
  const _ItemTile({
    super.key,
    required this.index,
    required this.item,
    required this.open,
    required this.canReorder,
    required this.onEdit,
    required this.onPickState,
  });

  final int index;
  final ListItem item;
  final OpenList open;
  final bool canReorder;
  final VoidCallback onEdit;
  final VoidCallback onPickState;

  @override
  Widget build(BuildContext context) {
    final done = item.state == ItemState.complete;
    return Dismissible(
      key: ValueKey('dismiss_${item.id}'),
      direction: DismissDirection.endToStart,
      background: Container(
        color: Theme.of(context).colorScheme.errorContainer,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        child: const Icon(Icons.delete),
      ),
      onDismissed: (_) => open.removeItem(item.id),
      child: ListTile(
        leading: StateGlyphButton(
          state: item.state,
          onTap: () => open.toggleState(item.id),
          onPickState: onPickState,
        ),
        title: Text(
          item.text,
          style: done
              ? const TextStyle(decoration: TextDecoration.lineThrough)
              : null,
        ),
        onTap: onEdit, // tap to edit the item text
        // holding anywhere on the row opens the state picker: the checkbox
        // alone is a small target to find by touch.
        onLongPress: onPickState,
        trailing: canReorder
            ? ReorderableDragStartListener(
                index: index,
                child: const Padding(
                  padding: EdgeInsets.all(8),
                  child: Icon(Icons.drag_handle),
                ),
              )
            : null,
      ),
    );
  }
}

/// shows whether this device's edits have reached the network. rebuilds with
/// the page (the OpenList notifies on sync-status changes).
class _SyncChip extends StatelessWidget {
  const _SyncChip(this.open);

  final OpenList open;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final (
      IconData icon,
      Color? color,
      String label,
    ) = switch (open.syncStatus) {
      SyncStatus.synced => (Icons.cloud_done, null, 'synced'),
      SyncStatus.syncing => (Icons.cloud_sync, muted, 'syncing'),
      SyncStatus.offline => (Icons.cloud_off, muted, 'offline'),
      SyncStatus.local => (Icons.smartphone, muted, 'saved on this device'),
    };
    final stage = open.syncProgress?.label;
    final detail = stage == null
        ? 'changes are $label'
        : 'changes are $label - $stage';
    return IconButton(
      tooltip: 'changes are $label',
      icon: Icon(icon, color: color),
      onPressed: () {
        if (open.local.published) {
          unawaited(open.refresh(verifyHeld: true).catchError((Object _) {}));
        }
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(detail)));
      },
    );
  }
}

/// the checkbox: a tap ticks the item off or re-opens it, a press-and-hold (or
/// a right-click on desktop) opens the picker for every other state (R7). the
/// row carries the same long-press, so the picker is reachable without aiming.
class StateGlyphButton extends StatelessWidget {
  const StateGlyphButton({
    super.key,
    required this.state,
    required this.onTap,
    required this.onPickState,
  });

  final ItemState state;
  final VoidCallback onTap;
  final VoidCallback onPickState;

  /// the glyph is small on purpose, but a touch target must not be: the box is
  /// padded out to the 48dp minimum, with the glyph centred inside it.
  static const double _kTouchTarget = 48;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: _kTouchTarget,
      height: _kTouchTarget,
      child: InkWell(
        onTap: onTap,
        onLongPress: onPickState,
        onSecondaryTap: onPickState,
        borderRadius: BorderRadius.circular(8),
        child: Center(child: StateGlyph(state: state)),
      ),
    );
  }
}

/// a bordered glyph box, matching the plain-text notation (`[ ]`, `[x]`).
/// shared by the checkbox and the state picker's rows.
class StateGlyph extends StatelessWidget {
  const StateGlyph({super.key, required this.state});

  final ItemState state;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 27,
      height: 27,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).colorScheme.outline),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        state.glyph.trim().isEmpty ? '' : state.glyph,
        style: const TextStyle(
          fontFamily: 'monospace',
          fontSize: 14,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }
}
