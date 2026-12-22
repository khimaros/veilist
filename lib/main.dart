// app entrypoint: boot the veilid node, load the saved list roster, and start
// handling share links, then show the listing page.

import 'dart:async';

import 'package:dynamic_color/dynamic_color.dart';
import 'package:material_ui/material_ui.dart';

import 'data/list_network.dart';
import 'data/list_repository.dart';
import 'data/list_store.dart';
import 'data/share_link.dart';
import 'e2e/test_hook.dart';
import 'ui/brand_theme.dart';
import 'ui/link_handler.dart';
import 'ui/listing_page.dart';
import 'veilid/veilid_service.dart';

// only true for e2e builds (--dart-define=VEILIST_E2E=1); gates the test hook.
const bool _e2e = bool.fromEnvironment('VEILIST_E2E');

/// the running repository, exposed only so the driver e2e command handler (see
/// test/driver/app.dart) can drive foreground-sync on/off. null in normal runs.
ListRepository? e2eRepository;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final service = VeilidService.instance;
  final repository = ListRepository(
    store: TableListStore(),
    network: VeilidListNetwork(service),
  );
  runApp(VeilistApp(service: service, repository: repository));
}

class VeilistApp extends StatefulWidget {
  const VeilistApp({
    super.key,
    required this.service,
    required this.repository,
  });

  final VeilidService service;
  final ListRepository repository;

  @override
  State<VeilistApp> createState() => _VeilistAppState();
}

class _VeilistAppState extends State<VeilistApp> with WidgetsBindingObserver {
  final _navigatorKey = GlobalKey<NavigatorState>();
  late final LinkHandler _linkHandler = LinkHandler(
    repository: widget.repository,
    navigatorKey: _navigatorKey,
  );

  // while true, a loading screen covers the app. it starts up during boot so a
  // launch link opens straight into the list (no listing flashing behind it); a
  // normal launch drops it as soon as boot finds no launch link.
  bool _launching = true;
  bool _openingSharedList = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _boot();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // handle browser fragment navigation (e.g. pasting a share link into an
  // already-open safari tab) without letting Navigator crash on an unknown
  // `/l/...` named route.
  @override
  Future<bool> didPushRouteInformation(
    RouteInformation routeInformation,
  ) async {
    final link = ShareLink.tryParse(routeInformation.uri);
    if (link != null) {
      unawaited(_linkHandler.open(link));
      return true;
    }
    return false;
  }

  // keep every list synced only while the app is foregrounded; release the
  // watches when it is backgrounded.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.repository.startForegroundSync());
    } else {
      unawaited(widget.repository.stopForegroundSync());
    }
  }

  // node up -> roster loaded -> links handled. a startup failure still shows
  // the ui (with the connection bar reporting the error).
  Future<void> _boot() async {
    // install the e2e hook before any await, so it exists by the time the
    // browser test observes veilid reach 'ready' (which arrives asynchronously).
    if (_e2e) installTestHook(widget.repository);
    // only read by the driver e2e command handler (test/driver/app.dart), which
    // is absent from production builds; harmless to set unconditionally, and the
    // widget driver builds do not define VEILIST_E2E.
    e2eRepository = widget.repository;

    // resolve a launch link before anything else. a launch link keeps the
    // loading screen up so the list opens without the listing flashing behind
    // it; a normal launch drops it right away and shows the listing while the
    // node connects (local-first).
    final launch = await _linkHandler.initialLink();
    if (mounted) {
      setState(() {
        _openingSharedList = launch != null;
        _launching = launch != null;
      });
    }

    await widget.service.startup();
    final started = widget.service.phase != VeilidPhase.error;
    if (started) {
      try {
        await widget.repository.load();
      } catch (_) {
        // table store unavailable; the listing simply starts empty.
      }
      _linkHandler.listen();
    }

    // open a launch link even if the node failed to start: joinList tolerates
    // being offline, so a deep link never strands the user on the loading
    // screen (the detail page then shows its own offline/sync state).
    if (launch != null) {
      await _linkHandler.open(launch, animate: false);
      if (mounted) setState(() => _launching = false);
    }

    // the app launches foregrounded, but no lifecycle event fires for that
    // initial state, so kick off foreground sync here.
    if (started) unawaited(widget.repository.startForegroundSync());
  }

  @override
  Widget build(BuildContext context) {
    // material you: use the device's dynamic accent when available (android
    // 12+), otherwise the #38bdf8 sky brand accent. dark OLED mode by default (R14).
    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        final lightAccent = lightDynamic?.primary ?? BrandTokens.accent;
        final darkAccent = darkDynamic?.primary ?? BrandTokens.accent;
        return MaterialApp(
          title: 'veilist',
          debugShowCheckedModeBanner: false,
          navigatorKey: _navigatorKey,
          themeMode: ThemeMode.dark,
          theme: buildBrandTheme(
            accent: lightAccent,
            brightness: Brightness.light,
          ),
          darkTheme: buildBrandTheme(
            accent: darkAccent,
            brightness: Brightness.dark,
          ),
          // on web, opening `/#/l/...` gives flutter a non-root initialRoute.
          // generate the root listing directly so Navigator never rejects
          // `/l/...` with a null onUnknownRoute crash; LinkHandler pushes the
          // shared list right after boot.
          onGenerateInitialRoutes: (_) => [
            MaterialPageRoute<void>(
              builder: (_) => ListingPage(repository: widget.repository),
            ),
          ],
          onUnknownRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => ListingPage(repository: widget.repository),
          ),
          // a launch link is opened behind this cover, then it is removed to
          // reveal the list - so the listing never flashes in between.
          builder: (context, child) => Stack(
            children: [
              ?child,
              if (_launching)
                Positioned.fill(
                  child: _LoadingScreen(
                    service: widget.service,
                    openingSharedList: _openingSharedList,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

// covers the app during boot and while a launch link is being opened, so the
// listing never flashes behind an incoming shared list (R2).
class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen({
    required this.service,
    required this.openingSharedList,
  });

  final VeilidService service;
  final bool openingSharedList;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: Center(
        child: ListenableBuilder(
          listenable: service,
          builder: (context, _) {
            final detail = service.connectingDetail;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                if (openingSharedList) ...[
                  const SizedBox(height: 16),
                  const Text('opening the shared list...'),
                  if (detail != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      detail,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}
