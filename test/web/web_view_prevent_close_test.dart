import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // WebView2 needs Windows, so check the page lifecycle hooks at source.
  for (final page in [
    'lib/web/web_view_windows.dart',
    'lib/banxa/checkout/checkout_webview_windows.dart',
  ]) {
    test('$page leaves close protection to the app', () {
      final source = File(page).readAsStringSync();
      expect(source.contains('setPreventClose'), isFalse);
      expect(source, contains('WindowsWebViewShutdown.instance.register('));
      expect(source, contains('WindowsWebViewShutdown.instance.unregister('));
    });
  }
}
