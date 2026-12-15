import 'package:flutter/foundation.dart';
import 'package:genius_wallet/reown/reown_walletkit_instance.dart';
import 'package:reown_walletkit/reown_walletkit.dart';

/// Owns the WalletKit session so every surface (desktop connect button,
/// phone More sheet, deep-link pairing) sees the same one.
class WalletConnectController extends ChangeNotifier {
  WalletConnectController({
    ReownWalletKit? walletKit,
    Future<void> Function()? init,
  }) : _walletKitOverride = walletKit,
       _initOverride = init;

  final ReownWalletKit? _walletKitOverride;
  final Future<void> Function()? _initOverride;

  static WalletConnectController? _instance;

  /// The app-wide controller; tests replace it wholesale.
  static WalletConnectController get instance =>
      _instance ??= WalletConnectController();

  static set instance(WalletConnectController? value) => _instance = value;

  ReownWalletKit get walletKit =>
      _walletKitOverride ?? WalletKitInstance().walletKit;

  Future<void> Function() get _init =>
      _initOverride ?? WalletKitInstance().initOnce;

  bool _started = false;
  bool _followsSessionEvents = false;
  SessionData? _session;

  bool get isStarted => _started;

  SessionData? get session => _session;

  /// Starts WalletKit and restores the active session. False on failure,
  /// retryable: a later call starts again rather than remembering the failure.
  Future<bool> ensureStarted() async {
    if (_started) {
      return true;
    }
    try {
      await _init();
    } catch (e) {
      debugPrint("❌ WalletKit initialization failed: $e");
      return false;
    }
    _started = true;
    _followSessionEvents();
    try {
      final sessions = walletKit.getActiveSessions();
      if (sessions.isNotEmpty) {
        _session = sessions.values.first;
      }
    } catch (e) {
      debugPrint('❌ Session restore failed: ${e.runtimeType}');
    }
    notifyListeners();
    return true;
  }

  void _followSessionEvents() {
    if (_followsSessionEvents) {
      return;
    }
    _followsSessionEvents = true;
    walletKit.onSessionConnect.subscribe((SessionConnect? event) {
      if (event == null) {
        return;
      }
      _session = event.session;
      notifyListeners();
    });
    walletKit.onSessionDelete.subscribe((SessionDelete? event) {
      if (event == null) {
        return;
      }
      final current = _session;
      if (current != null && current.topic == event.topic) {
        _session = null;
        notifyListeners();
        return;
      }
      // Another dApp's session ended: the tracked one may still be live, so
      // the sessions the kit still holds are the truth, not this event.
      try {
        final sessions = walletKit.getActiveSessions();
        final next = sessions.isEmpty ? null : sessions.values.first;
        if (next?.topic != current?.topic) {
          _session = next;
          notifyListeners();
        }
      } catch (e) {
        debugPrint('❌ Session re-read failed: ${e.runtimeType}');
      }
    });
  }

  /// Starts (if needed) and pairs with [wcUri]. False on failure.
  Future<bool> pair(Uri wcUri) async {
    if (!await ensureStarted()) {
      return false;
    }
    try {
      await walletKit.pair(uri: wcUri);
      return true;
    } catch (e) {
      // The uri can be quoted in the exception, and it carries a symKey.
      debugPrint('❌ WalletKit pair failed: ${e.runtimeType}');
      return false;
    }
  }

  Future<void> disconnect() async {
    final current = _session;
    if (current == null) {
      return;
    }
    try {
      await walletKit.disconnectSession(
        topic: current.topic,
        reason: Errors.getSdkError(Errors.USER_DISCONNECTED).toSignError(),
      );
      _session = null;
      notifyListeners();
    } catch (e) {
      debugPrint('❌ Disconnect failed: $e');
    }
  }
}
