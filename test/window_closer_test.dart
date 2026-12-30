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
  bool hasStartedNativeSdk = true;

  @override
  void appClosing() {
    log.add('closing');
  }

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

const _steps = ['hide', 'dispose', 'wait', 'shutdown', 'node stopped', 'end'];
const _order = ['closing', ..._steps];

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
    beginClose: () => log.add('closing'),
    hide: () => step('hide'),
    disposeWebViews: () => step('dispose'),
    waitForJob: () => step('wait'),
    jobCallTimeout: GeniusApi.jobCallTimeout,
    shutdownSdk: () {
      log.add('shutdown');
      if (fails == 'shutdown') {
        throw StateError('shutdown');
      }
    },
    nodeStopped: () => step('node stopped'),
    end: () => step('end'),
    forceExit: (code) => log.add('exit $code'),
  );
}

void main() {
  final binding = _Binding();

  test(
    'macOS quit exits before SDK startup and on destroy after shutdown',
    () async {
      const channel = MethodChannel('window_manager');
      final messenger = binding.defaultBinaryMessenger;
      final log = <String>[];
      final api = _Api(log)..hasStartedNativeSdk = false;
      final destroyReply = Completer<AppExitResponse>();
      messenger.setMockMethodCallHandler(nodeRunningChannel, (call) async {
        log.add('${call.method} ${call.arguments}');
        return null;
      });
      messenger.setMockMethodCallHandler(channel, (call) async {
        log.add(call.method);
        if (call.method == 'setPreventClose') {
          expect(await binding.handleRequestAppExit(), AppExitResponse.exit);
          expect(log, ['ensureInitialized', 'setPreventClose']);
          api.hasStartedNativeSdk = true;
          expect(await binding.handleRequestAppExit(), AppExitResponse.cancel);
        }
        if (call.method == 'destroy') {
          destroyReply.complete(await binding.handleRequestAppExit());
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(nodeRunningChannel, null);
        final listener = windowManager.listeners.single as MyWindowListener;
        binding.removeObserver(listener);
        windowManager.removeListener(listener);
      });
      await initWindowClose(api, 'macos');
      expect(await destroyReply.future, AppExitResponse.exit);
      expect(log, [
        'ensureInitialized',
        'setPreventClose',
        'closing',
        'hide',
        'wait',
        'shutdown',
        'setNodeRunning false',
        'destroy',
      ]);
    },
  );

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
        messenger.setMockMethodCallHandler(nodeRunningChannel, (call) async {
          log.add('${call.method} ${call.arguments}');
          return null;
        });
        Future<void> disposeView() async => log.add('dispose');
        WindowsWebViewShutdown.instance.register(disposeView);
        addTearDown(() {
          WindowsWebViewShutdown.instance.unregister(disposeView);
          messenger.setMockMethodCallHandler(channel, null);
          messenger.setMockMethodCallHandler(nodeRunningChannel, null);
          for (final listener
              in windowManager.listeners.whereType<MyWindowListener>()) {
            binding.removeObserver(listener);
            windowManager.removeListener(listener);
          }
        });

        await initWindowClose(_Api(log), platform);
        expect(protection, [
          {'isPreventClose': true},
        ]);
        expect(listenerReady, isTrue);
        if (platform != 'macos') {
          expect(await binding.handleRequestAppExit(), AppExitResponse.exit);
          expect(log, ['ensureInitialized', 'setPreventClose']);
        }
        final listener = windowManager.listeners.single as MyWindowListener;
        await listener.onWindowClose();
        expect(log, [
          'ensureInitialized',
          'setPreventClose',
          'closing',
          if (platform != 'linux') 'hide',
          if (platform == 'windows') 'dispose',
          'wait',
          'shutdown',
          if (platform == 'macos') 'setNodeRunning false',
          platform == 'linux' ? 'exit required' : 'destroy',
        ]);
      },
    );
  }

  test('a second quit cancels immediately during the same job wait', () {
    fakeAsync((clock) {
      final log = <String>[];
      final listener = MyWindowListener(_recording(log, hangs: 'wait'));
      final replies = <AppExitResponse>[];
      unawaited(listener.didRequestAppExit().then(replies.add));
      clock.flushMicrotasks();
      expect(log, ['closing', 'hide', 'dispose', 'wait']);
      unawaited(listener.didRequestAppExit().then(replies.add));
      clock.flushMicrotasks();
      expect(replies, [AppExitResponse.cancel, AppExitResponse.cancel]);
      expect(log, ['closing', 'hide', 'dispose', 'wait']);
      clock.elapse(GeniusApi.jobCallTimeout);
      expect(log, _order);
    });
  });

  for (final closeFirst in [true, false]) {
    final order = closeFirst ? 'quit during close' : 'close during quit';
    test('$order runs the close sequence once', () {
      fakeAsync((clock) {
        final log = <String>[];
        final listener = MyWindowListener(_recording(log, hangs: 'wait'));
        AppExitResponse? reply;
        if (closeFirst) {
          unawaited(listener.onWindowClose());
          clock.flushMicrotasks();
        }
        unawaited(listener.didRequestAppExit().then((r) => reply = r));
        clock.flushMicrotasks();
        if (!closeFirst) {
          unawaited(listener.onWindowClose());
          clock.flushMicrotasks();
        }
        expect(reply, AppExitResponse.cancel);
        expect(log, ['closing', 'hide', 'dispose', 'wait']);
        clock.elapse(GeniusApi.jobCallTimeout);
        expect(log, _order);
      });
    });
  }

  test(
    'a second close during a job does nothing and end follows shutdown',
    () async {
      final log = <String>[];
      final disposal = Completer<void>();
      final job = Completer<void>();
      final listener = MyWindowListener(
        WindowCloser(
          beginClose: () => log.add('closing'),
          disposeWebViews: () {
            log.add('dispose');
            return disposal.future;
          },
          waitForJob: () {
            log.add('wait');
            return job.future;
          },
          jobCallTimeout: GeniusApi.jobCallTimeout,
          shutdownSdk: () {
            log.add('shutdown');
            log.add('returned');
          },
          end: () async => log.add('end'),
        ),
      );
      final closing = listener.onWindowClose();
      await Future<void>.delayed(Duration.zero);
      expect(log, ['closing', 'dispose']);
      disposal.complete();
      await Future<void>.delayed(Duration.zero);
      expect(log, ['closing', 'dispose', 'wait']);
      final second = listener.onWindowClose();
      job.complete();
      await Future.wait([closing, second]);
      await listener.onWindowClose();
      expect(log, [
        'closing',
        'dispose',
        'wait',
        'shutdown',
        'returned',
        'end',
      ]);
    },
  );

  test('the job wait ends after the timeout the app passes in', () {
    fakeAsync((clock) {
      final log = <String>[];
      final closer = WindowCloser(
        beginClose: () {},
        waitForJob: () => Completer<void>().future,
        jobCallTimeout: const Duration(seconds: 4),
        shutdownSdk: () => log.add('shutdown'),
        end: () async => log.add('end'),
      );
      unawaited(closer.close());
      clock.elapse(const Duration(seconds: 3));
      expect(log, isEmpty);
      clock.elapse(const Duration(seconds: 1));
      expect(log, ['shutdown', 'end']);
    });
  });

  for (final name in _steps) {
    test('quit finishes if $name throws', () {
      fakeAsync((clock) {
        final log = <String>[];
        final listener = MyWindowListener(_recording(log, fails: name));
        final replies = <AppExitResponse>[];
        unawaited(listener.didRequestAppExit().then(replies.add));
        clock.flushMicrotasks();
        unawaited(listener.didRequestAppExit().then(replies.add));
        clock.flushMicrotasks();
        expect(replies, [AppExitResponse.cancel, AppExitResponse.exit]);
        expect(log, [..._order, if (name == 'end') 'exit 1']);
      });
    });

    if (name != 'shutdown') {
      test('quit finishes if $name never completes', () {
        fakeAsync((clock) {
          final log = <String>[];
          final listener = MyWindowListener(_recording(log, hangs: name));
          unawaited(listener.didRequestAppExit());
          if (name == 'wait') {
            clock.elapse(const Duration(seconds: 9));
            expect(log, ['closing', 'hide', 'dispose', 'wait']);
            clock.elapse(const Duration(seconds: 1));
          } else {
            clock.elapse(const Duration(seconds: 3));
          }
          expect(log, [..._order, if (name == 'end') 'exit 1']);
        });
      });
    }
  }
}
