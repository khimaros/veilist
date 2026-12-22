// non-web builds have no browser address bar to observe.
Uri? initialWebUrl() => null;

Stream<Uri> hashChanges() => const Stream<Uri>.empty();
