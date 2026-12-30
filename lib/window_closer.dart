import 'dart:io';

import 'package:flutter/foundation.dart';

class WindowCloser {
  WindowCloser({
    required this.beginClose,
    this.hide,
    this.disposeWebViews,
    required this.waitForJob,
    required this.jobCallTimeout,
    required this.shutdownSdk,
    this.nodeStopped,
    required this.end,
    this.forceExit = exit,
  });

  final VoidCallback beginClose;
  final Future<void> Function()? hide;
  final Future<void> Function()? disposeWebViews;
  final Future<void> Function() waitForJob;
  final Duration jobCallTimeout;
  final VoidCallback shutdownSdk;
  final Future<void> Function()? nodeStopped;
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
    beginClose();

    await _attempt('hide', hide);
    await _attempt('dispose webviews', disposeWebViews);
    await _attempt('wait for job', waitForJob, jobCallTimeout);
    try {
      shutdownSdk();
    } catch (e) {
      debugPrint('Window close: SDK shutdown failed: ${e.runtimeType}');
    } finally {
      _shutdownDone = true;
      await _attempt('report node stopped', nodeStopped);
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
