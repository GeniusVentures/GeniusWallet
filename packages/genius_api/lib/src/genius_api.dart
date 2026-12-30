import 'dart:ffi' as ffi;

import 'package:flutter/foundation.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:convert/convert.dart';
import 'package:ffi/ffi.dart';
import 'package:genius_api/controllers/sgnus_connection_controller.dart';
import 'package:genius_api/controllers/sgnus_transactions_controller.dart';
import 'package:genius_api/ffi/genius_api_ffi.dart';
import 'package:genius_api/ffi/trust_wallet_api_ffi.dart' hide NativeLibrary;
import 'package:genius_api/ffi_bridge_prebuilt.dart';
import 'package:genius_api/genius_api.dart';
import 'package:genius_api/models/account.dart';
import 'package:genius_api/models/sgnus_connection.dart';
import 'package:genius_api/test/dev_overrides.dart';
import 'package:genius_api/tw/any_address.dart';
import 'package:genius_api/tw/coin_util.dart';
import 'package:genius_api/tw/hd_wallet.dart';
import 'package:genius_api/tw/mnemonic_impl.dart';
import 'package:genius_api/tw/private_key.dart';
import 'package:genius_api/tw/stored_key.dart';
import 'package:genius_api/types/security_type.dart';
import 'package:genius_api/types/wallet_type.dart';
import 'package:genius_api/web3/api_response.dart';
import 'package:genius_api/web3/bridge_out_abi.dart';
import 'package:genius_api/web3/send_service.dart';
import 'package:genius_api/web3/web3.dart';
import 'package:local_secure_storage/local_secure_storage.dart';
import 'package:genius_api/proto/SGTransaction.pb.dart';
import 'package:flutter/services.dart'
    show MethodChannel, PlatformException, rootBundle;
import 'package:rxdart/rxdart.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:web3dart/web3dart.dart' show TransactionReceipt;

/// Extension that mirrors [Utf8Pointer.toDartString] on [ffi.Pointer<Utf8>]
/// for inline [ffi.Array]<[ffi.Char]> fields in FFI structs.
extension _CharArrayToDartString on ffi.Array<ffi.Char> {
  /// Reads this null-terminated C string array, reading at most [maxLength]
  /// bytes and decoding as UTF-8; a byte above 0x7F never throws, and this
  /// is identical to the old char-code reader for the ASCII data it reads
  /// today.
  String toDartString(int maxLength) {
    final units = <int>[];
    for (var i = 0; i < maxLength; i++) {
      final c = this[i];
      if (c == 0) break;
      units.add(c & 0xFF);
    }
    return utf8.decode(units, allowMalformed: true);
  }
}

final _sdkAddressPattern = RegExp(r'^0x[0-9a-fA-F]{128}$');

/// [raw] when it is a real SDK account address ("0x" + 128 hex), else null.
String? sdkAddressOrNull(String raw) =>
    _sdkAddressPattern.hasMatch(raw) ? raw : null;

/// Runs `GeniusSDKSelectGeniusAccount` on a worker isolate, which re-opens
/// the native library itself. A worker that dies fails the future.
Future<int> _selectGeniusAccountOffIsolate(String publicAddress) {
  return Isolate.run(() {
    final dylib = loadGeniusSDKLibrary();
    if (dylib == null) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED.index;
    }
    final lib = NativeLibrary(dylib);
    final addressPtr = publicAddress.toNativeUtf8().cast<Char>();
    try {
      return lib.GeniusSDKSelectGeniusAccount(addressPtr);
    } finally {
      malloc.free(addressPtr);
    }
  });
}

/// Runs `GeniusSDKGetCost` on a worker isolate. The closure captures only
/// [jobJson]; the worker re-opens the native library itself.
Future<int> _geniusSdkCostOffIsolate(String jobJson) {
  return Isolate.run(() {
    final dylib = loadGeniusSDKLibrary();
    if (dylib == null) {
      return 0;
    }
    final lib = NativeLibrary(dylib);
    final jsonPointer = jobJson.toNativeUtf8().cast<Char>();
    try {
      return lib.GeniusSDKGetCost(jsonPointer);
    } finally {
      malloc.free(jsonPointer);
    }
  });
}

/// Runs `GeniusSDKProcess` on a worker isolate. Returns the raw native code;
/// the caller maps it.
Future<int> _geniusSdkProcessOffIsolate(String jobJson) {
  return Isolate.run(() {
    final dylib = loadGeniusSDKLibrary();
    if (dylib == null) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED.value;
    }
    final lib = NativeLibrary(dylib);
    final jsonPointer = jobJson.toNativeUtf8().cast<Char>();
    try {
      return lib.GeniusSDKProcess(jsonPointer);
    } finally {
      malloc.free(jsonPointer);
    }
  });
}

/// Deserialized result of [GeniusApi.getInitializationStatus].
class GeniusInitStatus {
  /// Initialization progress from 0.0 to 1.0.
  final double percentage;

  /// Human-readable status message.
  final String message;

  const GeniusInitStatus({required this.percentage, required this.message});
}

/// Caller-supplied metadata carried on a child registration. [peersCut]
/// holds the raw uint64 bits as a Dart int (negative once the top bit is
/// set), never range-checked here.
class ChildRegistrationMetadata {
  const ChildRegistrationMetadata({
    this.gameId = '',
    this.publisherId = '',
    this.devWallet = '',
    this.peersCut = 0,
  });

  final String gameId;
  final String publisherId;
  final String devWallet;
  final int peersCut;
}

/// One child registered under a main account: public addresses, the
/// registration order, and its metadata.
class ChildRegistration {
  const ChildRegistration({
    required this.childAddress,
    required this.mainAddress,
    required this.sequence,
    this.metadata = const ChildRegistrationMetadata(),
  });

  final String childAddress;
  final String mainAddress;
  final int sequence;
  final ChildRegistrationMetadata metadata;

  /// Registered before main addresses were sent bare, so the node can't match
  /// the main's signature: only a Detach and a fresh Register fix it.
  bool get legacyMain => mainAddress.toLowerCase().startsWith('0x0x');
}

/// The result of a registrations read, so a zero-count success (empty list)
/// stays distinguishable from a query failure (non-OK, also empty).
typedef ChildRegistrations = ({
  GeniusNodeReturnValue result,
  List<ChildRegistration> entries,
});

/// Lets a caller branch on a registrations read without importing the raw
/// FFI binding file for two enum comparisons.
extension ChildRegistrationsStatus on ChildRegistrations {
  bool get isOk => result == GeniusNodeReturnValue.GENIUS_NODE_RET_OK;

  bool get isNotInitialized =>
      result == GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
}

/// Drives a registrations query through injected native calls so its free
/// contract (copy first, free a non-null array exactly once) can be tested
/// without the real SDK. [GeniusApi.getChildRegistrations] is the caller.
@visibleForTesting
ChildRegistrations collectChildRegistrations(
  String mainAddress, {
  required int Function(
    ffi.Pointer<ffi.Char>,
    ffi.Pointer<ffi.Pointer<GeniusRegistrationDiscoveryEntry>>,
    ffi.Pointer<ffi.Uint64>,
  )
  query,
  required void Function(ffi.Pointer<ffi.Void>) free,
}) {
  final current = _queryRegistrations(sdkAddressPtr(mainAddress), query, free);
  if (current.result != GeniusNodeReturnValue.GENIUS_NODE_RET_OK) {
    return current;
  }
  // Links made before main addresses were sent bare still store the 0x form;
  // list them too so the user can see they need re-linking.
  final legacy = _queryRegistrations(
    '0x${_bareHex(mainAddress)}'.toNativeUtf8().cast<Char>(),
    query,
    free,
  );
  // A failed legacy read could hide every child, so the whole read fails.
  if (legacy.result != GeniusNodeReturnValue.GENIUS_NODE_RET_OK) {
    return legacy;
  }
  final seen = {for (final e in current.entries) e.childAddress.toLowerCase()};
  return (
    result: current.result,
    entries: [
      ...current.entries,
      for (final e in legacy.entries)
        if (seen.add(e.childAddress.toLowerCase())) e,
    ],
  );
}

/// One discovery call. Takes ownership of [mainPtr] and frees it.
ChildRegistrations _queryRegistrations(
  ffi.Pointer<ffi.Char> mainPtr,
  int Function(
    ffi.Pointer<ffi.Char>,
    ffi.Pointer<ffi.Pointer<GeniusRegistrationDiscoveryEntry>>,
    ffi.Pointer<ffi.Uint64>,
  )
  query,
  void Function(ffi.Pointer<ffi.Void>) free,
) {
  final entriesPtrPtr = calloc<ffi.Pointer<GeniusRegistrationDiscoveryEntry>>();
  final countPtr = calloc<ffi.Uint64>();
  try {
    final rv = query(mainPtr, entriesPtrPtr, countPtr);
    final mapped = _mapNodeReturnValue(rv);
    final entries = entriesPtrPtr.value;
    try {
      if (mapped != GeniusNodeReturnValue.GENIUS_NODE_RET_OK) {
        return (result: mapped, entries: const <ChildRegistration>[]);
      }
      final count = countPtr.value;
      final list = <ChildRegistration>[];
      if (entries != nullptr) {
        for (var i = 0; i < count; i++) {
          final e = entries[i];
          list.add(
            ChildRegistration(
              childAddress: e.child_address.address.toDartString(131),
              mainAddress: e.main_address.address.toDartString(131),
              sequence: e.sequence,
              metadata: ChildRegistrationMetadata(
                gameId: e.metadata.game_id.toDartString(128),
                publisherId: e.metadata.publisher_id.toDartString(128),
                devWallet: e.metadata.dev_wallet.toDartString(128),
                peersCut: e.metadata.peers_cut,
              ),
            ),
          );
        }
      }
      return (result: mapped, entries: list);
    } finally {
      if (entries != nullptr) {
        free(entries.cast<ffi.Void>());
      }
    }
  } finally {
    malloc.free(mainPtr);
    calloc.free(entriesPtrPtr);
    calloc.free(countPtr);
  }
}

/// The SDK hands addresses out with a `0x` prefix but keys registrations,
/// UTXOs and signers by the bare hex, so every address passed back strips it.
/// The caller frees the result with `malloc.free`.
@visibleForTesting
Pointer<Char> sdkAddressPtr(String address) =>
    _bareHex(address).toNativeUtf8().cast<Char>();

String _bareHex(String address) =>
    address.startsWith('0x') || address.startsWith('0X')
    ? address.substring(2)
    : address;

/// Writes [m]'s three strings into [out] as NUL-terminated UTF-8, each
/// capped at 127 bytes, and copies [ChildRegistrationMetadata.peersCut]
/// unchecked. Returns false and writes nothing if a string is too long.
@visibleForTesting
bool writeRegistrationMetadata(
  ffi.Pointer<GeniusRegistrationMetadata> out,
  ChildRegistrationMetadata m,
) {
  final gameId = utf8.encode(m.gameId);
  final publisherId = utf8.encode(m.publisherId);
  final devWallet = utf8.encode(m.devWallet);
  if (gameId.length > 127 ||
      publisherId.length > 127 ||
      devWallet.length > 127) {
    return false;
  }
  _writeMetadataField(out.ref.game_id, gameId);
  _writeMetadataField(out.ref.publisher_id, publisherId);
  _writeMetadataField(out.ref.dev_wallet, devWallet);
  out.ref.peers_cut = m.peersCut;
  return true;
}

void _writeMetadataField(ffi.Array<ffi.Char> field, List<int> bytes) {
  for (var i = 0; i < bytes.length; i++) {
    field[i] = bytes[i];
  }
  field[bytes.length] = 0;
}

/// Writes [amountGnus] into [out] as UTF-8 plus a NUL terminator. Returns
/// false and writes nothing if it exceeds the 21-byte value field.
@visibleForTesting
bool writeTokenValue(ffi.Pointer<GeniusTokenValue> out, String amountGnus) {
  final bytes = utf8.encode(amountGnus);
  if (bytes.length > 21) {
    return false;
  }
  for (var i = 0; i < bytes.length; i++) {
    out.ref.value[i] = bytes[i];
  }
  out.ref.value[bytes.length] = 0;
  return true;
}

/// `null` unless `0 <= v < 2^64`; otherwise the raw 64-bit pattern as a
/// (possibly negative) Dart int, ready for an `ffi.Uint64` parameter.
@visibleForTesting
int? uint64Arg(BigInt v) {
  if (v < BigInt.zero || v >= (BigInt.one << 64)) {
    return null;
  }
  return v.toSigned(64).toInt();
}

/// Writes [bytes] as lowercase hex ASCII into [out], NUL-terminated.
/// [out] must hold `bytes.length * 2 + 1` bytes.
@visibleForTesting
void writeHexAscii(Uint8List bytes, Uint8List out) {
  const digits = '0123456789abcdef';
  for (var i = 0; i < bytes.length; i++) {
    out[i * 2] = digits.codeUnitAt(bytes[i] >> 4);
    out[i * 2 + 1] = digits.codeUnitAt(bytes[i] & 0x0f);
  }
  out[bytes.length * 2] = 0;
}

/// Pads an odd-length hex string with a leading zero so it parses byte-
/// aligned.
String _padHexEven(String hex) => hex.length.isOdd ? '0$hex' : hex;

/// SuperGenius network ids (sgns_version.hpp). Only staging ships: its peers
/// and bootstrap node are bundled, and swapping just `net_id` cannot reach
/// another net. Add a member only with that net's full config.
enum SgnsNet {
  staging(333);

  const SgnsNet(this.netId);

  final int netId;
}

File _sgnsOverrideFile(Directory overridesDir) =>
    File('${overridesDir.path}/sgns_config.json');

/// The net chosen in `overrides/sgns_config.json`; anything missing, unreadable
/// or not one of [SgnsNet]'s ids reads as [SgnsNet.staging].
Future<SgnsNet> readSgnsNet(Directory overridesDir) async {
  final file = _sgnsOverrideFile(overridesDir);
  if (!await file.exists()) {
    return SgnsNet.staging;
  }
  try {
    final decoded = jsonDecode(await file.readAsString());
    final netId = decoded is Map ? decoded['net_id'] : null;
    return SgnsNet.values.firstWhere(
      (n) => n.netId == netId,
      orElse: () => SgnsNet.staging,
    );
  } catch (e) {
    debugPrint('Failed to parse sgns_config override: $e');
    return SgnsNet.staging;
  }
}

/// Persists [net] for the next SDK start; [SgnsNet.staging] deletes the override.
/// Returns whether the effective net changed.
Future<bool> writeSgnsNet(Directory overridesDir, SgnsNet net) async {
  final previous = await readSgnsNet(overridesDir);
  final file = _sgnsOverrideFile(overridesDir);
  if (net == SgnsNet.staging) {
    if (await file.exists()) {
      await file.delete();
    }
  } else {
    await overridesDir.create(recursive: true);
    await file.writeAsString(jsonEncode({'net_id': net.netId}));
  }
  return previous != net;
}

/// The bundled sgns_config with only `net_id` overridden; no other override
/// key is read, so a tampered file cannot change bootstrap nodes or keys.
Future<String> mergeSgnsConfig(
  String bundledJson,
  Directory overridesDir,
) async {
  final net = await readSgnsNet(overridesDir);
  if (net == SgnsNet.staging) {
    return bundledJson;
  }
  final merged = jsonDecode(bundledJson) as Map<String, dynamic>;
  merged['net_id'] = net.netId;
  return jsonEncode(merged);
}

/// Writes [tokenId]'s hex bytes into [out], or all zeros (the default token)
/// when null. Mirrors the parse every other token-id wrapper already has.
@visibleForTesting
void writeTokenId(ffi.Pointer<GeniusTokenID> out, String? tokenId) {
  if (tokenId == null) {
    for (var i = 0; i < 32; i++) {
      out.ref.data[i] = 0;
    }
    return;
  }
  final cleanTokenId = _padHexEven(
    tokenId.startsWith('0x') ? tokenId.substring(2) : tokenId,
  );
  final maxBytes = (cleanTokenId.length ~/ 2).clamp(0, 32);
  for (var i = 0; i < maxBytes; i++) {
    final hexByte = cleanTokenId.substring(i * 2, i * 2 + 2);
    out.ref.data[i] = int.parse(hexByte, radix: 16);
  }
}

GeniusNodeReturnValue _mapNodeReturnValue(int value) {
  try {
    return GeniusNodeReturnValue.fromValue(value);
  } catch (e) {
    debugPrint("Unknown GeniusNodeReturnValue: $value");
    return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
  }
}

/// Runs one operation at a time, in call order. A failed operation does not
/// block the next one.
class _SerialQueue {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() op) {
    final result = _tail.then((_) => op());
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }
}

class GeniusApi {
  static const MethodChannel _platformChannel = MethodChannel(
    'ai.gnus.genius_wallet/platform',
  );

  final LocalWalletStorage _secureStorage;
  final Future<void> Function(bool running)? _setNodeRunning;
  final _ffiBridgePrebuilt = FFIBridgePrebuilt();
  final _sgnusConnectionController = SGNUSConnectionController();
  final _sgnusTransactionsController = SGNUSTransactionsController();
  final _walletsController = BehaviorSubject<List<Wallet>>.seeded([]);
  late String _address;
  bool _isSdkInitialized = false;
  bool _hasStartedNativeSdk = false;
  bool _appClosing = false;
  GeniusNodeReturnValue? _shutdownResult;
  AsyncError? _shutdownFailure;
  // Memoized deliberately, never reset: initSDK()'s only caller is
  // AppBloc._onInitializeSDK, gated by router.dart's sdkStatus ==
  // AppStatus.initial, which goes permanently false once that handler
  // completes regardless of outcome. The operation is already
  // architecturally run-at-most-once per session; this Future just makes
  // that true when two dispatches race during the frozen boot window
  // (E1). Do not add a reset "for cleanliness".
  Future<void>? _initFuture;

  static const String _overridesDirName = 'overrides';

  static const Set<String> _networkConfigOverrideKeys = {
    'pubsub_port',
    'pubsub_bind_address',
    'upnp_enabled',
    'high_water',
    'low_water',
  };

  bool get isSdkInitialized => _isSdkInitialized;

  bool get hasStartedNativeSdk => _hasStartedNativeSdk;

  /// The SDK's config folder, with a trailing slash. Usable before init.
  Future<String> get jsonFilePath async =>
      '${(await appDataDirectory()).path}/';

  Future<String> get overridesDirPath async =>
      '${await jsonFilePath}$_overridesDirName';

  Future<SgnsNet> sgnsNet() async =>
      readSgnsNet(Directory(await overridesDirPath));

  Future<bool> setSgnsNet(SgnsNet net) async =>
      writeSgnsNet(Directory(await overridesDirPath), net);

  Set<String> get networkConfigOverrideKeys => _networkConfigOverrideKeys;

  /// See [LocalWalletStorage.writeFailure].
  ValueListenable<bool> get secureStorageFailed =>
      LocalWalletStorage.writeFailure;

  GeniusApi({
    required LocalWalletStorage secureStorage,
    Future<void> Function(bool running)? setNodeRunning,
  }) : _secureStorage = secureStorage,
       _setNodeRunning = setNodeRunning;

  Future<void> requestPermissions() async {
    try {
      if (await Permission.storage.isDenied) {
        await Permission.storage.request();
      }
      if (await Permission.location.isDenied) {
        await Permission.location.request();
      }
    } catch (e) {
      debugPrint("❌ Failed to check permissions ${e.toString()}");
    }
  }

  /// Returns a [Stream] of the wallets that the device has saved.
  Stream<List<Wallet>> getWallets() {
    return _walletsController.stream;
  }

  /// Refreshes the wallet list from secure storage and updates the stream.
  Future<void> loadStoredWallets() async {
    final wallets = await _secureStorage.getAllWallets();
    _walletsController.add(wallets);
  }

  SGNUSTransactionsController getSGNUSTransactionsController() {
    return _sgnusTransactionsController;
  }

  Stream<List<Transaction>> getSGNUSTransactionsStream() {
    return getSGNUSTransactionsController().stream;
  }

  SGNUSConnectionController getSGNUSController() {
    return _sgnusConnectionController;
  }

  Stream<SGNUSConnection> getSGNUSConnectionStream() {
    return getSGNUSController().stream;
  }

  Future<Account?> getAccount() async {
    return await _secureStorage.loadAccount();
  }

  Future<void> saveAccount(Account account) async {
    return await _secureStorage.saveAccount(account);
  }

  Future<void> saveAccountBalance(double balance) async {
    return await _secureStorage.saveAccountBalance(balance);
  }

  Future<void> updateAccountFetchDate() async {
    return await _secureStorage.updateAccountFetchDate();
  }

  /// The wallet each SDK account was produced from. See
  /// [LocalWalletStorage.getSDKAccountLinks].
  Future<Map<String, SDKAccountLink>> getSDKAccountLinks() =>
      _secureStorage.getSDKAccountLinks();

  /// See [LocalWalletStorage.removeSDKAccountLink].
  Future<void> removeSDKAccountLink(String sdkAddress) =>
      _secureStorage.removeSDKAccountLink(sdkAddress);

  Future<void> initSDK() => _initFuture ??= _doInitSDK();

  Future<void> _doInitSDK() async {
    requestPermissions();

    final storedKey = await _secureStorage.getSDKDefaultWalletKey();
    if (storedKey == null) {
      debugPrint("No suitable wallet found");
      return;
    }

    await _initSDK(storedKey);
  }

  /// The window-close path calls it first, so a node start still preparing
  /// gives up instead of coming up after the shutdown.
  void appClosing() {
    _appClosing = true;
  }

  /// Tells the platform the node is about to run, unless the app is closing.
  /// The answer says whether the native start may go ahead.
  @protected
  Future<bool> allowNodeStart() async {
    if (_appClosing) {
      debugPrint('App is closing; the node is not started');
      return false;
    }
    await _setNodeRunning?.call(true);
    // The close may have begun while the platform was being told.
    if (_appClosing) {
      await nodeStartFailed();
      return false;
    }
    return true;
  }

  /// Takes back the report of [allowNodeStart] when the native start failed.
  @protected
  Future<void> nodeStartFailed() async {
    await _setNodeRunning?.call(false);
  }

  Future<void> _initSDK(StoredKey storedKey) async {
    if (_isSdkInitialized) {
      return;
    }

    await _initializeAndroidKeyStore();

    final basePath = await prepareConfigFiles();
    final devConfig = await rootBundle.loadString('assets/dev_config.json');
    if (!await allowNodeStart()) {
      return;
    }
    try {
      if (!await _startNativeSdk(storedKey, basePath, devConfig)) {
        return;
      }
    } catch (_) {
      await nodeStartFailed();
      rethrow;
    }

    // The native node needs shutdown even if publishing its address fails.
    onNativeSdkStarted();
    var rawAddress = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetAddress();
    _address = rawAddress.address.toDartString(131);

    getSGNUSController().updateConnection(
      SGNUSConnection(
        sgnusAddress: _address,
        walletAddress:
            storedKey
                .wallet("")
                ?.getAddressForCoin(TWCoinType.TWCoinTypeEthereum) ??
            "",
        isConnected: true,
      ),
    );

    _isSdkInitialized = true;

    // Pinning the key the node now knows keeps later starts from adding an
    // SDK account each time readAll() happens to list another wallet first.
    try {
      await _secureStorage.saveSDKDefaultWalletAddress(
        storedKey.account(0).address(),
      );
    } catch (_) {
      debugPrint('Failed to record the SDK default wallet');
    }

    // The start account never goes through _registerWallet's diff below, so
    // it needs its own link: this is the only place both addresses are known
    // for it, on every start including a fresh install's first wallet.
    if (sdkAddressOrNull(_address) != null) {
      try {
        await _secureStorage.saveSDKAccountLink(
          _address,
          storedKey.account(0).address(),
          storedKey.name(),
        );
      } catch (_) {
        debugPrint('Failed to record the SDK account link');
      }
    }
  }

  /// Starts the native node for [storedKey]. A failed decrypt or start answers
  /// false with the platform already told; only an unexpected error throws.
  Future<bool> _startNativeSdk(
    StoredKey storedKey,
    String basePath,
    String devConfig,
  ) async {
    final basePathPtr = basePath.toNativeUtf8();
    final devConfigPtr = devConfig.toNativeUtf8();

    ffi.Pointer<ffi.Char> retVal;
    if (storedKey.isMnemonic()) {
      final started = storedKey.withMnemonic(
        (mnemonic) => _ffiBridgePrebuilt.sgnsLib.GeniusSDKInitWithMnemonic(
          basePathPtr.cast(),
          devConfigPtr.cast(),
          mnemonic,
        ),
      );
      if (started == null) {
        debugPrint("Error: failed to decrypt mnemonic");
        malloc.free(basePathPtr);
        malloc.free(devConfigPtr);
        await nodeStartFailed();
        return false;
      }
      retVal = started;
    } else {
      final privateKey = storedKey.privateKey(
        TWCoinType.TWCoinTypeEthereum,
        Uint8List(0),
      )!;
      final twLib = _ffiBridgePrebuilt.twLib;
      final twData = twLib.TWPrivateKeyData(privateKey.nativehandle.cast());
      final keyBytes = twLib.TWDataBytes(
        twData,
      ).asTypedList(twLib.TWDataSize(twData));
      final length = keyBytes.length * 2;
      final keyPtr = calloc<Uint8>(length + 1);
      final hexBuf = keyPtr.asTypedList(length + 1);
      try {
        writeHexAscii(keyBytes, hexBuf);
        retVal = _ffiBridgePrebuilt.sgnsLib.GeniusSDKInitWithKey(
          basePathPtr.cast(),
          devConfigPtr.cast(),
          keyPtr.cast(),
        );
      } finally {
        hexBuf.fillRange(0, hexBuf.length, 0);
        calloc.free(keyPtr);
        twLib.TWDataReset(twData);
        twLib.TWDataDelete(twData);
        privateKey.delete();
      }
    }
    malloc.free(basePathPtr);
    malloc.free(devConfigPtr);

    if (retVal == nullptr) {
      debugPrint("Error: failed to init SDK");
      await nodeStartFailed();
      return false;
    }
    return true;
  }

  Future<void> _initializeAndroidKeyStore() async {
    if (!Platform.isAndroid) {
      return;
    }

    try {
      await _platformChannel.invokeMethod<bool>('initializeAndroidKeyStore');
    } on PlatformException catch (e) {
      throw StateError(
        'Failed to initialize Android KeyStoreHelper: ${e.message}',
      );
    }
  }

  /// Saves [storedKey] (unless [save] is false) and starts its SDK account.
  /// Returns whether the SDK holds the account. Never throws, so a failure
  /// here never undoes or hides a save that already happened.
  Future<bool> _registerWallet(StoredKey storedKey, {bool save = true}) async {
    final wasAlreadyInitialized = _isSdkInitialized;
    final before = getAvailableAccounts();

    if (save) {
      await _secureStorage.saveStoredKey(storedKey);
    }

    try {
      await _initSDK(storedKey);

      bool sdkHasAccount;
      if (wasAlreadyInitialized) {
        // _initSDK returned early and did NOT register this account on the
        // SDK side. Register it now.
        final result = _addToSDK(storedKey);
        sdkHasAccount = result == GeniusNodeReturnValue.GENIUS_NODE_RET_OK;

        // Only a clean single new address is trustworthy enough to record;
        // zero or several leaves this wallet for the backfill pass instead
        // of guessing.
        final after = getAvailableAccounts();
        final newAddresses = after
            .map((a) => a.toLowerCase())
            .toSet()
            .difference(before.map((a) => a.toLowerCase()).toSet());
        if (newAddresses.length == 1) {
          try {
            await _secureStorage.saveSDKAccountLink(
              newAddresses.single,
              storedKey.account(0).address(),
              storedKey.name(),
            );
          } catch (_) {
            debugPrint('Failed to record the SDK account link');
          }
        }
      } else {
        sdkHasAccount = _isSdkInitialized;
      }

      // Wallets saved while the node was down get their link the moment it
      // starts; this also mops up anything the diff above left unlinked.
      await linkExistingSDKAccounts();

      await loadStoredWallets();
      return sdkHasAccount;
    } catch (_) {
      debugPrint('Failed to bring up the SDK account for a saved wallet');
      await loadStoredWallets();
      return false;
    }
  }

  // ponytail: read from the SDK source, not tested live: AddAccountWith* only
  // derives and stores the account and never selects it, so this skips the
  // account gate. If the SDK starts selecting on add, run it inside the gate.
  /// Adds [key]'s account to the running SDK, the same re-add step
  /// `_registerWallet` and the backfill pass both need, but returning the
  /// result so a caller can react to more than a clean single new address.
  GeniusNodeReturnValue _addToSDK(StoredKey key) {
    if (key.isMnemonic()) {
      if (!_isSdkInitialized) {
        return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
      }
      return key.withMnemonic(
            (mnemonic) => _mapNodeReturnValue(
              _ffiBridgePrebuilt.sgnsLib.GeniusSDKAddAccountWithMnemonic(
                mnemonic,
              ),
            ),
          ) ??
          GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
    }
    final privateKey = key.privateKey(
      TWCoinType.TWCoinTypeEthereum,
      Uint8List(0),
    );
    if (privateKey == null) {
      return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
    }
    final twLib = _ffiBridgePrebuilt.twLib;
    final twData = twLib.TWPrivateKeyData(privateKey.nativehandle.cast());
    try {
      return addAccountWithPrivateKey(
        twLib.TWDataBytes(twData).asTypedList(twLib.TWDataSize(twData)),
      );
    } finally {
      twLib.TWDataReset(twData);
      twLib.TWDataDelete(twData);
      privateKey.delete();
    }
  }

  /// Links every stored key wallet that predates this feature where the
  /// link can be proven, skipping any already linked so a fully linked
  /// install makes no SDK add calls. No-ops if the SDK is not running.
  Future<void> linkExistingSDKAccounts() async {
    if (!_isSdkInitialized) {
      return;
    }
    try {
      final links = await _secureStorage.getSDKAccountLinks();
      // A link whose account the node no longer has is stale (its delete
      // stopped half way), so its wallet gets an account again.
      final accounts = getAvailableAccounts()
          .map((a) => a.toLowerCase())
          .toSet();
      final linkedWalletAddresses = links.entries
          .where((e) => accounts.contains(e.key.toLowerCase()))
          .map((e) => e.value.walletAddress.toLowerCase())
          .toSet();
      final storedKeys = await _secureStorage.getStoredKeys();
      final Map<String, SDKAccountLink> newLinks;
      try {
        final unlinked = storedKeys
            .where(
              (key) => !linkedWalletAddresses.contains(
                key.account(0).address().toLowerCase(),
              ),
            )
            .map(
              (key) => (
                walletAddress: key.account(0).address(),
                walletName: key.name(),
                reAdd: () => _addToSDK(key),
              ),
            )
            .toList();

        newLinks = backfillLinks(
          unlinked: unlinked,
          accounts: getAvailableAccounts,
          linkedSDKAddresses: links.keys.toSet(),
        );
      } finally {
        for (final key in storedKeys) {
          key.delete();
        }
      }

      for (final entry in newLinks.entries) {
        await _secureStorage.saveSDKAccountLink(
          entry.key,
          entry.value.walletAddress,
          entry.value.walletName,
        );
      }
    } catch (_) {
      debugPrint('Failed to backfill SDK account links');
    }
  }

  // ponytail: an account that cannot be proven this way stays 'Unlinked'
  // forever; the upgrade is an SDK call that derives an address from a key
  // without registering it, so no re-add is needed to prove a match.

  /// Decides which unlinked wallet produced which leftover SDK address by
  /// re-adding each key and diffing the account list; a single new address
  /// or a one-to-one leftover pair links, anything wider stays unlinked.
  @visibleForTesting
  static Map<String, SDKAccountLink> backfillLinks({
    required List<
      ({
        String walletAddress,
        String walletName,
        GeniusNodeReturnValue Function() reAdd,
      })
    >
    unlinked,
    required List<String> Function() accounts,
    required Set<String> linkedSDKAddresses,
  }) {
    final newLinks = <String, SDKAccountLink>{};
    final eliminationCandidates =
        <({String walletAddress, String walletName})>[];

    for (final wallet in unlinked) {
      final before = accounts().map((a) => a.toLowerCase()).toSet();
      final result = wallet.reAdd();
      if (result != GeniusNodeReturnValue.GENIUS_NODE_RET_OK) {
        continue;
      }
      final after = accounts().map((a) => a.toLowerCase()).toSet();
      final added = after.difference(before);
      if (added.length == 1) {
        newLinks[added.single] = (
          walletAddress: wallet.walletAddress,
          walletName: wallet.walletName,
        );
      } else if (added.isEmpty) {
        eliminationCandidates.add((
          walletAddress: wallet.walletAddress,
          walletName: wallet.walletName,
        ));
      } else {
        return newLinks;
      }
    }

    if (eliminationCandidates.length == 1) {
      final claimed = {...linkedSDKAddresses, ...newLinks.keys};
      final leftover = accounts()
          .map((a) => a.toLowerCase())
          .toSet()
          .difference(claimed);
      if (leftover.length == 1) {
        newLinks[leftover.single] = eliminationCandidates.single;
      }
    }

    return newLinks;
  }

  Future<Map<String, dynamic>> _loadUserOverrides(
    Directory overridesDir,
    String fileName,
  ) async {
    final file = File('${overridesDir.path}/$fileName');
    if (!await file.exists()) {
      return {};
    }

    try {
      final content = await file.readAsString();
      final decoded = jsonDecode(content);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      debugPrint('User overrides $fileName is not a JSON object, ignoring');
    } catch (e) {
      debugPrint('Failed to parse user overrides $fileName: $e');
    }
    return {};
  }

  Map<String, dynamic> _applyOverrides(
    Map<String, dynamic> defaults,
    Map<String, dynamic> overrides, {
    Set<String>? whitelist,
  }) {
    final merged = Map<String, dynamic>.from(defaults);
    for (final entry in overrides.entries) {
      if (whitelist != null && !whitelist.contains(entry.key)) {
        debugPrint('Skipping non-whitelisted override key: ${entry.key}');
        continue;
      }

      if (entry.value is Map<String, dynamic> &&
          merged[entry.key] is Map<String, dynamic>) {
        merged[entry.key] = _applyOverrides(
          merged[entry.key] as Map<String, dynamic>,
          entry.value as Map<String, dynamic>,
        );
      } else {
        merged[entry.key] = entry.value;
      }
    }
    return merged;
  }

  Future<String> prepareConfigFiles() async {
    try {
      final directory = await appDataDirectory();
      debugPrint('Base path directory: ${directory.path}');

      final overridesDir = Directory('${directory.path}/$_overridesDirName');
      if (!await overridesDir.exists()) {
        await overridesDir.create(recursive: true);
      }

      for (final fileName in [
        'network_config.json',
        'crdt_config.json',
        'log_config.json',
      ]) {
        final overrideFile = File('${overridesDir.path}/$fileName');
        if (!await overrideFile.exists()) {
          await overrideFile.writeAsString('{}');
        }
      }

      final devConfig = await rootBundle.loadString('assets/dev_config.json');
      await File('${directory.path}/dev_config.json').writeAsString(devConfig);

      final sgnsConfig = await rootBundle.loadString('assets/sgns_config.json');
      await File(
        '${directory.path}/sgns_config.json',
      ).writeAsString(await mergeSgnsConfig(sgnsConfig, overridesDir));

      await _writeMergedConfig(
        directory: directory,
        overridesDir: overridesDir,
        fileName: 'network_config.json',
        whitelist: _networkConfigOverrideKeys,
      );
      await _writeMergedConfig(
        directory: directory,
        overridesDir: overridesDir,
        fileName: 'crdt_config.json',
      );
      await _writeMergedConfig(
        directory: directory,
        overridesDir: overridesDir,
        fileName: 'log_config.json',
      );

      return '${directory.path}/';
    } catch (e) {
      debugPrint('Error in prepareConfigFiles: $e');
      rethrow;
    }
  }

  Future<void> _writeMergedConfig({
    required Directory directory,
    required Directory overridesDir,
    required String fileName,
    Set<String>? whitelist,
  }) async {
    final defaultsJson = await rootBundle.loadString('assets/$fileName');
    final defaults = jsonDecode(defaultsJson) as Map<String, dynamic>;
    final overrides = await _loadUserOverrides(overridesDir, fileName);
    final merged = _applyOverrides(defaults, overrides, whitelist: whitelist);
    await File('${directory.path}/$fileName').writeAsString(jsonEncode(merged));
  }

  void reloadLogConfig() {
    if (!_isSdkInitialized) {
      return;
    }
    _ffiBridgePrebuilt.sgnsLib.GeniusSDKLoadLogConfig();
  }

  Future<double> getGasFees() async {
    return .001;
  }

  Future<void> storeUserPin(String pin) async =>
      await _secureStorage.storeUserPin(pin);

  /// Verifies that the saved user pin matches [pin].
  Future<bool> verifyUserPin(String pin) async =>
      await _secureStorage.verifyUserPin(pin);

  Future<bool> userExists() async => await _secureStorage.pinExists();

  String? getHRPStrideValue() {
    return _ffiBridgePrebuilt.twLib
        .stringForHRP(TWHRP.TWHRPStride)
        .cast<Utf8>()
        .toDartString();
  }

  Pointer<Void> createWalletWithSize(int size) {
    return _ffiBridgePrebuilt.twLib.TWDataCreateWithSize(size);
  }

  GeniusNodeReturnValue mintTokens(
    int amount,
    String transactionHash,
    String chainId,
    String tokenId,
  ) {
    final Pointer<Utf8> transhash = transactionHash.toNativeUtf8();
    final Pointer<Utf8> chainid = chainId.toNativeUtf8();

    // Create GeniusTokenID from string
    final tokenIdData = calloc<GeniusTokenID>();

    // Parse hex string token_id and fill the data array
    // Padded to the full 32 bytes: a short id such as '0' would otherwise
    // read past its end.
    String cleanTokenId =
        (tokenId.startsWith('0x') ? tokenId.substring(2) : tokenId).padLeft(
          64,
          '0',
        );

    for (int i = 0; i < 32 && i * 2 < cleanTokenId.length; i++) {
      String hexByte = cleanTokenId.substring(i * 2, (i + 1) * 2);
      tokenIdData.ref.data[i] = int.parse(hexByte, radix: 16);
    }

    final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKMint(
      amount,
      transhash as Pointer<Char>,
      chainid as Pointer<Char>,
      tokenIdData.ref,
    );

    calloc.free(tokenIdData);
    malloc.free(transhash);
    malloc.free(chainid);

    return _mapNodeReturnValue(result);
  }

  void dispose() {
    _walletsController.close();
    _sgnusConnectionController.dispose();
    _sgnusTransactionsController.dispose();
  }

  @visibleForTesting
  void onNativeSdkStarted() {
    _hasStartedNativeSdk = true;
    _shutdownResult = null;
    _shutdownFailure = null;
  }

  // Window close and lifecycle detach can both request the same shutdown.
  GeniusNodeReturnValue shutdownSDK() {
    final previous = _shutdownResult;
    if (previous != null) {
      return previous;
    }
    final failure = _shutdownFailure;
    if (failure != null) {
      Error.throwWithStackTrace(failure.error, failure.stackTrace);
    }

    _isSdkInitialized = false;
    try {
      final result = shutdownNativeSdk();
      _shutdownResult = result;
      debugPrint("Shutting Down SDK: $result");
      return result;
    } catch (error, stack) {
      _shutdownFailure = AsyncError(error, stack);
      rethrow;
    } finally {
      dispose();
    }
  }

  @protected
  GeniusNodeReturnValue shutdownNativeSdk() {
    return _mapNodeReturnValue(_ffiBridgePrebuilt.sgnsLib.GeniusSDKShutdown());
  }

  // ponytail: the SDK holds one global mutex for the whole cost call (it makes
  // a live price request) and the whole process call. Main-isolate SDK polls
  // such as the processing-status tick and balance reads wait behind it and can
  // still hitch the UI. Upgrade path: an SDK that does not hold the mutex.
  Future<int> requestGeniusSDKCostAsync({required String jobJson}) async {
    if (jobJson.isEmpty || !_isSdkInitialized) {
      return 0;
    }

    try {
      return await _geniusSdkCostOffIsolate(jobJson);
    } catch (e, stackTrace) {
      debugPrint("Error in GeniusSDKGetCost: $e");
      debugPrint('$stackTrace');
      return 0;
    }
  }

  Future<GeniusNodeReturnValue> requestGeniusSDKProcessAsync({
    required String jobJson,
  }) async {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }

    if (jobJson.isEmpty) {
      return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
    }

    final call = _geniusSdkProcessOffIsolate(jobJson);
    _processInFlight = call;
    try {
      return _mapNodeReturnValue(await call);
    } finally {
      if (identical(_processInFlight, call)) {
        _processInFlight = null;
      }
    }
  }

  Future<void>? _processInFlight;

  /// Process credits whichever account the SDK runs as. Static because that
  /// account is process-wide native state.
  static final _accountGate = _SerialQueue();

  /// How long a native account select may hold the account gate.
  static const _selectAccountTimeout = Duration(seconds: 30);

  /// Runs Process only if the SDK runs as [expectedAccount], and returns null
  /// when it does not. The check and the run hold the account gate, so an
  /// account switch requested meanwhile waits until Process has finished.
  Future<GeniusNodeReturnValue?> requestGeniusSDKProcessAsAccount({
    required String jobJson,
    required String expectedAccount,
  }) => _asAccount(
    expectedAccount,
    () => requestGeniusSDKProcessAsync(jobJson: jobJson),
  );

  /// Runs [op] under the account gate only if the SDK runs as
  /// [expectedAccount]; null when it does not.
  Future<T?> _asAccount<T>(String expectedAccount, Future<T> Function() op) =>
      _accountGate.run(() async {
        if (getSelectedAccountAddress()?.toLowerCase() !=
            expectedAccount.toLowerCase()) {
          return null;
        }
        return op();
      });

  static const jobCallTimeout = Duration(seconds: 10);

  /// Resolves once an in-flight process call has finished, or after [timeout],
  /// so a burned job does not meet a shut-down node. The window-close path
  /// awaits it before [shutdownSDK].
  // ponytail: only window close waits; the `detached` shutdown is synchronous
  // and a close mid-burn is uncovered. Upgrade: one job-call queue that
  // shutdown drains.
  Future<void> waitForJobCall({Duration timeout = jobCallTimeout}) async {
    final pending = _processInFlight;
    if (pending == null) {
      return;
    }
    try {
      await pending.timeout(timeout);
    } catch (_) {
      // Timed out or the call failed; either way shutdown goes ahead.
    }
  }

  // Take in a created wallet and return the mnemonic
  Future<List<String>> getRecoveryPhrase(HDWallet wallet) async {
    return wallet.mnemonic().split(' ');
  }

  /// The name a wallet gets when nothing else names it: the first 5 and
  /// last 4 characters of its ETH address.
  String _defaultWalletName(String ethAddress) =>
      "${ethAddress.substring(0, 5)}...${ethAddress.substring(ethAddress.length - 4)}";

  // Currently we just create a account with Ethereum wallet for the user
  Future<void> saveWallet(HDWallet wallet) async {
    String mnemonic = wallet.mnemonic();
    String ethAddress = wallet.getAddressForCoin(TWCoinType.TWCoinTypeEthereum);
    String walletName = wallet.name ?? _defaultWalletName(ethAddress);
    StoredKey? storedKey = StoredKey.importHDWallet(
      mnemonic,
      walletName,
      "",
      TWCoinType.TWCoinTypeEthereum,
    );

    if (storedKey == null) {
      return;
    }

    await _registerWallet(storedKey);
  }

  Future<bool> validateWalletImport({
    required TWCoinType coinType,
    required String walletName,
    required String walletType,
    required SecurityType securityType,
    required String securityValue,
    String? password,
  }) async {
    if (securityType == SecurityType.passphrase) {
      return await importWalletFromMnemonic(
        securityValue,
        walletName,
        coinType,
      );
    }

    if (securityType == SecurityType.privateKey) {
      return await importWalletFromPrivateKey(
        securityValue,
        walletName,
        coinType,
      );
    }

    if (securityType == SecurityType.address) {
      return await importWalletFromAddress(securityValue, walletName, coinType);
    }

    if (securityType == SecurityType.keystore) {
      return await importWalletFromKeyStore(
        securityValue,
        password,
        walletName,
        coinType,
      );
    }

    return false;
  }

  Future<bool> importWalletFromKeyStore(
    String json,
    String? password,
    String walletName,
    TWCoinType coinType,
  ) async {
    StoredKey? storedKey = StoredKey.importJson(json);

    if (storedKey == null) {
      return false;
    }

    final mnemonic = storedKey.decryptMnemonic(
      Uint8List.fromList(password?.codeUnits ?? List.empty()),
    );

    final pk = hex.encode(
      storedKey.decryptPrivateKey(
            Uint8List.fromList(password?.codeUnits ?? List.empty()),
          ) ??
          List.empty(),
    );

    if (mnemonic == null || pk == "") {
      return false;
    }

    await _registerWallet(storedKey);

    return true;
  }

  Future<bool> importWalletFromAddress(
    String address,
    String walletName,
    TWCoinType coinType,
  ) async {
    if (!AnyAddress.isValid(address, coinType)) {
      debugPrint('Invalid Address');
      return false;
    }

    await _secureStorage.saveWatchedWallet(
      Wallet(
        balance: 0,
        walletName: walletName,
        currencySymbol: CoinUtil.getSymbol(coinType),
        coinType: coinType,
        walletType: WalletType.tracking,
        address: address,
      ),
    );

    await loadStoredWallets();

    return true;
  }

  Future<bool> importWalletFromMnemonic(
    String mnemonic,
    String walletName,
    TWCoinType coinType,
  ) async {
    StoredKey? storedKey = StoredKey.importHDWallet(
      mnemonic,
      walletName,
      "",
      coinType,
    );

    if (storedKey == null) {
      return false;
    }

    await _registerWallet(storedKey);

    return true;
  }

  Future<bool> importWalletFromPrivateKey(
    String privateKey,
    String walletName,
    TWCoinType coinType,
  ) async {
    final privateKeyData = Uint8List.fromList(hex.decode(privateKey));
    StoredKey? storedKey = StoredKey.importPrivateKey(
      privateKeyData,
      walletName,
      "",
      coinType,
    );

    if (storedKey == null) {
      return false;
    }

    await _registerWallet(storedKey);

    return true;
  }

  Future<void> renameWallet(String address, String newName) async {
    await _secureStorage.renameWallet(address, newName);
    await loadStoredWallets();
  }

  Future<void> deleteWallet(String address, {required bool watchOnly}) async {
    await _secureStorage.deleteWallet(address, watchOnly: watchOnly);
    await loadStoredWallets();
  }

  String getMinionsBalance([String? tokenId]) {
    if (!_isSdkInitialized) {
      return "0";
    }

    final tokenIdData = calloc<GeniusTokenID>();

    if (tokenId != null) {
      // Parse provided token ID
      final cleanTokenId = _padHexEven(
        tokenId.startsWith('0x') ? tokenId.substring(2) : tokenId,
      );

      // Parse hex bytes big-endian (most significant byte first)
      final maxBytes = (cleanTokenId.length ~/ 2).clamp(0, 32);
      for (int i = 0; i < maxBytes; i++) {
        final hexByte = cleanTokenId.substring(i * 2, i * 2 + 2);
        tokenIdData.ref.data[i] = int.parse(hexByte, radix: 16);
      }
    }

    final balance = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetBalance(
      tokenIdData.ref,
    );
    calloc.free(tokenIdData);
    return balance.toString();
  }

  String getSGNUSBalance() {
    if (!_isSdkInitialized) {
      return "0";
    }
    GeniusTokenValue tokenValue = _ffiBridgePrebuilt.sgnsLib
        .GeniusSDKGetBalanceGNUS();
    return tokenValue.value.toDartString(22);
  }

  /// Task ids this account submitted or processed (up to [limit], newest
  /// first). Returns null when the SDK is not initialized or the bundled SDK
  /// build does not export GeniusSDKGetMyTaskIds — callers keep their
  /// null/empty contract values instead of inventing data.
  List<String>? getMyTaskIds({int limit = 50, int offset = 0}) {
    if (!_isSdkInitialized) {
      return null;
    }
    try {
      final ptr = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetMyTaskIds(
        limit,
        offset,
      );
      // Newline-separated ids in an SDK-malloc'd buffer; free after reading.
      final raw = ptr.cast<Utf8>().toDartString();
      _ffiBridgePrebuilt.sgnsLib.GeniusSDKFree(ptr.cast<ffi.Void>());
      return raw
          .split('\n')
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
    } on ArgumentError {
      return null;
    }
  }

  /// Raw serialized SGProcessing.TaskResult bytes for a task, or null when the
  /// task is unknown/unfinished or the bundled SDK build predates the call.
  /// Decoding needs a Dart SGProcessing proto — the bytes are the payload.
  Uint8List? getTaskResultBytes(String taskId) {
    if (!_isSdkInitialized || taskId.isEmpty) {
      return null;
    }
    try {
      final taskPtr = taskId.toNativeUtf8().cast<Char>();
      final array = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetTaskResult(taskPtr);
      if (array.size == 0) {
        return null;
      }
      return Uint8List.fromList(array.ptr.asTypedList(array.size));
    } on ArgumentError {
      return null;
    }
  }

  DateTime parseTimestamp(int timestamp) {
    // Determine the unit by the timestamp's magnitude and convert to microseconds.
    int us;
    final len = timestamp.abs().toString().length;

    if (len >= 19) {
      us = timestamp ~/ 1000; // nanoseconds
    } else if (len >= 17) {
      us = timestamp ~/ 10; // 100-nanosecond intervals (Windows FILETIME)
    } else if (len >= 16) {
      us = timestamp; // microseconds
    } else if (len >= 13) {
      us = timestamp * 1000; // milliseconds
    } else {
      us = timestamp * 1000000; // seconds
    }

    try {
      final dt = DateTime.fromMicrosecondsSinceEpoch(us);
      if (dt.year >= 2020 && dt.year <= 2100) {
        return dt;
      }
    } catch (_) {}

    // Fallback: treat raw value as milliseconds
    return DateTime.fromMillisecondsSinceEpoch(timestamp);
  }

  void streamSGNUSTransactions() {
    if (!_isSdkInitialized) {
      return;
    }

    var transactions = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetOutTransactions();

    List<Transaction> ret = List.generate(transactions.size, (i) {
      var buffer = transactions.ptr[i].ptr.asTypedList(
        transactions.ptr[i].size,
      );
      var header = DAGWrapper.fromBuffer(buffer).dagStruct;

      var fromAddress = String.fromCharCodes(header.sourceAddr);

      var recipients = List<TransferRecipients>.empty(growable: true);

      List<TransferOutput>? rawRecipients;

      if (header.type == "escrow") {
        rawRecipients = EscrowTx.fromBuffer(buffer).utxoParams.outputs;
      } else if (header.type == "mint") {
        recipients.add(
          TransferRecipients(
            amount: MintTx.fromBuffer(buffer).amount.toString(),
            toAddr: "",
          ),
        );
      } else if (header.type == "process") {
        // No recipients in this kind of transaction
      } else if (header.type == "transfer") {
        rawRecipients = TransferTx.fromBuffer(buffer).utxoParams.outputs;
      }

      if (rawRecipients != null) {
        recipients.addAll(
          rawRecipients.map(
            (output) => TransferRecipients(
              toAddr: output.destAddr
                  .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
                  .join(),
              amount: output.encryptedAmount.toString(),
            ),
          ),
        );
      }

      Transaction trans = Transaction(
        hash: String.fromCharCodes(header.dataHash),
        fromAddress: fromAddress,
        recipients: recipients,
        timeStamp: parseTimestamp(header.timestamp.toInt()),
        transactionDirection: _address == fromAddress
            ? TransactionDirection.sent
            : TransactionDirection.received,
        fees: '0',
        coinSymbol: 'minions',
        transactionStatus: TransactionStatus.completed,
        isSGNUS: true,
        type: TransactionType.fromString(header.type),
      );

      return trans;
    });

    // Sort by timestamp, newest first
    ret.sort((a, b) => a.timeStamp.compareTo(b.timeStamp));

    _ffiBridgePrebuilt.sgnsLib.GeniusSDKFreeTransactions(transactions);

    getSGNUSTransactionsController().setTransactions(ret);
  }

  GeniusNodeReturnValue transferTokens(
    int amount,
    String address, {
    String? tokenId,
  }) {
    final convertedAddress = calloc<GeniusAddress>();
    final tokenIdData = calloc<GeniusTokenID>();

    final bytes = Uint8List.fromList(address.codeUnits);

    for (int i = 0; i < address.length; ++i) {
      convertedAddress.ref.address[i] = bytes[i];
    }

    if (tokenId == null) {
      // Use default token (all zeros)
      for (int i = 0; i < 32; i++) {
        tokenIdData.ref.data[i] = 0;
      }
    } else {
      // Parse provided token ID
      String cleanTokenId = tokenId.startsWith('0x')
          ? tokenId.substring(2)
          : tokenId;

      for (int i = 0; i < 32 && i * 2 < cleanTokenId.length; i++) {
        String hexByte = cleanTokenId.substring(i * 2, (i + 1) * 2);
        tokenIdData.ref.data[i] = int.parse(hexByte, radix: 16);
      }
    }

    final ret = _ffiBridgePrebuilt.sgnsLib.GeniusSDKTransfer(
      amount,
      convertedAddress,
      tokenIdData.ref,
    );

    calloc.free(convertedAddress);
    calloc.free(tokenIdData);

    return _mapNodeReturnValue(ret);
  }

  double getGNUSPrice() {
    if (!_isSdkInitialized) {
      return 0.0;
    }
    return _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetGNUSPrice();
  }

  String getBalanceGNUSString() {
    if (!_isSdkInitialized) {
      return "0";
    }
    final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetBalanceGNUSString();
    return result.cast<Utf8>().toDartString();
  }

  /// Returns a list of available Genius account addresses.
  /// Each address is a hex string. Returns an empty list if the SDK is not
  /// initialized or no accounts are available.
  List<String> getAvailableAccounts() {
    if (!_isSdkInitialized) {
      return [];
    }
    final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetAvailableAccounts();
    if (result == nullptr) {
      return [];
    }
    final rawString = result.cast<Utf8>().toDartString();
    _ffiBridgePrebuilt.sgnsLib.GeniusSDKFree(result.cast<ffi.Void>());
    return rawString
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  /// Selects the active Genius account on a short-lived isolate. It is the
  /// only native account switch, and it waits behind the account gate so it
  /// never lands inside [requestGeniusSDKProcessAsAccount].
  Future<GeniusNodeReturnValue> selectGeniusAccountAsync(
    String publicAddress,
  ) => _accountGate.run(() async {
    if (getStartAccountAddress() == null) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    // ponytail: a timed-out select frees the gate while its native call may
    // still land, so a later Process could start just before it. Upgrade:
    // an SDK call that switches and processes under its own lock.
    final result = await _selectGeniusAccountOffIsolate(
      publicAddress,
    ).timeout(_selectAccountTimeout);
    return _mapNodeReturnValue(result);
  });

  /// Whether [mnemonic] is a valid BIP-39 phrase, by Trust Wallet core's rule.
  bool isValidMnemonic(String mnemonic) => MnemonicImpl.isValid(mnemonic);

  /// Whether [privateKeyHex] is a valid secp256k1 private key, `0x` optional as
  /// the SDK accepts it. Anything not 32 hex bytes never reaches native code.
  bool isValidPrivateKey(String privateKeyHex) {
    final digits = privateKeyHex.startsWith(RegExp('0[xX]'))
        ? privateKeyHex.substring(2)
        : privateKeyHex;
    // Checked before decoding: a huge paste is refused without being copied.
    if (digits.length != PrivateKey.privateKeySize * 2) {
      return false;
    }
    final List<int> bytes;
    try {
      bytes = hex.decode(digits);
    } on FormatException {
      return false;
    }
    final data = Uint8List.fromList(bytes);
    try {
      return bytes.length == PrivateKey.privateKeySize &&
          PrivateKey.isValid(data, TWCurve.TWCurveSECP256k1);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
      data.fillRange(0, data.length, 0);
    }
  }

  /// Adds a new Genius account to the SDK using an Ethereum private key.
  /// The key is hex-encoded straight into a native buffer, never a Dart
  /// `String`, so the only copy can be wiped once the SDK call returns.
  GeniusNodeReturnValue addAccountWithPrivateKey(Uint8List privateKey) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final length = privateKey.length * 2;
    final keyPtr = calloc<Uint8>(length + 1);
    final hexBuf = keyPtr.asTypedList(length + 1);
    try {
      writeHexAscii(privateKey, hexBuf);
      return _mapNodeReturnValue(
        _ffiBridgePrebuilt.sgnsLib.GeniusSDKAddAccountWithPrivateKey(
          keyPtr.cast<Char>(),
        ),
      );
    } finally {
      hexBuf.fillRange(0, hexBuf.length, 0);
      calloc.free(keyPtr);
    }
  }

  /// Deletes a Genius account from the SDK. The currently selected account
  /// cannot be deleted — the SDK will refuse the operation.
  GeniusNodeReturnValue deleteAccount(String publicAddress) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final addressPtr = publicAddress.toNativeUtf8().cast<Char>();
    final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKDeleteAccount(
      addressPtr,
    );
    malloc.free(addressPtr);
    return _mapNodeReturnValue(result);
  }

  /// Sets the payout address for processing rewards on the currently selected
  /// Genius account.
  GeniusNodeReturnValue setPayoutAddress(String publicAddress) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final addressPtr = publicAddress.toNativeUtf8().cast<Char>();
    final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKSetPayoutAddress(
      addressPtr,
    );
    malloc.free(addressPtr);
    return _mapNodeReturnValue(result);
  }

  /// Returns the public address of the currently selected Genius account,
  /// or null when there is none: the SDK is not initialized, or it answers
  /// with a placeholder such as "0xUNVAILABLE" while an account switch lands.
  String? getSelectedAccountAddress() {
    if (!_isSdkInitialized) {
      return null;
    }
    final rawAddress = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetAddress();
    return sdkAddressOrNull(
      rawAddress.address.toDartString(GENIUS_SDK_ADDRESS_SIZE),
    );
  }

  /// The SDK account the node was started with. Every start imports its key
  /// again, so a delete of this account would not survive a restart.
  String? getStartAccountAddress() {
    if (!_isSdkInitialized) {
      return null;
    }
    // Start read a placeholder: the first real address is still the start
    // account, because neither select call switches before this is known.
    final known = sdkAddressOrNull(_address);
    if (known != null) {
      return known;
    }
    final now = getSelectedAccountAddress();
    if (now != null) {
      _address = now;
    }
    return now;
  }

  String? getSelectedAccountMnemonic() {
    if (!_isSdkInitialized) {
      return null;
    }
    final rawMnemonic = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetMnemonic();
    if (rawMnemonic.mnemonic[0] == 0) {
      return null;
    }
    final mnemonic = rawMnemonic.mnemonic.toDartString(
      GENIUS_SDK_MAX_MNEMONIC_SIZE,
    );
    return mnemonic;
  }

  GeniusNodeReturnValue payDev(int amount, {String? tokenId}) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }

    final tokenIdData = calloc<GeniusTokenID>();

    if (tokenId == null) {
      // Use default token (all zeros)
      for (int i = 0; i < 32; i++) {
        tokenIdData.ref.data[i] = 0;
      }
    } else {
      // Parse provided token ID
      String cleanTokenId = tokenId.startsWith('0x')
          ? tokenId.substring(2)
          : tokenId;

      for (int i = 0; i < 32 && i * 2 < cleanTokenId.length; i++) {
        String hexByte = cleanTokenId.substring(i * 2, (i + 1) * 2);
        tokenIdData.ref.data[i] = int.parse(hexByte, radix: 16);
      }
    }

    final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKPayDev(
      amount,
      tokenIdData.ref,
    );
    calloc.free(tokenIdData);

    return _mapNodeReturnValue(result);
  }

  /// The children registered under [mainAddress], in SDK order. Zero
  /// registrations is a valid empty list, not an error.
  ChildRegistrations getChildRegistrations(String mainAddress) {
    if (!_isSdkInitialized) {
      return (
        result: GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED,
        entries: const <ChildRegistration>[],
      );
    }
    return collectChildRegistrations(
      mainAddress,
      query: _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetRegistrationsForMain,
      free: _ffiBridgePrebuilt.sgnsLib.GeniusSDKFree,
    );
  }

  /// [childAddress]'s balance summed across every token it holds, in Minion
  /// Tokens -- not a GNUS amount; [getChildBalance] reads one token. The native call returns the uint64 reinterpreted as a signed
  /// 64-bit int, so the top bit must be restored here rather than trusted.
  BigInt getChildBalanceAll(String childAddress) {
    if (!_isSdkInitialized) {
      return BigInt.zero;
    }
    final addressPtr = sdkAddressPtr(childAddress);
    try {
      final raw = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetChildBalanceAll(
        addressPtr,
      );
      return BigInt.from(raw).toUnsigned(64);
    } finally {
      malloc.free(addressPtr);
    }
  }

  /// The node's PubSub handle as an opaque address, or null before the node
  /// starts it. Node-owned -- nothing here releases it.
  int? getPubSubHandle() {
    if (!_isSdkInitialized) {
      return null;
    }
    final ptr = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetPubSub();
    return ptr == nullptr ? null : ptr.address;
  }

  /// Registers this node as a child wallet under [mainAddress]. `RET_OK`
  /// means submitted, not confirmed by consensus.
  GeniusNodeReturnValue registerChild(
    String mainAddress,
    ChildRegistrationMetadata metadata,
  ) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final addressPtr = sdkAddressPtr(mainAddress);
    final metadataPtr = calloc<GeniusRegistrationMetadata>();
    try {
      if (!writeRegistrationMetadata(metadataPtr, metadata)) {
        return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
      }
      final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKRegisterChild(
        addressPtr,
        metadataPtr.ref,
      );
      return _mapNodeReturnValue(result);
    } finally {
      malloc.free(addressPtr);
      calloc.free(metadataPtr);
    }
  }

  /// [childAddress]'s balance for one token, in Minion Tokens.
  BigInt getChildBalance(String childAddress, {String? tokenId}) {
    if (!_isSdkInitialized) {
      return BigInt.zero;
    }
    final addressPtr = sdkAddressPtr(childAddress);
    final tokenIdPtr = calloc<GeniusTokenID>();
    try {
      writeTokenId(tokenIdPtr, tokenId);
      final raw = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetChildBalance(
        addressPtr,
        tokenIdPtr.ref,
      );
      return BigInt.from(raw).toUnsigned(64);
    } finally {
      malloc.free(addressPtr);
      calloc.free(tokenIdPtr);
    }
  }

  /// Funds [childAddress] with [amountMinions] Minion Tokens. `RET_OK` means
  /// submitted, not confirmed by consensus.
  GeniusNodeReturnValue fundChild(
    BigInt amountMinions,
    String childAddress, {
    String? tokenId,
  }) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final amount = uint64Arg(amountMinions);
    if (amount == null) {
      return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
    }
    final addressPtr = sdkAddressPtr(childAddress);
    final tokenIdPtr = calloc<GeniusTokenID>();
    try {
      writeTokenId(tokenIdPtr, tokenId);
      final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKFundChild(
        amount,
        addressPtr,
        tokenIdPtr.ref,
      );
      return _mapNodeReturnValue(result);
    } finally {
      malloc.free(addressPtr);
      calloc.free(tokenIdPtr);
    }
  }

  /// Funds [childAddress] with a GNUS-string [amountGnus]. `RET_OK` means
  /// submitted, not confirmed by consensus.
  GeniusNodeReturnValue fundChildGnus(String amountGnus, String childAddress) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final amountPtr = calloc<GeniusTokenValue>();
    final addressPtr = sdkAddressPtr(childAddress);
    try {
      if (!writeTokenValue(amountPtr, amountGnus)) {
        return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
      }
      final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKFundChildGNUS(
        amountPtr,
        addressPtr,
      );
      return _mapNodeReturnValue(result);
    } finally {
      calloc.free(amountPtr);
      malloc.free(addressPtr);
    }
  }

  /// Recovers [amountMinions] Minion Tokens from [childAddress] back to this
  /// node. `RET_OK` means submitted, not confirmed by consensus.
  GeniusNodeReturnValue recoverFromChild(
    BigInt amountMinions,
    String childAddress, {
    String? tokenId,
  }) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final amount = uint64Arg(amountMinions);
    if (amount == null) {
      return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
    }
    final addressPtr = sdkAddressPtr(childAddress);
    final tokenIdPtr = calloc<GeniusTokenID>();
    try {
      writeTokenId(tokenIdPtr, tokenId);
      final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKRecoverFromChild(
        amount,
        addressPtr,
        tokenIdPtr.ref,
      );
      return _mapNodeReturnValue(result);
    } finally {
      malloc.free(addressPtr);
      calloc.free(tokenIdPtr);
    }
  }

  /// Recovers a GNUS-string [amountGnus] from [childAddress] back to this
  /// node. `RET_OK` means submitted, not confirmed by consensus.
  GeniusNodeReturnValue recoverFromChildGnus(
    String amountGnus,
    String childAddress,
  ) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final amountPtr = calloc<GeniusTokenValue>();
    final addressPtr = sdkAddressPtr(childAddress);
    try {
      if (!writeTokenValue(amountPtr, amountGnus)) {
        return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
      }
      final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKRecoverFromChildGNUS(
        amountPtr,
        addressPtr,
      );
      return _mapNodeReturnValue(result);
    } finally {
      calloc.free(amountPtr);
      malloc.free(addressPtr);
    }
  }

  /// Ends this node's own child-wallet registration under its current main.
  /// `RET_OK` means submitted, not confirmed by consensus.
  GeniusNodeReturnValue detachChild(ChildRegistrationMetadata metadata) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final metadataPtr = calloc<GeniusRegistrationMetadata>();
    try {
      if (!writeRegistrationMetadata(metadataPtr, metadata)) {
        return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
      }
      final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKDetachChild(
        metadataPtr.ref,
      );
      return _mapNodeReturnValue(result);
    } finally {
      calloc.free(metadataPtr);
    }
  }

  /// Changes this node's registered main wallet to [newMainAddress]. `RET_OK`
  /// means submitted, not confirmed by consensus.
  GeniusNodeReturnValue replaceMain(
    String newMainAddress,
    ChildRegistrationMetadata metadata,
  ) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final addressPtr = sdkAddressPtr(newMainAddress);
    final metadataPtr = calloc<GeniusRegistrationMetadata>();
    try {
      if (!writeRegistrationMetadata(metadataPtr, metadata)) {
        return GeniusNodeReturnValue.GENIUS_NODE_INVALID_ARGUMENT;
      }
      final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKReplaceMain(
        addressPtr,
        metadataPtr.ref,
      );
      return _mapNodeReturnValue(result);
    } finally {
      malloc.free(addressPtr);
      calloc.free(metadataPtr);
    }
  }

  /// Creates a main-initiated revoke transaction against [childAddress].
  /// `RET_OK` means submitted, not confirmed by consensus.
  GeniusNodeReturnValue revokeChild(String childAddress) {
    if (!_isSdkInitialized) {
      return GeniusNodeReturnValue.GENIUS_NODE_ERROR_NOT_INITIALIZED;
    }
    final addressPtr = sdkAddressPtr(childAddress);
    try {
      final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKRevokeChild(
        addressPtr,
      );
      return _mapNodeReturnValue(result);
    } finally {
      malloc.free(addressPtr);
    }
  }

  /// Burns [amountToBurn] and credits [sgnsAccount] (default: the account
  /// selected at the call). [beforeBroadcast] gets the signed hash before the
  /// send and a throw cancels it. A failure that carries data may be on chain.
  Future<ApiResponse<String>> bridgeOut({
    required String contractAddress,
    required String rpcUrl,
    required String address,
    required String amountToBurn,
    required int sourceChainId,
    required int destinationChainId,
    String? sgnsAccount,
    Future<void> Function(String txHash)? beforeBroadcast,
  }) async {
    final account = sgnsAccount ?? getSelectedAccountAddress();
    final minions = gnusToMinions(amountToBurn);
    if (minions == null) {
      return ApiResponse.error("Error: Invalid amount");
    }
    if (account == null) {
      return ApiResponse.error(bridgeAccountNotReadyMessage);
    }

    final wallet = await _secureStorage.getWallet(address);

    if (wallet == null) {
      return ApiResponse.error("Error: Could not find Wallet");
    }

    final (:burn, :form) = await Web3(geniusApi: this)
        .executeBridgeOutTransaction(
          contractAddress: contractAddress,
          rpcUrl: rpcUrl,
          amountToBurn: amountToBurn,
          sourceChainId: sourceChainId,
          destinationChainId: destinationChainId,
          sgnsAccount: account,
          wallet: wallet,
          beforeBroadcast: beforeBroadcast,
        );

    return creditBurn(
      burn,
      form: form,
      minions: minions,
      account: account,
      chainId: destinationChainId,
    );
  }

  /// Mints a confirmed [burn] as [account] where [walletCreditsBurn] says the
  /// wallet must. A mint that fails or finds another account selected keeps
  /// the hash as a recoverable [bridgeCreditFailedMessage], never a success.
  @visibleForTesting
  Future<ApiResponse<String>> creditBurn(
    ApiResponse<String> burn, {
    required BridgeOutForm? form,
    required int minions,
    required String account,
    required int chainId,
  }) async {
    final hash = burn.data;
    if (!burn.isSuccess || hash == null || form == null) {
      return burn;
    }
    if (!walletCreditsBurn(form)) {
      return burn;
    }
    GeniusNodeReturnValue? minted;
    try {
      minted = await _asAccount(
        account,
        () async => mintTokens(minions, hash, '$chainId', '0'),
      );
    } catch (e) {
      debugPrint('GeniusSDKMint failed after burn: ${e.runtimeType}');
    }
    if (minted != GeniusNodeReturnValue.GENIUS_NODE_RET_OK) {
      return ApiResponse.unconfirmed(hash, bridgeCreditFailedMessage);
    }
    return burn;
  }

  Future<ApiResponse<String>> getBrigeOutGasCost({
    required String contractAddress,
    required String rpcUrl,
    required String address,
    required String amountToBurn,
    required int sourceChainId,
    required int destinationChainId,
  }) async {
    final wallet = await _secureStorage.getWallet(address);

    if (wallet == null) {
      return ApiResponse.error("Error: Could not find Wallet");
    }

    final web3 = Web3(geniusApi: this);
    final gasResponse = await web3.getBrigeOutGasCost(
      contractAddress: contractAddress,
      rpcUrl: rpcUrl,
      amountToBurn: amountToBurn,
      sourceChainId: sourceChainId,
      destinationChainId: destinationChainId,
      sgnsAccount: getSelectedAccountAddress(),
      wallet: wallet,
    );

    if (!gasResponse.isSuccess) {
      return ApiResponse.error(
        gasResponse.errorMessage ?? "Failed to retrieve gas costs",
      );
    }

    final gasPriceInGwei = web3.getGasPriceInGwei(gasResponse.data);

    // Return as a nicely formatted string
    return ApiResponse.success("${gasPriceInGwei?.toStringAsFixed(2)} Gwei");
  }

  /// How much of [contractAddress] the [spender] may already move on [owner]'s
  /// behalf, in raw base units. A read — no wallet, no signature.
  Future<BigInt> allowance({
    required String owner,
    required String spender,
    required String contractAddress,
    required String rpcUrl,
  }) => Web3(geniusApi: this).allowance(
    owner: owner,
    spender: spender,
    contractAddress: contractAddress,
    rpcUrl: rpcUrl,
  );

  /// [address]'s balance of the token at [contractAddress], as the exact
  /// integer the contract returned. A read — no wallet, no signature.
  Future<BigInt> rawBalanceOf({
    required String address,
    required String contractAddress,
    required String rpcUrl,
  }) => Web3(geniusApi: this).rawBalanceOf(
    address: address,
    contractAddress: contractAddress,
    rpcUrl: rpcUrl,
  );

  /// [rawBalanceOf], except a failed read throws rather than reading as zero:
  /// a send must not mistake "unknown" for "none".
  Future<BigInt> readTokenBalance({
    required String address,
    required String contractAddress,
    required String rpcUrl,
  }) => Web3(geniusApi: this).readTokenBalance(
    address: address,
    contractAddress: contractAddress,
    rpcUrl: rpcUrl,
  );

  /// Grants [spender] an allowance of exactly [amount] raw base units over the
  /// token at [contractAddress], signed by the wallet at [address].
  Future<ApiResponse<String>> approve({
    required String contractAddress,
    required String rpcUrl,
    required String address,
    required String spender,
    required BigInt amount,
    required int chainId,
  }) async {
    final wallet = await _secureStorage.getWallet(address);
    final web3 = Web3(geniusApi: this);

    return web3.approve(
      contractAddress: contractAddress,
      rpcUrl: rpcUrl,
      wallet: wallet,
      spender: spender,
      amount: amount,
      chainId: chainId,
    );
  }

  /// [address]'s balance of the chain's native coin, in wei. A read — no
  /// wallet, no signature.
  Future<BigInt> nativeBalance({
    required String address,
    required String rpcUrl,
  }) =>
      Web3(geniusApi: this).readNativeBalance(address: address, rpcUrl: rpcUrl);

  /// A priced EIP-1559 send from [sender] to [recipient] -- the fee to show
  /// before approval, not the signed transaction itself. Throws
  /// [SendFeeUnavailable] when no fee could be read.
  Future<SendFee> estimateSendFee({
    required String rpcUrl,
    required String sender,
    required String recipient,
    Uint8List? data,
    BigInt? value,
    int? chainId,
  }) => Web3(geniusApi: this).readSendFee(
    rpcUrl: rpcUrl,
    sender: sender,
    recipient: recipient,
    data: data,
    value: value,
    chainId: chainId,
  );

  /// [hash]'s on-chain receipt, or null while it is still unconfirmed. A
  /// read — no wallet, no signature.
  Future<TransactionReceipt?> transactionReceipt({
    required String hash,
    required String rpcUrl,
  }) => Web3(geniusApi: this).readReceipt(hash: hash, rpcUrl: rpcUrl);

  /// Whether [address] carries contract code on-chain. A read — no wallet,
  /// no signature.
  Future<bool> hasCode({required String address, required String rpcUrl}) =>
      Web3(geniusApi: this).readHasCode(address: address, rpcUrl: rpcUrl);

  Future<ApiResponse<String>> signAndSendTransaction({
    required Map<String, dynamic> tx,
    required String rpcUrl,
    required String address,
    required int sourceChainId,
  }) async {
    final wallet = await _secureStorage.getWallet(address);
    final web3 = Web3(geniusApi: this);

    final privateKey = getDevPrivateKey() ?? web3.getPrivateKeyStr(wallet);

    final resp = await web3.signAndSendTransaction(
      tx: tx,
      rpcUrl: rpcUrl,
      chainId: sourceChainId,
      privateKey: privateKey,
    );

    return resp;
  }

  GeniusProcessingStatusInfo getProcessingStatus() {
    final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetProcessingStatus();
    return result;
  }

  /// Returns the current SDK initialization status.
  GeniusInitStatus getInitializationStatus() {
    final result = _ffiBridgePrebuilt.sgnsLib
        .GeniusSDKGetInitializationStatus();
    final message = result.message.cast<Utf8>().toDartString();
    _ffiBridgePrebuilt.sgnsLib.GeniusSDKFree(result.message.cast<ffi.Void>());
    return GeniusInitStatus(percentage: result.percentage, message: message);
  }

  GeniusTransactionManagerState getTransactionManagerState() {
    final result = _ffiBridgePrebuilt.sgnsLib
        .GeniusSDKGetTransactionManagerState();
    return _mapTransactionManagerState(result);
  }

  GeniusNodeState getNodeState() {
    final result = _ffiBridgePrebuilt.sgnsLib.GeniusSDKGetNodeState();
    return _mapNodeState(result);
  }

  GeniusTransactionManagerState _mapTransactionManagerState(int value) {
    try {
      return GeniusTransactionManagerState.fromValue(value);
    } catch (e) {
      debugPrint("Unknown GeniusTransactionManagerState: $value");
      return GeniusTransactionManagerState.GENIUS_TM_STATE_CREATING;
    }
  }

  GeniusNodeState _mapNodeState(int value) {
    try {
      return GeniusNodeState.fromValue(value);
    } catch (e) {
      debugPrint("Unknown GeniusNodeState: $value");
      return GeniusNodeState.GENIUS_NODE_CREATING;
    }
  }
}

/// A typed GNUS amount as whole Minions (1 GNUS = 1e6), the unit the SDK
/// mints in. Null for anything that is not a positive amount with at most six
/// decimals, so a mint never silently rounds away part of the burn.
int? gnusToMinions(String amount) {
  final match = RegExp(r'^(\d*)(?:\.(\d{0,6}))?$').firstMatch(amount.trim());
  if (match == null) {
    return null;
  }
  final whole = match.group(1) ?? '';
  final fraction = match.group(2) ?? '';
  if (whole.isEmpty && fraction.isEmpty) {
    return null;
  }
  final minions = int.tryParse('0$whole${fraction.padRight(6, '0')}');
  if (minions == null || minions <= 0) {
    return null;
  }
  return minions;
}

/// [minions] (1 Minion = 1e-6 GNUS) as an exact GNUS string. Integer division
/// only -- a float divide would lose precision a wallet balance cannot.
String minionsToGnus(BigInt minions) {
  final million = BigInt.from(1000000);
  final whole = minions ~/ million;
  final remainder = (minions % million).toString().padLeft(6, '0');
  return '$whole.$remainder';
}
