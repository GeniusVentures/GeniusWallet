import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:genius_api/genius_api.dart';

class WindowCloser {
  WindowCloser({
    this.hide,
    this.disposeWebViews,
    required this.waitForJob,
    required this.shutdownSdk,
    required this.end,
    this.forceExit = exit,
  });

  final Future<void> Function()? hide;
  final Future<void> Function()? disposeWebViews;
  final Future<void> Function() waitForJob;
  final VoidCallback shutdownSdk;
  final Future<void> Function() end;
  final void Function(int) forceExit;
  bool _closing = false;
  bool _shutdownDone = false;

  bool get shutdownDone => _shutdownDone;

  Future<void> close() async {
    if (_closing) {
      return;
    }
    _closing = true;

    await _attempt('hide', hide);
    await _attempt('dispose webviews', disposeWebViews);
    await _attempt('wait for job', waitForJob, GeniusApi.jobCallTimeout);
    try {
      shutdownSdk();
    } catch (e) {
      debugPrint('Window close: SDK shutdown failed: ${e.runtimeType}');
    } finally {
      _shutdownDone = true;
      if (!await _attempt('exit', end)) {
        forceExit(1);
      }
    }
  }

  Future<bool> _attempt(
    String name,
    Future<void> Function()? step, [
    Duration timeout = const Duration(seconds: 3),
  ]) async {
    try {
      await step?.call().timeout(timeout);
      return true;
    } catch (e) {
      debugPrint('Window close: $name failed: ${e.runtimeType}');
      return false;
    }
  }
}
