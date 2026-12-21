// deterministic 1280x800 dark-mode hero capture for docs/media/hero.png.
// invoked by `make media` (`flutter test --update-goldens test/media/capture_hero.dart`)
// against synthetic fixture checklists and bundled Roboto + MaterialIcons fonts.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:veilist/data/list_repository.dart';
import 'package:veilist/data/local_list.dart';
import 'package:veilist/models/item_state.dart';
import 'package:veilist/ui/brand_theme.dart';
import 'package:veilist/ui/list_detail_page.dart';
import 'package:veilist/ui/listing_page.dart';

import '../fakes/fake_backend.dart';

const Size _heroSize = Size(1280, 800);
const double _outerPad = 24.0;
const double _paneGap = 16.0;
const double _leftPaneWidth = 460.0;

Directory _materialFontsDir() {
  final envRoot = Platform.environment['FLUTTER_ROOT'];
  if (envRoot != null && envRoot.isNotEmpty) {
    final dir = Directory('$envRoot/bin/cache/artifacts/material_fonts');
    if (dir.existsSync()) return dir;
  }
  // flutter_tester resolves from <flutter>/bin/cache/artifacts/engine/... or dart-sdk/bin
  var cursor = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 8; i++) {
    final candidate = Directory(
      '${cursor.path}/bin/cache/artifacts/material_fonts',
    );
    if (candidate.existsSync()) return candidate;
    final direct = Directory('${cursor.path}/artifacts/material_fonts');
    if (direct.existsSync()) return direct;
    cursor = cursor.parent;
  }
  throw StateError('could not locate flutter material_fonts directory');
}

Future<void> _loadRealFonts() async {
  final dir = _materialFontsDir();
  Future<ByteData> readFont(String file) async {
    final bytes = await File('${dir.path}/$file').readAsBytes();
    return ByteData.sublistView(bytes);
  }

  final roboto = FontLoader('Roboto')
    ..addFont(readFont('Roboto-Regular.ttf'))
    ..addFont(readFont('Roboto-Medium.ttf'))
    ..addFont(readFont('Roboto-Bold.ttf'));
  await roboto.load();

  // StateGlyphButton uses fontFamily: 'monospace' for x / @ / ! glyphs.
  final mono = FontLoader('monospace')..addFont(readFont('Roboto-Bold.ttf'));
  await mono.load();

  final icons = FontLoader('MaterialIcons')
    ..addFont(readFont('MaterialIcons-Regular.otf'));
  await icons.load();
}

Future<({ListRepository repo, LocalList active})> _seedFixtures() async {
  final dht = FakeDht();
  final aliceNet = FakeListNetwork(dht)..setReady(true);
  final bobNet = FakeListNetwork(dht)..setReady(true);

  final alice = ListRepository(store: FakeListStore(), network: aliceNet);
  final bob = ListRepository(store: FakeListStore(), network: bobNet);
  await alice.load();
  await bob.load();

  final camp = await alice.createList('weekend camp gear');
  final campLink = await alice.shareList(camp);
  final bobCamp = await bob.joinList(campLink);
  final bobCampOpen = bob.open(bobCamp);
  await bobCampOpen.open();
  await bobCampOpen.addItem('download offline trail map');
  bobCampOpen.dispose();

  final campOpen = alice.open(camp);
  await campOpen.open();
  await campOpen.addItem('pack rain tarp and guy lines');
  await campOpen.addItem('charge headlamp and power bank');
  await campOpen.addItem('test stove fuel canister');
  await campOpen.addItem('pick up trail mix and oats');
  await campOpen.addItem('confirm trailhead permit');

  final items = campOpen.items;
  for (final item in items) {
    if (item.text.startsWith('pack') || item.text.startsWith('charge')) {
      await campOpen.setItemState(item.id, ItemState.complete);
    } else if (item.text.startsWith('test')) {
      await campOpen.setItemState(item.id, ItemState.active);
    } else if (item.text.startsWith('confirm')) {
      await campOpen.setItemState(item.id, ItemState.blocked);
    }
  }
  alice.markSeen(camp, campOpen.digest);
  campOpen.dispose();

  final release = await alice.createList('release checklist');
  final releaseLink = await alice.shareList(release);
  final bobRelease = await bob.joinList(releaseLink);
  final bobOpen = bob.open(bobRelease);
  await bobOpen.open();
  await bobOpen.addItem('verify signed apk fingerprint');
  await bobOpen.addItem('check linux desktop bundle');
  bobOpen.dispose();

  await alice.createList('books to read');

  final groceries = await alice.createList('grocery run');
  await alice.shareList(groceries);
  await alice.startForegroundSync();
  await alice.stopForegroundSync();

  return (repo: alice, active: camp);
}

void main() {
  testWidgets('capture 1280x800 dark-mode hero', (tester) async {
    await tester.runAsync(_loadRealFonts);
    final fixture = await tester.runAsync(_seedFixtures);
    assert(fixture != null);

    tester.view.physicalSize = _heroSize;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final theme = buildBrandTheme(
      accent: BrandTokens.accent,
      brightness: Brightness.dark,
    );

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: RepaintBoundary(
          key: const Key('hero_frame'),
          child: ColoredBox(
            color: BrandTokens.darkBg,
            child: Padding(
              padding: const EdgeInsets.all(_outerPad),
              child: Row(
                children: [
                  SizedBox(
                    width: _leftPaneWidth,
                    child: _PaneShell(
                      child: ListingPage(repository: fixture!.repo),
                    ),
                  ),
                  const SizedBox(width: _paneGap),
                  Expanded(
                    child: _PaneShell(
                      child: ListDetailPage(
                        repository: fixture.repo,
                        local: fixture.active,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await expectLater(
      find.byKey(const Key('hero_frame')),
      matchesGoldenFile('../../docs/media/hero.png'),
    );
  });
}

class _PaneShell extends StatelessWidget {
  const _PaneShell({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(BrandTokens.radius);
    return Container(
      decoration: BoxDecoration(
        color: BrandTokens.darkSurface,
        borderRadius: radius,
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: BrandTokens.darkBorder),
      ),
      child: ClipRRect(borderRadius: radius, child: child),
    );
  }
}
