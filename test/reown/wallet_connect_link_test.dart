// The `geniuswallet://wc?uri=...` deep link: the one entrance a dApp has to
// this wallet that does not go through a QR code. The uri it carries holds a
// symKey, so nothing in this file (or the code it pins) may treat the link as
// an ordinary route. A `wc` link that reached GoRouter would be parsed as a
// path and land the user on a 404; the rule here is that it never gets that
// far.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genius_wallet/banxa/banxa_helpers/deep_link_service.dart';
import 'package:genius_wallet/reown/wallet_connect_link.dart';

Uri _wcLink(String uri) =>
    Uri.parse('geniuswallet://wc?uri=${Uri.encodeComponent(uri)}');

const _wcUriText = 'wc:abc@2?relay-protocol=irn&symKey=1f';

void main() {
  setUp(resetPairingLinks);
  tearDown(resetPairingLinks);

  group('wcUriFromLink', () {
    test('decodes the uri param into the wc: uri', () {
      expect(wcUriFromLink(_wcLink(_wcUriText)), Uri.parse(_wcUriText));
    });

    test('null when the uri param is missing', () {
      expect(wcUriFromLink(Uri.parse('geniuswallet://wc')), isNull);
    });

    test('null when the uri param is not a wc: uri', () {
      expect(
        wcUriFromLink(
          Uri.parse('geniuswallet://wc?uri=https%3A%2F%2Fevil.example'),
        ),
        isNull,
      );
    });

    test('null, not a crash, on malformed percent-encoding', () {
      expect(
        wcUriFromLink(Uri.parse('geniuswallet://wc?uri=%E0%A4%A')),
        isNull,
      );
    });

    test('null for the banxa host', () {
      expect(
        wcUriFromLink(Uri.parse('geniuswallet://banxa/callback?x=1')),
        isNull,
      );
    });

    test('null for an https link that mimics the shape', () {
      expect(
        wcUriFromLink(Uri.parse('https://wc?uri=wc%3Aabc%402%3FsymKey%3A1f')),
        isNull,
      );
    });
  });

  group('pendingPairing', () {
    test('two different offers leave the newest one pending', () {
      offerPairingLink(_wcLink('wc:first@2?symKey=aa'));
      offerPairingLink(_wcLink('wc:second@2?symKey=bb'));

      expect(pendingPairing.value, Uri.parse('wc:second@2?symKey=bb'));
    });

    test('a replayed link is dropped once it has been taken', () {
      offerPairingLink(_wcLink(_wcUriText));
      pendingPairing.value = null;

      // app_links replays the launch link; the pairing must not run twice.
      offerPairingLink(_wcLink(_wcUriText));

      expect(pendingPairing.value, isNull);
    });

    test('forgetPairingLink lets a failed link be offered again', () {
      offerPairingLink(_wcLink(_wcUriText));
      final failedUri = pendingPairing.value!;
      pendingPairing.value = null;

      forgetPairingLink(failedUri);

      offerPairingLink(_wcLink(_wcUriText));

      expect(pendingPairing.value, Uri.parse(_wcUriText));
    });

    test('forgetPairingLink keeps a newer link that arrived meanwhile', () {
      offerPairingLink(_wcLink('wc:a@2?symKey=aa'));
      final failedUri = pendingPairing.value!;
      // The host took A for pairing; B arrives before A's pairing fails.
      pendingPairing.value = null;
      offerPairingLink(_wcLink('wc:b@2?symKey=bb'));

      forgetPairingLink(failedUri);

      expect(pendingPairing.value, Uri.parse('wc:b@2?symKey=bb'));
    });
  });

  test('DeepLinkService takes a wc link without a navigator at all', () {
    // No test binding is initialized in this plain test, so a handleUri that
    // reaches the router code would throw at WidgetsBinding; the wc branch
    // must return before any of that.
    DeepLinkService().handleUri(
      _wcLink(_wcUriText),
      GlobalKey<NavigatorState>(),
    );

    expect(pendingPairing.value, Uri.parse(_wcUriText));
  });

  group('platform registration', () {
    test('Android declares the wc host and keeps banxa', () {
      final manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();

      expect(manifest, contains('android:host="wc"'));
      expect(manifest, contains('android:host="banxa"'));
      expect(manifest, contains('flutter_deeplinking_enabled'));
    });

    test('iOS registers the scheme', () {
      final plist = File('ios/Runner/Info.plist').readAsStringSync();

      expect(plist, contains('CFBundleURLTypes'));
      expect(plist, contains('<string>geniuswallet</string>'));
      expect(plist, contains('FlutterDeepLinkingEnabled'));
    });
  });
}
