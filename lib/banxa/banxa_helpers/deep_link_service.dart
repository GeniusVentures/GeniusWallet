// ignore_for_file: use_build_context_synchronously

import 'dart:async';
import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:genius_wallet/reown/wallet_connect_link.dart';
import 'package:go_router/go_router.dart';

class DeepLinkService {
  static final DeepLinkService _instance = DeepLinkService._internal();

  factory DeepLinkService() => _instance;

  DeepLinkService._internal();

  final AppLinks _appLinks = AppLinks();
  StreamSubscription<Uri>? _sub;

  void startListening(GlobalKey<NavigatorState> navigatorKey) {
    _sub = _appLinks.uriLinkStream.listen((Uri? uri) {
      if (uri != null) {
        handleUri(uri, navigatorKey);
      }
    }, onError: (_) {});
  }

  @visibleForTesting
  void handleUri(Uri uri, GlobalKey<NavigatorState> navigatorKey) {
    // A wc link carries a symKey, so it is kept in memory for the pairing
    // host instead of being handed to the router as a path.
    if (isWalletConnectLink(uri)) {
      offerPairingLink(uri);
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = navigatorKey.currentContext;
      if (context != null) {
        String fullPath;
        if (uri.host.isNotEmpty) {
          fullPath = '/${uri.host}${uri.path}';
        } else {
          fullPath = uri.path.isEmpty ? '/' : uri.path;
        }

        if (uri.query.isNotEmpty) {
          fullPath += '?${uri.query}';
        }

        GoRouter.of(context).go(fullPath);
      }
    });
  }

  void dispose() {
    _sub?.cancel();
  }
}
