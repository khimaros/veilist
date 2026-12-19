import 'package:flutter_test/flutter_test.dart';
import 'package:veilist/veilid/veilid_service.dart';

void main() {
  test('native builds add veilid.tech as a direct tcp bootstrap', () {
    // the node publishes no TXT record, so a bare hostname would only reach it
    // after a TXT lookup times out; a url is asked directly.
    expect(veilistBootstraps(const ['bootstrap-v1.veilid.net'], web: false), [
      'bootstrap-v1.veilid.net',
      'tcp://veilid.tech:5150',
    ]);
  });

  test('web builds add veilid.tech over ws', () {
    // a browser can neither resolve TXT nor open raw tcp/udp.
    expect(
      veilistBootstraps(const [
        'ws://bootstrap-v1.veilid.net:5150/ws',
      ], web: true),
      ['ws://bootstrap-v1.veilid.net:5150/ws', 'ws://veilid.tech:5150/ws'],
    );
  });

  test('an entry already present is not repeated', () {
    expect(veilistBootstraps(const ['tcp://veilid.tech:5150'], web: false), [
      'tcp://veilid.tech:5150',
    ]);
  });
}
