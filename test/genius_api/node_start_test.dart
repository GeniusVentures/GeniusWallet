import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:genius_api/genius_api.dart';
import 'package:local_secure_storage/local_secure_storage.dart';

class _NoStorage extends Fake implements LocalWalletStorage {}

class _Api extends GeniusApi {
  _Api(this.log, {this.reply})
    : super(
        secureStorage: _NoStorage(),
        setNodeRunning: (running) async {
          log.add('node $running');
          if (running) {
            await reply?.future;
          }
        },
      );

  final List<String> log;

  /// While open, the platform has not answered the running report.
  final Completer<void>? reply;

  Future<bool> askToStart() => allowNodeStart();

  Future<void> startFailed() => nodeStartFailed();
}

void main() {
  test('the platform hears the node is running before it starts', () async {
    final log = <String>[];
    expect(await _Api(log).askToStart(), isTrue);
    expect(log, ['node true']);
  });

  test('a failed start takes the report back', () async {
    final log = <String>[];
    final api = _Api(log);
    await api.askToStart();
    await api.startFailed();
    expect(log, ['node true', 'node false']);
  });

  test('a closing app starts no node and reports nothing', () async {
    final log = <String>[];
    final api = _Api(log)..appClosing();
    expect(await api.askToStart(), isFalse);
    expect(log, isEmpty);
  });

  group('a quit begins while the platform hears the node is running', () {
    late List<String> log;
    late Completer<void> reply;
    late _Api api;
    late Future<bool> answer;

    setUp(() {
      log = <String>[];
      reply = Completer<void>();
      api = _Api(log, reply: reply);
      answer = api.askToStart();
      api.appClosing();
    });

    test('the node is not started and the report is taken back', () async {
      reply.complete();
      expect(await answer, isFalse);
      expect(log, ['node true', 'node false']);
    });

    test('stopped is the last report when the quit reported first', () async {
      await api.startFailed();
      reply.complete();
      expect(await answer, isFalse);
      expect(log, ['node true', 'node false', 'node false']);
    });

    test('stopped is the last report when the quit reports last', () async {
      reply.complete();
      expect(await answer, isFalse);
      await api.startFailed();
      expect(log, ['node true', 'node false', 'node false']);
    });
  });
}
