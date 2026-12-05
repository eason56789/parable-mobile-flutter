// The Parable pairing link the computer prints as a QR code:
//
//     parable://connect?host=100.64.1.2&port=7788&token=…&name=my-pc
//
// The phone's camera app opens it, or the app's own scanner reads the same
// text. Either way the host and its token arrive at the link router.

import 'package:dsh_app/links/parable_links.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ParablePairingLink.parse', () {
    test('reads a well-formed link', () {
      final link = ParablePairingLink.parse(
        Uri.parse('parable://connect?host=100.64.1.2&port=7788&token=abc123&name=my-pc'),
      );
      expect(link, isNotNull);
      expect(link!.host, '100.64.1.2');
      expect(link.port, 7788);
      expect(link.token, 'abc123');
      expect(link.name, 'my-pc');
    });

    test('the port defaults to 7788', () {
      final link = ParablePairingLink.parse(
        Uri.parse('parable://connect?host=10.0.2.2&token=t'),
      );
      expect(link!.port, 7788);
    });

    test('a link without a port still parses', () {
      final link = ParablePairingLink.parse(
        Uri.parse('parable://connect?host=10.0.2.2&token=t'),
      );
      expect(link, isNotNull);
      expect(link!.host, '10.0.2.2');
      expect(link.token, 't');
    });

    test('a percent-encoded host is decoded', () {
      final link = ParablePairingLink.parse(
        Uri.parse('parable://connect?host=my%2Dpc.local&token=t'),
      );
      expect(link?.host, 'my-pc.local');
    });

    test('rejects a link without a token', () {
      expect(ParablePairingLink.parse(Uri.parse('parable://connect?host=10.0.2.2')), isNull);
    });

    test('rejects a link without a host', () {
      expect(ParablePairingLink.parse(Uri.parse('parable://connect?token=abc')), isNull);
    });

    test('rejects a foreign deep link', () {
      expect(ParablePairingLink.parse(Uri.parse('https://example.com')), isNull);
      expect(ParablePairingLink.parse(Uri.parse('dshgo://connect?host=h&token=t')), isNull);
    });

    test('rejects a different host on the parable scheme', () {
      expect(ParablePairingLink.parse(Uri.parse('parable://other?host=h&token=t')), isNull);
    });
  });
}
