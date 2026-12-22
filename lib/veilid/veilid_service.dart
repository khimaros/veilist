// owns the veilid node lifecycle for the whole app: core init, startup, attach,
// and the single update stream. everything else (the list repository, the ui)
// talks to the network through this one service and its routing context.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:veilid/veilid.dart';

import 'phase_signal.dart';

// identifies our on-disk stores; a stable namespace keeps a device's lists
// across restarts.
const String _programName = 'veilist';
const String _namespace = 'veilist';

// veilid's own log is always printed at info and above: that is where it says
// why it cannot attach (a refused routing domain, a bind retry), and a release
// build on someone's phone is the only place some networks can be observed.
// --dart-define=VEILIST_VERBOSE=true lowers it to debug.
const bool _verbose = bool.fromEnvironment('VEILIST_VERBOSE');

// --dart-define=VEILIST_IPV4_ONLY=true restricts veilid to ipv4 (needed on
// emulators; see startup()).
const bool _ipv4Only = bool.fromEnvironment('VEILIST_IPV4_ONLY');
const VeilidConfigLogLevel _apiLogLevel = _verbose
    ? VeilidConfigLogLevel.debug
    : VeilidConfigLogLevel.info;

// our own bootstrap node, alongside veilid's defaults so the app has a second
// way onto the network. it serves the records it learned from veilid.net, so
// this adds a route in, not trust: clients still check the foundation's
// signatures. it publishes no TXT record, so it is asked directly by url.
const String _kOwnBootstrapHost = 'veilid.tech';
const int _kOwnBootstrapPort = 5150;

/// [defaults] plus our own bootstrap in the form this platform can dial.
/// veilid v0.6+ expands a bare hostname over `bootstrap_protocols` (WSS +
/// WebTransport on port 5150). on https pages browsers refuse clear `ws://` as
/// mixed content, so omit it there; native also adds direct `tcp://`.
List<String> veilistBootstraps(
  List<String> defaults, {
  required bool web,
  bool https = false,
}) {
  final extras = <String>[
    _kOwnBootstrapHost,
    if (!web) 'tcp://$_kOwnBootstrapHost:$_kOwnBootstrapPort',
    if (web && !https) 'ws://$_kOwnBootstrapHost:$_kOwnBootstrapPort/ws',
  ];
  return [
    ...defaults,
    for (final entry in extras)
      if (!defaults.contains(entry)) entry,
  ];
}

/// lifecycle phases surfaced to the ui.
enum VeilidPhase { stopped, starting, attaching, ready, error }

// veilid does not always rebuild its network state when the os takes every
// interface away and hands it back - a phone leaving airplane mode, or moving
// between wifi and mobile data. the node can settle un-attached (bootstrapping
// forever) and never recover on its own, which strands every edit queued while
// it was gone. so if the node sits unusable this long while we mean to be
// online, force a re-attach; retry no more often than this, since each attempt
// re-bootstraps.
const Duration _kStuckAfter = Duration(seconds: 30);
const Duration _kRecoveryRetry = Duration(seconds: 30);
const Duration _kWatchdogTick = Duration(seconds: 10);
// a recovery call that never returns must not wedge the watchdog: veilid's own
// detach does exactly that while the network is in this state.
const Duration _kRecoveryTimeout = Duration(seconds: 20);

/// singleton veilid node. a [ChangeNotifier] so widgets rebuild as the node
/// starts, attaches, and reaches the public internet.
class VeilidService extends ChangeNotifier {
  VeilidService._();
  static final VeilidService instance = VeilidService._();

  Stream<VeilidUpdate>? _updateStream;
  StreamSubscription<VeilidUpdate>? _sub;
  VeilidRoutingContext? _routingContext;

  VeilidPhase _phase = VeilidPhase.stopped;
  AttachmentState _attachment = AttachmentState.detached;
  bool _publicInternetReady = false;
  int _peerCount = 0;
  String? _lastError;

  // recovery watchdog: whether we mean to be online at all (so a deliberate
  // detach is never undone), since when the node has been unusable, and when we
  // last forced a re-attach.
  bool _wantOnline = false;
  bool _recovering = false;
  DateTime? _unreadySince;
  DateTime? _lastRecovery;
  Timer? _watchdog;

  // dht watch notifications, rebroadcast for the list repository to fold live.
  final _valueChanges = StreamController<VeilidUpdateValueChange>.broadcast();
  final _appMessages = StreamController<VeilidAppMessage>.broadcast();
  final _routeChanges = StreamController<VeilidUpdateRouteChange>.broadcast();

  VeilidPhase get phase => _phase;
  AttachmentState get attachment => _attachment;
  bool get publicInternetReady => _publicInternetReady;
  int get peerCount => _peerCount;
  String? get lastError => _lastError;

  /// true once the node can actually reach the dht.
  bool get isReady => _phase == VeilidPhase.ready;

  /// human-readable connection stage while the node is not yet [isReady].
  String? get connectingDetail {
    switch (_phase) {
      case VeilidPhase.ready:
        return null;
      case VeilidPhase.starting:
        return 'starting veilid node...';
      case VeilidPhase.attaching:
        if (!_wantOnline && _attachment == AttachmentState.detached) {
          return 'waiting for connection...';
        }
        if (!_attachment.isAttached) {
          return 'connecting to veilid network...';
        }
        return _peerCount > 0
            ? 'establishing private routes ($_peerCount peers)...'
            : 'establishing private routes...';
      case VeilidPhase.error:
      case VeilidPhase.stopped:
        return 'waiting for connection...';
    }
  }

  /// the shared routing context. valid only after [startup] completes.
  VeilidRoutingContext get routingContext {
    final rc = _routingContext;
    if (rc == null) throw StateError('veilid not started');
    return rc;
  }

  Stream<VeilidUpdateValueChange> get valueChanges => _valueChanges.stream;
  Stream<VeilidAppMessage> get appMessages => _appMessages.stream;
  Stream<VeilidUpdateRouteChange> get routeChanges => _routeChanges.stream;

  /// start the node and attach to the network. idempotent.
  Future<void> startup() async {
    if (_phase != VeilidPhase.stopped && _phase != VeilidPhase.error) return;
    try {
      _setPhase(VeilidPhase.starting);
      Veilid.instance.initializeVeilidCore(_platformConfig());

      var config = await getDefaultVeilidConfig(
        isWeb: kIsWeb,
        programName: _programName,
        namespace: _namespace,
      );
      // on android release builds the keystore-backed protected store fails to
      // initialize ("could not initialize the protected store"); allow veilid
      // to fall back to file storage in the app's private directory so startup
      // succeeds. debug builds happen to init the secure store fine.
      config = config.copyWith(
        protectedStore: config.protectedStore.copyWith(
          allowInsecureFallback: true,
        ),
        network: config.network.copyWith(
          routingTable: config.network.routingTable.copyWith(
            bootstrap: veilistBootstraps(
              config.network.routingTable.bootstrap,
              web: kIsWeb,
              https: kIsWeb && Uri.base.scheme == 'https',
            ),
          ),
        ),
      );
      if (_ipv4Only) {
        // emulator mode. force ipv4: the slirp site-local ipv6 is misdetected
        // as global and stalls bootstrap. require an inbound relay: the emulator
        // is behind slirp nat but its private address is taken as directly
        // reachable, so without a relay peers cannot reach the node and dht
        // watches/reads never converge.
        config = config.copyWith(
          network: config.network.copyWith(
            addressTypes: const [VeilidConfigAddressType.ipv4],
            privacy: const VeilidConfigPrivacy(requireInboundRelay: true),
          ),
        );
      }
      _updateStream = await Veilid.instance.startupVeilidCore(config);
      _sub = _updateStream!.listen(_onUpdate, onError: _onStreamError);
      // prefer low-latency udp safety routes over ordered tcp relays while
      // keeping full sender privacy (R8).
      _routingContext = await Veilid.instance.safeRoutingContext(
        stability: Stability.lowLatency,
        sequencing: Sequencing.preferUnordered,
      );

      _setPhase(VeilidPhase.attaching);
      _wantOnline = true;
      await Veilid.instance.attach();
      _watchdog = Timer.periodic(_kWatchdogTick, (_) => _recoverIfStuck());
    } on Exception catch (e) {
      _fail('$e');
    }
  }

  // the node is attached but cannot reach anything: restart veilid's network
  // subsystem, which rebuilds its interfaces and sockets while keeping every
  // open record. a detach/attach is the wrong tool - the detach does not return
  // while the network is in this state, and it would tear down the open records
  // with it. see _kStuckAfter.
  Future<void> _recoverIfStuck() async {
    final stopped =
        _phase == VeilidPhase.stopped || _phase == VeilidPhase.error;
    if (isReady || !_wantOnline || stopped || _recovering) {
      if (isReady) _unreadySince = null;
      return;
    }
    final now = DateTime.now();
    final since = _unreadySince ??= now;
    if (now.difference(since) < _kStuckAfter) return;
    if (_lastRecovery != null &&
        now.difference(_lastRecovery!) < _kRecoveryRetry) {
      return;
    }
    _lastRecovery = now;
    _recovering = true;
    final unusable = now.difference(since).inSeconds;
    try {
      String result;
      if (_attachment == AttachmentState.detached) {
        // "network restart" needs an attached node; if it detached itself, the
        // attach is what is missing. a refusal means an attach is already
        // pending and veilid's own network startup keeps failing, which nothing
        // here can force; its info log says why.
        try {
          await Veilid.instance.attach().timeout(_kRecoveryTimeout);
          result = 'attached';
        } on VeilidAPIException {
          result = 'attach pending, veilid cannot start its network';
        }
      } else {
        result = await Veilid.instance
            .debug('network restart')
            .timeout(_kRecoveryTimeout);
      }
      debugPrint('VEILIST_RECOVER after ${unusable}s unusable: $result');
    } on Exception catch (e) {
      // never let the watchdog throw into the timer; the next tick retries.
      debugPrint('VEILIST_RECOVER failed after ${unusable}s unusable: $e');
    } finally {
      _recovering = false;
    }
  }

  /// detach from or re-attach to the network. used by the e2e harness to
  /// simulate a device going offline and back so tests can prove that edits made
  /// while detached flush once re-attached. the node stays initialized; only its
  /// network attachment toggles.
  Future<void> setOnline(bool online) async {
    // the watchdog must not undo a deliberate detach.
    _wantOnline = online;
    _unreadySince = null;
    try {
      await (online ? Veilid.instance.attach() : Veilid.instance.detach());
    } on VeilidAPIException {
      // already in the requested attachment state; nothing to do.
    }
  }

  Future<void> shutdown() async {
    _watchdog?.cancel();
    _watchdog = null;
    _wantOnline = false;
    await _sub?.cancel();
    _sub = null;
    _routingContext?.close();
    _routingContext = null;
    if (_phase != VeilidPhase.stopped) {
      await Veilid.instance.shutdownVeilidCore();
    }
    _attachment = AttachmentState.detached;
    _publicInternetReady = false;
    _peerCount = 0;
    _setPhase(VeilidPhase.stopped);
  }

  void _onUpdate(VeilidUpdate update) {
    switch (update) {
      case VeilidUpdateAttachment():
        debugPrint(
          'VEILIST_ATTACH ${update.state.name} '
          'public=${update.publicInternetReady} '
          'peers=${update.livePeerCount}',
        );
        _attachment = update.state;
        _publicInternetReady = update.publicInternetReady;
        _peerCount = update.livePeerCount.toInt();
        // "ready" means attached AND able to reach the public dht, which is
        // what dht record operations actually require.
        if (_publicInternetReady) {
          _setPhase(VeilidPhase.ready);
        } else if (_phase == VeilidPhase.ready) {
          _setPhase(VeilidPhase.attaching);
        } else {
          notifyListeners();
        }
      case VeilidUpdateValueChange():
        _valueChanges.add(update);
      case VeilidAppMessage():
        _appMessages.add(update);
      case VeilidUpdateRouteChange():
        _routeChanges.add(update);
      case VeilidLog():
        debugPrint('veilid[${update.logLevel.name}]: ${update.message}');
      default:
        break;
    }
  }

  void _onStreamError(Object error, StackTrace _) => _fail('$error');

  void _fail(String message) {
    debugPrint('VEILIST_FAIL $message');
    _lastError = message;
    _setPhase(VeilidPhase.error);
  }

  void _setPhase(VeilidPhase p) {
    _phase = p;
    publishPhase(p.name); // observable by the browser e2e on web
    notifyListeners();
  }

  // logging-only platform config; the network config comes from
  // getDefaultVeilidConfig. mirrors the veilid plugin example.
  Map<String, dynamic> _platformConfig() {
    if (kIsWeb) {
      return const VeilidWASMConfig(
        logging: VeilidWASMConfigLogging(
          performance: VeilidWASMConfigLoggingPerformance(
            enabled: false,
            level: VeilidConfigLogLevel.debug,
          ),
          api: VeilidWASMConfigLoggingApi(enabled: true, level: _apiLogLevel),
        ),
      ).toJson();
    }
    return const VeilidFFIConfig(
      logging: VeilidFFIConfigLogging(
        terminal: VeilidFFIConfigLoggingTerminal(
          enabled: false,
          level: VeilidConfigLogLevel.debug,
        ),
        api: VeilidFFIConfigLoggingApi(enabled: true, level: _apiLogLevel),
      ),
    ).toJson();
  }

  @override
  void dispose() {
    _valueChanges.close();
    _appMessages.close();
    _routeChanges.close();
    super.dispose();
  }
}
