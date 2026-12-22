import 'dart:async';
import 'dart:js_interop';

// binds to globalThis properties and addEventListener (window in a browser
// page). pure dart:js_interop so no extra package dependency.
@JS('addEventListener')
external void _addEventListener(JSString type, JSFunction listener);

@JS('location.href')
external JSString get _locationHref;

@JS('__veilistLaunchUrl')
external JSString? get _launchUrl;

@JS('__veilistLaunchUrl')
external set _launchUrl(JSString? value);

/// the url the page was loaded with, captured in index.html before flutter's
/// router can rewrite or clear the fragment (especially on iOS safari).
Uri? initialWebUrl() {
  final raw = _launchUrl?.toDart ?? _locationHref.toDart;
  _launchUrl = null;
  return Uri.tryParse(raw);
}

/// url hash/history changes inside an already-open tab - e.g. a share link
/// pasted into it or opened in the same safari tab.
Stream<Uri> hashChanges() {
  final controller = StreamController<Uri>.broadcast();
  final emit = ((JSObject _) {
    final uri = Uri.tryParse(_locationHref.toDart);
    if (uri != null) controller.add(uri);
  }).toJS;
  _addEventListener('hashchange'.toJS, emit);
  _addEventListener('popstate'.toJS, emit);
  return controller.stream;
}
