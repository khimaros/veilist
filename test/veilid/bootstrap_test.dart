import 'package:flutter_test/flutter_test.dart';
import 'package:veilist/veilid/veilid_service.dart';

void main() {
  test('native builds add veilid.tech bare host and direct tcp bootstrap', () {
    expect(veilistBootstraps(const ['bootstrap.veilid.net'], web: false), [
      'bootstrap.veilid.net',
      'veilid.tech',
      'tcp://veilid.tech:5150',
    ]);
  });

  test('web builds on http add veilid.tech bare host and ws fallback', () {
    expect(
      veilistBootstraps(
        const ['bootstrap.veilid.net'],
        web: true,
        https: false,
      ),
      ['bootstrap.veilid.net', 'veilid.tech', 'ws://veilid.tech:5150/ws'],
    );
  });

  test('web builds on https add only tls-capable veilid.tech (no ws://)', () {
    final result = veilistBootstraps(
      const ['bootstrap.veilid.net'],
      web: true,
      https: true,
    );
    expect(result, ['bootstrap.veilid.net', 'veilid.tech']);
    expect(result.any((e) => e.startsWith('ws://')), isFalse);
  });

  test('an entry already present is not repeated', () {
    expect(
      veilistBootstraps(const [
        'veilid.tech',
        'tcp://veilid.tech:5150',
      ], web: false),
      ['veilid.tech', 'tcp://veilid.tech:5150'],
    );
  });
}
