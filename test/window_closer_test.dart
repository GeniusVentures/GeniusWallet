import 'dart:async';
import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genius_api/ffi/genius_api_ffi.dart';
import 'package:genius_api/genius_api.dart';
import 'package:genius_wallet/main.dart';
import 'package:genius_wallet/web/windows_webview_shutdown.dart';
import 'package:genius_wallet/window_closer.dart';
import 'package:window_manager/window_manager.dart';

// The default test binding throws before a required exit reaches the channel.
class _Binding extends AutomatedTestWidgetsFlutterBinding {
  final log = <String>[];

  @override
  Future<AppExitResponse> exitApplication(
    AppExitType exitType, [
    int exitCode = 0,
  ]) async {
    log.add('exit ${exitType.name}');
    return AppExitResponse.exit;
  }
}

class _Api extends Fake implements GeniusApi {
  _Api(this.log);

  final List<String> log;

  @override
  Future<void> waitForJobCall({Duration? timeout}) async {
    log.add('wait');
  }

  @override
  GeniusNodeReturnValue shutdownSDK() {
    log.add('shutdown');
    return GeniusNodeReturnValue.GENIUS_NODE_RET_OK;
  }
}

const _order = ['hide', 'dispose', 'wait', 'shutdown', 'end'];

WindowCloser _recording(List<String> log, {String? fails, String? hangs}) {
  Future<void> step(String name) {
    log.add(name);
    if (name == fails) {
      return Future.error(StateError(name));
    }
    if (name == hangs) {
      return Completer<void>().future;
    }
    return Future.value();
  }

  return WindowCloser(
    hide: () => step('hide'),
    disposeWebViews: () => step('dispose'),
    waitForJob: () => step('wait'),
    shutdownSdk: () {
      log.add('shutdown');
      if (fails == 'shutdown') {
        throw StateError('shutdown');
      }
    },
    end: () => step('end'),
    forceExit: (_) => log.add('exit'),
  );
}

void main() {
  final binding = _Binding();

  for (final platform in ['windows', 'macos', 'linux']) {
    test(
      '$platform protects close at startup and exits after shutdown',
      () async {
        const channel = MethodChannel('window_manager');
        final messenger = binding.defaultBinaryMessenger;
        final log = binding.log..clear();
        final protection = <Object?>[];
        bool? listenerReady;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setPreventClose') {
            listenerReady = windowManager.hasListeners;
            protection.add(call.arguments);
          }
          log.add(call.method);
          return null;
        });
        Future<void> disposeView() async => log.add('dispose');
        WindowsWebViewShutdown.instance.register(disposeView);
        addTearDown(() {
          WindowsWebViewShutdown.instance.unregister(disposeView);
          messenger.setMockMethodCallHandler(channel, null);
          for (final listener
              in windowManager.listeners.whereType<MyWindowListener>()) {
            windowManager.removeListener(listener);
          }
        });

        await initWindowClose(_Api(log), platform);
        expect(protection, [
          {'isPreventClose': true},
        ]);
        expect(listenerReady, isTrue);
        final listener = windowManager.listeners.single as MyWindowListener;
        await listener.onWindowClose();
        expect(log, [
          'ensureInitialized',
          'setPreventClose',
          if (platform != 'linux') 'hide',
          if (platform == 'windows') 'dispose',
          'wait',
          'shutdown',
          platform == 'linux' ? 'exit required' : 'destroy',
        ]);
      },
    );
  }

  test(
    'a second close during a job does nothing and end follows shutdown',
    () async {
      final log = <String>[];
      final disposal = Completer<void>();
      final job = Completer<void>();
      final listener = MyWindowListener(
        WindowCloser(
          disposeWebViews: () {
            log.add('dispose');
            return disposal.future;
          },
          waitForJob: () {
            log.add('wait');
            return job.future;
          },
          shutdownSdk: () {
            log.add('shutdown');
            log.add('returned');
          },
          end: () async => log.add('end'),
        ),
      );
      final closing = listener.onWindowClose();
      await Future<void>.delayed(Duration.zero);
      expect(log, ['dispose']);
      disposal.complete();
      await Future<void>.delayed(Duration.zero);
      expect(log, ['dispose', 'wait']);
      final second = listener.onWindowClose();
      job.complete();
      await Future.wait([closing, second]);
      await listener.onWindowClose();
      expect(log, ['dispose', 'wait', 'shutdown', 'returned', 'end']);
    },
  );

  for (final name in _order) {
    test('close finishes if $name throws', () async {
      final log = <String>[];
      await _recording(log, fails: name).close();
      expect(log, [..._order, if (name == 'end') 'exit']);
    });

    if (name != 'shutdown') {
      test('close finishes if $name never completes', () {
        fakeAsync((clock) {
          final log = <String>[];
          unawaited(_recording(log, hangs: name).close());
          if (name == 'wait') {
            clock.elapse(const Duration(seconds: 9));
            expect(log, ['hide', 'dispose', 'wait']);
            clock.elapse(const Duration(seconds: 1));
          } else {
            clock.elapse(const Duration(seconds: 3));
          }
          expect(log, [..._order, if (name == 'end') 'exit']);
        });
      });
    }
  }
}
