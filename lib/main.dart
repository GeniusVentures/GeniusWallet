import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:device_preview/device_preview.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:genius_api/genius_api.dart';
import 'package:genius_wallet/account/node_switch_toasts.dart';
import 'package:genius_wallet/banxa/banxa_api_services.dart';
import 'package:genius_wallet/banxa/banxa_components/buy_order_toasts.dart';
import 'package:genius_wallet/banxa/banxa_helpers/deep_link_service.dart';
import 'package:genius_wallet/banxa/banxa_order/banxa_order_cubit.dart';
import 'package:genius_wallet/banxa/banxa_order/buy_gnus_cubit.dart';
import 'package:genius_wallet/bloc/app_bloc.dart';
import 'package:genius_wallet/child_wallets/child_operation_status.dart';
import 'package:genius_wallet/child_wallets/child_operations_cubit.dart';
import 'package:genius_wallet/components/buttons/gw_button.dart';
import 'package:genius_wallet/components/gw_icon.dart';
import 'package:genius_wallet/components/overlay/global_swap_fab_host.dart';
import 'package:genius_wallet/components/toast/secure_storage_failure_toasts.dart';
import 'package:genius_wallet/dashboard/bridge/bridge_gate_cubit.dart';
import 'package:genius_wallet/dashboard/transactions/cubit/sgnus_transactions_cubit.dart';
import 'package:genius_wallet/dashboard/transactions/cubit/transactions_cubit.dart';
import 'package:genius_wallet/dev/dev_tools_host.dart';
import 'package:genius_wallet/gnus_bridge/gnus_connection_store.dart';
import 'package:genius_wallet/gnus_bridge/gnus_job_store.dart';
import 'package:genius_wallet/gnus_bridge/gnus_rpc_handler.dart';
import 'package:genius_wallet/gnus_consent/gnus_prompts.dart';
import 'package:genius_wallet/hive/init.dart';
import 'package:genius_wallet/navigation/router.dart';
import 'package:genius_wallet/network/connectivity_fallback.dart';
import 'package:genius_wallet/providers/network_provider.dart';
import 'package:genius_wallet/providers/network_tokens_provider.dart';
import 'package:genius_wallet/services/coins_service.dart';
import 'package:genius_wallet/settings/developer_mode.dart';
import 'package:genius_wallet/test/dev_overrides.dart';
import 'package:genius_wallet/theme/genius_wallet_consts.dart';
import 'package:genius_wallet/theme/genius_wallet_typography.dart';
import 'package:genius_wallet/theme/gw_appearance.dart';
import 'package:genius_wallet/theme/gw_colors.dart';
import 'package:genius_wallet/theme/gw_context_extension.dart';
import 'package:genius_wallet/theme/theme.dart';
import 'package:genius_wallet/utils/secret_clipboard.dart';
import 'package:genius_wallet/wallets/cubit/wallet_details_cubit.dart';
import 'package:genius_wallet/web/web_utils.dart';
import 'package:genius_wallet/web/windows_webview_shutdown.dart';
import 'package:genius_wallet/window_closer.dart';
import 'package:go_router/go_router.dart';
import 'package:local_secure_storage/local_secure_storage.dart';
import 'package:provider/provider.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:window_manager/window_manager.dart';

// ignore: unused_element
Future<void> _attachSdkLogsToHint(Hint hint) async {
  final dataDir = await appDataDirectory();
  final logFiles = [
    File('${dataDir.path}${Platform.pathSeparator}sgnslog.log'),
    File('${dataDir.path}${Platform.pathSeparator}sgnslog2.log'),
  ];

  final attachedFileNames = hint.attachments.map((a) => a.filename).toSet();

  for (final file in logFiles) {
    if (!await file.exists()) {
      continue;
    }

    final fileName = file.uri.pathSegments.isNotEmpty
        ? file.uri.pathSegments.last
        : 'sdk-log.txt';
    if (attachedFileNames.contains(fileName)) {
      continue;
    }

    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) {
      continue;
    }

    hint.attachments.add(
      SentryAttachment.fromUint8List(
        bytes,
        fileName,
        contentType: 'text/plain',
      ),
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await probeLinuxInAppWeb();

  // Read on Windows and Linux only. The default, ./.sentry-native, is the
  // install folder there, which a read-only install under /opt cannot write.
  String? sentryDatabase;
  if (Platform.isWindows || Platform.isLinux) {
    try {
      sentryDatabase =
          '${(await appDataDirectory()).path}${Platform.pathSeparator}.sentry-native';
    } catch (e) {
      debugPrint('Sentry keeps its default database folder: $e');
    }
  }

  await SentryFlutter.init(
    (options) {
      options.dsn =
          'https://5a5e942557e461b7f464127e987cab08@o4511215700017152.ingest.us.sentry.io/4511215701458944';
      options.nativeDatabasePath = sentryDatabase;
      options.tracesSampleRate = 1.0;
      options.sendDefaultPii = true;
      options.beforeSend = (event, hint) async {
        final isErrorOrFatal =
            event.throwable != null ||
            event.level == SentryLevel.error ||
            event.level == SentryLevel.fatal;
        final isManualLogSubmission =
            event.message?.formatted == 'Manual SDK log submission';

        if (!isErrorOrFatal || isManualLogSubmission) {
          return event;
        }

        // Disabled until attachment support is verified on all platforms.
        // try {
        //   await _attachSdkLogsToHint(hint);
        // } catch (_) {}

        return event;
      };
    },
    appRunner: () async {
      await assumeOnlineWithoutNetworkManager();

      try {
        await initHive();
      } on FileSystemException catch (e) {
        if (!isHiveLockHeld(e)) {
          rethrow;
        }
        debugPrint('Hive lock held by another instance: $e');
        runApp(
          const StartupBlockedApp(
            title: 'Genius Wallet is already running',
            message:
                'The other copy may still be closing. Switch to its window, '
                'or try again in a moment if no window is open.',
          ),
        );
        return;
      }

      final secureStorage = await LocalWalletStorage.create();
      final storageBlocked = await initSecureStorage(
        secureStorage,
        isLinux: Platform.isLinux,
      );
      if (storageBlocked != null) {
        runApp(storageBlocked);
        return;
      }
      final geniusApi = GeniusApi(
        secureStorage: secureStorage,
        setNodeRunning: _nodeRunningReporter(Platform.operatingSystem),
      );

      final networkProvider = NetworkProvider();
      await networkProvider.loadNetworks();

      final networkTokensProvider = NetworkTokensProvider();
      await networkTokensProvider.loadTokensForNetworks(
        networkProvider.networks,
      );

      // REMOVED (Phase 13, walk-driven): `await fetchAllCoinGeckoCoins()` used
      // to sit here, blocking `runApp()` on a NETWORK call — up to the full 3s
      // `requestTimeout` on a cold or expired cache, with nothing on screen but
      // the empty window. That was the "black screen before the logo appears".
      //
      // Safe to drop rather than defer: the function is self-caching and every
      // real consumer already awaits it itself (dashboard_markets_util.dart:71
      // and :87, coins_screen.dart:87, coin_gecko_api.dart:247), so this call
      // only ever pre-warmed. The splash's closing run now warms the same cache
      // (13-03), which makes the prefetch redundant. Firing it unawaited here
      // would instead race the splash into a duplicate fetch — bad while
      // CoinGecko is rate-limiting.

      await geniusApi.loadStoredWallets();

      GWAppearance.instance.load();
      DeveloperMode.instance.load();

      if ((await geniusApi.getWallets().first).isEmpty) {
        byPassSGNUSConnecton(geniusApi);
        byPassWalletCreation(geniusApi);
        addFakeSGNUSTransactions(geniusApi.getSGNUSTransactionsController());
      }

      await initWindowClose(geniusApi, Platform.operatingSystem);

      runApp(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => networkProvider),
            ChangeNotifierProvider(create: (_) => networkTokensProvider),
            Provider(create: (_) => geniusApi),
          ],
          child: AppLifecycleHandler(
            geniusApi: geniusApi,
            child: MyApp(geniusApi: geniusApi),
          ),
        ),
      );
      DeepLinkService().startListening(navigatorKey);
    },
  );
}

/// Opens the wallet store, or returns the screen to show instead when it
/// cannot be used; on Linux that is usually no keyring or Secret Service.
Future<StartupBlockedApp?> initSecureStorage(
  LocalWalletStorage storage, {
  required bool isLinux,
}) async {
  try {
    await storage.init();
    return null;
  } catch (e) {
    debugPrint('Secure storage unavailable at startup: $e');
    return StartupBlockedApp(
      title: 'Secure storage is unavailable',
      message: isLinux
          ? 'Genius Wallet keeps your keys in the system keyring. Start a '
                'keyring or Secret Service (for example gnome-keyring or '
                'KWallet), unlock it, then open the wallet again.'
          : "Genius Wallet couldn't open this device's secure storage, "
                'where it keeps your keys. Close the wallet and open it again.',
    );
  }
}

/// Shown instead of the app when it cannot start, such as another instance
/// holding the storage lock; without it the window stays blank.
class StartupBlockedApp extends StatelessWidget {
  const StartupBlockedApp({
    super.key,
    required this.title,
    required this.message,
  });

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Genius Wallet',
      theme: getThemeData(),
      home: _StartupBlockedScreen(title: title, message: message),
    );
  }
}

class _StartupBlockedScreen extends StatelessWidget {
  const _StartupBlockedScreen({required this.title, required this.message});

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.gw.surfaceBase,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(GeniusWalletConsts.space12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                textAlign: TextAlign.center,
                style: GeniusWalletTypography.titleLg.copyWith(
                  color: context.gw.textPrimary,
                ),
              ),
              const SizedBox(height: GeniusWalletConsts.space8),
              Text(
                message,
                textAlign: TextAlign.center,
                style: GeniusWalletTypography.bodyMd.copyWith(
                  color: context.gw.textSecondary,
                ),
              ),
              const SizedBox(height: GeniusWalletConsts.space12),
              GWButton(label: 'Quit', onPressed: () => exit(0)),
            ],
          ),
        ),
      ),
    );
  }
}

/// macOS only: its runner refuses a second quit while the node runs, so Dart
/// reports the node over this channel before the native start and after the
/// shutdown.
const nodeRunningChannel = MethodChannel('ai.gnus.genius_wallet/node');

Future<void> Function(bool running)? _nodeRunningReporter(String platform) {
  if (platform != 'macos') {
    return null;
  }
  return (running) =>
      nodeRunningChannel.invokeMethod<void>('setNodeRunning', running);
}

Future<void> initWindowClose(GeniusApi api, String platform) async {
  if (platform != 'windows' && platform != 'macos' && platform != 'linux') {
    return;
  }
  await windowManager.ensureInitialized();
  final setNodeRunning = _nodeRunningReporter(platform);
  final closer = WindowCloser(
    beginClose: api.appClosing,
    hide: platform == 'linux' ? null : windowManager.hide,
    disposeWebViews: platform == 'windows'
        ? WindowsWebViewShutdown.instance.disposeAll
        : null,
    waitForJob: api.waitForJobCall,
    jobCallTimeout: GeniusApi.jobCallTimeout,
    shutdownSdk: api.shutdownSDK,
    nodeStopped: setNodeRunning == null ? null : () => setNodeRunning(false),
    end: () async {
      if (platform == 'linux') {
        // Destroying the GTK view while the engine runs aborts GL teardown.
        final response = await WidgetsBinding.instance.exitApplication(
          AppExitType.required,
        );
        if (response == AppExitResponse.cancel) {
          throw StateError('Required exit cancelled');
        }
      } else {
        await windowManager.destroy();
      }
    },
  );
  final listener = MyWindowListener(
    closer,
    hasStartedNativeSdk: () => api.hasStartedNativeSdk,
  );
  windowManager.addListener(listener);
  if (platform == 'macos') {
    WidgetsBinding.instance.addObserver(listener);
  }
  await windowManager.setPreventClose(true);
}

class MyWindowListener extends WindowListener with WidgetsBindingObserver {
  MyWindowListener(this._closer, {this.hasStartedNativeSdk});

  final WindowCloser _closer;
  final bool Function()? hasStartedNativeSdk;

  @override
  Future<void> onWindowClose() => _closer.close();

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    if (_closer.shutdownDone || hasStartedNativeSdk?.call() == false) {
      return AppExitResponse.exit;
    }
    // Until Dart cancels, macOS can accept a second quit without asking Dart again.
    _closer.close().ignore();
    return AppExitResponse.cancel;
  }
}

class AppLifecycleHandler extends StatefulWidget {
  final Widget child;
  final GeniusApi geniusApi;

  const AppLifecycleHandler({
    super.key,
    required this.child,
    required this.geniusApi,
  });

  @override
  State<AppLifecycleHandler> createState() => _AppLifecycleHandlerState();
}

class _AppLifecycleHandlerState extends State<AppLifecycleHandler>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      final result = widget.geniusApi.shutdownSDK(); // Handle app exit
      debugPrint("GeniusApi shutdown on detach: $result");
    }
    if (state == AppLifecycleState.resumed) {
      // A copied recovery phrase whose clear-timer fired while we were in the
      // background: on Android 10+ an app without focus cannot touch the
      // clipboard at all, so this resume is the first moment the clear can
      // actually happen. No-op when nothing is pending.
      unawaited(clearDueSecretFromClipboard());
    }
  }

  @override
  Widget build(BuildContext context) {
    return widget.child; // Pass the wrapped widget tree
  }
}

class MyApp extends StatelessWidget {
  final GeniusApi geniusApi;
  const MyApp({super.key, required this.geniusApi});

  // This widget is the root of your application.
  @override
  Widget build(BuildContext context) {
    // RECOVERY-SCREEN ROBUSTNESS: ErrorWidget.builder is global and may
    // replace a widget ABOVE MaterialApp/Theme, so no Theme ancestor is
    // guaranteed here. Most of this screen reads through context.gw, whose
    // fail-soft fallback (Theme-extension-or-dark) tolerates a missing
    // ancestor; the one const icon color below instead reads
    // GWColors.fixedStatusError, a static const this screen's own const
    // requirement forces (23-04: the legacy GeniusWalletColors.statusError
    // this replaced is now private to lib/theme/). GWButton below performs
    // its own internal, pre-existing, fail-soft Theme-extension-or-dark-
    // fallback read; that is unchanged by this plan and does not affect
    // this screen's own color access.
    ErrorWidget.builder = (FlutterErrorDetails details) {
      return Material(
        color: context.gw.surfaceBase,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(GeniusWalletConsts.space12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const GWIcon.material(
                  Icons.error_outline,
                  color: GWColors.fixedStatusError,
                  size: 64,
                ),
                const SizedBox(height: GeniusWalletConsts.space8),
                Text(
                  'Something went wrong',
                  style: GeniusWalletTypography.titleLg.copyWith(
                    color: context.gw.textPrimary,
                  ),
                ),
                const SizedBox(height: GeniusWalletConsts.space12),
                GWButton(
                  label: 'Go to Dashboard',
                  variant: GWButtonVariant.primary,
                  onPressed: () {
                    if (navigatorKey.currentContext != null) {
                      GoRouter.of(
                        navigatorKey.currentContext!,
                      ).go('/dashboard');
                    }
                  },
                ),
              ],
            ),
          ),
        ),
      );
    };

    FlutterError.onError = (FlutterErrorDetails details) {
      // DEBUG ONLY — make every error report its own widget path.
      //
      // `presentError` prints the full block (including "The relevant
      // error-causing widget was: … file:line") only for the FIRST error of a
      // run, collapsing every later one to "Another exception was thrown".
      // In practice the dashboard chart's overflow fires at boot and
      // permanently consumes that one detailed report, so every subsequent
      // overflow is anonymous — which is exactly what stalled three of them
      // during the 08-07 walk. Resetting the counter first makes each error
      // print in full.
      //
      // Costs a noisier debug console and nothing in release: `kDebugMode` is
      // a const, so this is tree-shaken out of profile/release builds.
      if (kDebugMode) {
        FlutterError.resetErrorCount();
      }
      FlutterError.presentError(details);
      debugPrint('FlutterError caught: ${details.exception}');
    };

    return MultiRepositoryProvider(
      providers: [
        RepositoryProvider.value(value: geniusApi),
        RepositoryProvider<BanxaApiService>(create: (_) => BanxaApiService()),
      ],
      child: MultiBlocProvider(
        providers: [
          BlocProvider<TransactionsCubit>(
            create: (_) => TransactionsCubit(), // Or with initial state
          ),
          BlocProvider<SgnusTransactionsCubit>(
            create: (context) => SgnusTransactionsCubit(
              context.read<GeniusApi>().getSGNUSTransactionsController().stream,
            ),
          ),
          BlocProvider(
            create: (_) => WalletDetailsCubit(
              geniusApi: context.read<GeniusApi>(),
              networkTokensProvider: context.read<NetworkTokensProvider>(),
            ),
          ),
          // Declared AFTER WalletDetailsCubit: it reads the selected wallet to
          // derive the Banxa customer key, the same way AppBloc below does.
          BlocProvider<OrdersCubit>(
            create: (context) => OrdersCubit(
              walletDetailsCubit: context.read<WalletDetailsCubit>(),
              api: context.read<BanxaApiService>(),
              hasBuyHistory: readBanxaDisclaimerAccepted,
            ),
          ),
          BlocProvider(
            create: (context) => AppBloc(
              api: geniusApi,
              transactionsCubit: context.read<TransactionsCubit>(),
              walletDetailsCubit: context.read<WalletDetailsCubit>(),
              networkProvider: Provider.of<NetworkProvider>(
                context,
                listen: false,
              ),
            ),
          ),
          // The one app-level child-operations registry -- provided above
          // the router so both the /child-wallets screen and the switcher's
          // own rows can read the same instance.
          BlocProvider<ChildOperationsCubit>(
            create: (context) => ChildOperationsCubit(
              api: geniusApi,
              readAppState: () => context.read<AppBloc>().state,
              appStates: context.read<AppBloc>().stream,
              onResolved: context.read<WalletDetailsCubit>().getCoins,
            ),
          ),
          BlocProvider<BridgeGateCubit>(
            create: (context) => BridgeGateCubit(
              readAppState: () => context.read<AppBloc>().state,
              appStates: context.read<AppBloc>().stream,
              walletDetails: context.read<WalletDetailsCubit>(),
              childOperations: context.read<ChildOperationsCubit>(),
            ),
          ),
          RepositoryProvider<GnusConnectionStore>(
            create: (context) => GnusConnectionStore.app(),
          ),
          // Read by the shell-level WalletConnectHost, which answers gnus_*
          // session requests through it.
          RepositoryProvider<GnusRpcHandler>(
            create: (context) => GnusRpcHandler(
              geniusApi: context.read<GeniusApi>(),
              readAppState: () => context.read<AppBloc>().state,
              appStates: context.read<AppBloc>().stream,
              walletDetails: context.read<WalletDetailsCubit>(),
              coinService: CoinService(),
              resolveGate: context.read<BridgeGateCubit>().resolveNow,
              store: GnusJobStore.app(),
              connections: context.read<GnusConnectionStore>(),
              connect: showGnusConnectPrompt,
              confirm: showGnusSpendConfirm,
              readRegistrations: context
                  .read<ChildOperationsCubit>()
                  .ownRegistrations,
              registrationChanges: context.read<ChildOperationsCubit>().stream,
            ),
            dispose: (handler) => handler.dispose(),
          ),
        ],
        child: ValueListenableBuilder<GWAppearanceMode>(
          valueListenable: GWAppearance.instance,
          builder: (context, mode, _) {
            return MaterialApp.router(
              debugShowCheckedModeBanner: false,
              locale: DevicePreview.locale(context),
              builder: (context, child) => DevicePreview.appBuilder(
                context,
                // Dev host OUTSIDE the swap host so a debug tool is never
                // occluded by a product affordance, and INSIDE
                // DevicePreview.appBuilder so it stays within the simulated
                // device frame like the FAB does. Defaults `enabled` to
                // kDebugMode && kShowDevTools - see DevToolsBubbleHost's doc.
                DevToolsBubbleHost(
                  router: geniusWalletRouter,
                  child: SecureStorageFailureToasts(
                    failed: geniusApi.secureStorageFailed,
                    navigatorKey: navigatorKey,
                    child: ChildOperationToasts(
                      navigatorKey: navigatorKey,
                      child: NodeSwitchToasts(
                        navigatorKey: navigatorKey,
                        child: BuyOrderToasts(
                          navigatorKey: navigatorKey,
                          child: GlobalSwapFabHost(
                            router: geniusWalletRouter,
                            child: child ?? const SizedBox.shrink(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              title: 'Genius Wallet',
              theme: getThemeData(),
              routerConfig: geniusWalletRouter,
            );
          },
        ),
      ),
    );
  }
}
