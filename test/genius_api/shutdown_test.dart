import 'package:flutter_test/flutter_test.dart';
import 'package:genius_api/ffi/genius_api_ffi.dart';
import 'package:genius_api/genius_api.dart';
import 'package:local_secure_storage/local_secure_storage.dart';

class _NoStorage extends Fake implements LocalWalletStorage {}

class _Api extends GeniusApi {
  _Api() : super(secureStorage: _NoStorage());

  int nodeShutdowns = 0;
  int disposals = 0;
  StateError? failure;

  @override
  GeniusNodeReturnValue shutdownNativeSdk() {
    nodeShutdowns++;
    if (failure case final error?) {
      throw error;
    }
    return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
  }

  @override
  void dispose() {
    disposals++;
    super.dispose();
  }
}

void main() {
  test('a second shutdown reuses even a non-success result', () {
    final api = _Api()..onNativeSdkStarted();

    final first = api.shutdownSDK();
    final second = api.shutdownSDK();

    expect(first, GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED);
    expect(second, first);
    expect(api.nodeShutdowns, 1);
    expect(api.disposals, 1);
  });

  test('detach does not retry a native shutdown that threw', () {
    final error = StateError('shutdown failed');
    final api = _Api()..failure = error;
    expect(api.shutdownSDK, throwsA(same(error)));
    expect(api.shutdownSDK, throwsA(same(error)));
    expect(api.nodeShutdowns, 1);
    expect(api.disposals, 1);

    api.failure = null;
    api.onNativeSdkStarted();
    api.shutdownSDK();
    expect(api.nodeShutdowns, 2);
  });

  test('a shutdown after a new start reaches the node again', () {
    final api = _Api();
    api.shutdownSDK();
    api.onNativeSdkStarted();
    api.shutdownSDK();
    api.shutdownSDK();

    expect(api.nodeShutdowns, 2);
    expect(api.disposals, 2);
  });
}
