// turns incoming share links into an opened list. handles the link the app was
// launched with, links delivered while running, and - on web - a link pasted
// into an already-open tab (R2). on web the launch url lives in the page
// fragment, which app_links surfaces too.

import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../data/list_repository.dart';
import '../data/share_link.dart';
import 'list_detail_page.dart';
import 'web_url.dart';

class LinkHandler {
  LinkHandler({required this.repository, required this.navigatorKey});

  final ListRepository repository;
  final GlobalKey<NavigatorState> navigatorKey;
  final _appLinks = AppLinks();
  final Set<String> _openingKeys = {};

  /// the share link the app was launched with, if any, without opening it. read
  /// once at boot so the ui can show a loading screen for a launch link instead
  /// of flashing the listing while the node starts and the join runs. on web the
  /// launch url is captured in index.html before flutter's router can rewrite
  /// the fragment; on native it comes from app_links.
  Future<ShareLink?> initialLink() async {
    final uri = kIsWeb ? initialWebUrl() : await _appLinks.getInitialLink();
    return uri == null ? null : ShareLink.tryParse(uri);
  }

  /// subscribe to links delivered while the app runs: a veilist:// intent on
  /// native, and - on web - hash/history changes in the browser tab. web skips
  /// app_links.uriLinkStream because app_links_web immediately replays the
  /// initial launch url on listen, which would open the launch link twice.
  void listen() {
    if (kIsWeb) {
      hashChanges().listen(_tryOpen);
      return;
    }
    _appLinks.uriLinkStream.listen(_tryOpen);
  }

  /// join the list and open its detail page. [animate] is false for the launch
  /// link, which opens from behind the loading screen - a slide-in would reveal
  /// the listing underneath - so it uses a zero-duration transition; live links
  /// animate in over whatever is already on screen.
  Future<void> open(ShareLink link, {bool animate = true}) async {
    if (!_openingKeys.add(link.recordKey)) return;
    try {
      final local = await repository.joinList(link, warm: false);
      final nav = navigatorKey.currentState;
      if (nav == null) return;
      final page = ListDetailPage(repository: repository, local: local);
      // not awaited: push completes only when the route is popped, and the boot
      // path drops the loading screen as soon as the page is on screen.
      unawaited(
        nav.push(
          animate
              ? MaterialPageRoute<void>(builder: (_) => page)
              : PageRouteBuilder<void>(
                  transitionDuration: Duration.zero,
                  reverseTransitionDuration: Duration.zero,
                  pageBuilder: (_, _, _) => page,
                ),
        ),
      );
    } finally {
      _openingKeys.remove(link.recordKey);
    }
  }

  Future<void> _tryOpen(Uri uri) async {
    final link = ShareLink.tryParse(uri);
    if (link != null) await open(link);
  }
}
