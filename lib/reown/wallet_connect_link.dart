import 'package:flutter/foundation.dart';

/// Whether [link] is a dApp pairing link (`geniuswallet://wc?...`).
bool isWalletConnectLink(Uri link) =>
    link.scheme == 'geniuswallet' && link.host == 'wc';

/// The `wc:` uri inside [link], or null when [link] is not a pairing link or
/// carries no uri a wallet may pair with. The value is never logged or
/// reported: it holds a symKey.
Uri? wcUriFromLink(Uri link) {
  try {
    if (!isWalletConnectLink(link)) {
      return null;
    }
    final raw = link.queryParameters['uri'];
    if (raw == null || !raw.startsWith('wc:')) {
      return null;
    }
    return Uri.parse(raw);
  } on FormatException {
    // Malformed percent-encoding: the link is ignored, not fatal.
    return null;
  }
}

/// The newest pairing link no wallet has been paired from yet. Memory only:
/// a link that arrives before a wallet exists does not survive a restart.
final ValueNotifier<Uri?> pendingPairing = ValueNotifier<Uri?>(null);

Uri? _lastAccepted;

/// Holds [link] for the host to pair once a wallet is selected. A uri equal
/// to the last accepted one is dropped, so app_links replaying the launch
/// link cannot pair twice.
void offerPairingLink(Uri link) {
  final wcUri = wcUriFromLink(link);
  if (wcUri == null || wcUri == _lastAccepted) {
    return;
  }
  _lastAccepted = wcUri;
  pendingPairing.value = wcUri;
}

/// After [failedUri]'s pairing failed, so the same link can be offered
/// again. A newer link that arrived in the meantime stays pending: only what
/// still matches the failed uri is cleared.
void forgetPairingLink(Uri failedUri) {
  if (_lastAccepted == failedUri) {
    _lastAccepted = null;
  }
  if (pendingPairing.value == failedUri) {
    pendingPairing.value = null;
  }
}

@visibleForTesting
void resetPairingLinks() {
  _lastAccepted = null;
  pendingPairing.value = null;
}
