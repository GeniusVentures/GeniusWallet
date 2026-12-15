// The pairing host and the shared controller: the two pieces that make a
// `geniuswallet://wc` deep link end in the same approve drawer a QR code
// reaches. The rule this file holds is that the link is a secret (it carries
// a symKey) and a proposal is never approved without a tap, no matter which
// entrance brought it in.
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genius_api/ffi/trust_wallet_api_ffi.dart';
import 'package:genius_api/genius_api.dart';
import 'package:genius_api/models/wallet.dart' as model;
import 'package:genius_api/types/wallet_type.dart';
import 'package:genius_wallet/components/overlay/more_sheet.dart';
import 'package:genius_wallet/dashboard/transactions/cubit/transactions_cubit.dart';
import 'package:genius_wallet/navigation/router.dart';
import 'package:genius_wallet/providers/network_provider.dart';
import 'package:genius_wallet/providers/network_tokens_provider.dart';
import 'package:genius_wallet/reown/wallet_connect_controller.dart';
import 'package:genius_wallet/reown/wallet_connect_host.dart';
import 'package:genius_wallet/reown/wallet_connect_link.dart';
import 'package:genius_wallet/theme/gw_colors.dart';
import 'package:genius_wallet/wallets/cubit/wallet_details_cubit.dart';
import 'package:provider/provider.dart';
import 'package:reown_walletkit/reown_walletkit.dart' hide Wallet;

const _address = '0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

const _wallet = model.Wallet(
  coinType: TWCoinType.TWCoinTypeEthereum,
  walletName: 'Wallet A',
  currencySymbol: 'ETH',
  walletType: WalletType.privateKey,
  balance: 0,
  address: _address,
);

/// Two distinct links, as a dApp hands out two pairings.
final _linkA = Uri.parse('geniuswallet://wc?uri=wc%3Aa%402%3FsymKey%3Daa');
final _wcUriA = Uri.parse('wc:a@2?symKey=aa');

final _session = SessionData(
  topic: 'session-topic',
  pairingTopic: 'pairing-topic',
  relay: Relay('irn'),
  expiry: 4102444800,
  acknowledged: true,
  controller: 'controller',
  namespaces: const {},
  self: ConnectionMetadata(
    publicKey: 'self',
    metadata: PairingMetadata.empty(),
  ),
  peer: const ConnectionMetadata(
    publicKey: 'peer',
    metadata: PairingMetadata(
      name: 'Test DApp',
      description: 'a dApp used by tests',
      url: 'https://dapp.example',
    ),
  ),
);

SessionProposalEvent _proposal({int id = 7}) => SessionProposalEvent(
  id,
  ProposalData(
    id: id,
    expiry: 4102444800,
    relays: [Relay('irn')],
    proposer: const ConnectionMetadata(
      publicKey: 'dapp-key',
      metadata: PairingMetadata(
        name: 'Test DApp',
        description: 'a dApp used by tests',
        url: 'https://dapp.example',
      ),
    ),
    requiredNamespaces: const {},
    optionalNamespaces: const {},
    pairingTopic: 'pairing-topic',
  ),
);

/// Records every call; the events are the package's real `Event` fields, so
/// a broadcast reaches the handlers the host subscribed.
class _FakeWalletKit implements ReownWalletKit {
  final List<Uri> pairedUris = [];
  final List<int> approvedIds = [];
  final List<Map<String, Namespace>> approvedNamespaces = [];
  final List<int> rejectedIds = [];
  final List<String> disconnectedTopics = [];
  bool failPair = false;
  Map<String, SessionData> activeSessions = const {};

  final Event<SessionProposalEvent> _sessionProposal = Event();
  final Event<SessionConnect> _sessionConnect = Event();
  final Event<SessionDelete> _sessionDelete = Event();
  final Event<SessionRequestEvent> _sessionRequest = Event();

  @override
  Event<SessionProposalEvent> get onSessionProposal => _sessionProposal;
  @override
  Event<SessionConnect> get onSessionConnect => _sessionConnect;
  @override
  Event<SessionDelete> get onSessionDelete => _sessionDelete;
  @override
  Event<SessionRequestEvent> get onSessionRequest => _sessionRequest;

  @override
  Map<String, SessionData> getActiveSessions() => activeSessions;

  @override
  Future<PairingInfo> pair({required Uri uri}) async {
    if (failPair) {
      // The uri (with its symKey) is in the message on purpose: if any code
      // logs the whole exception, the leak test below catches it.
      throw StateError('relay rejected the pairing for $uri');
    }
    pairedUris.add(uri);
    return PairingInfo(
      topic: 'pairing-topic',
      expiry: 4102444800,
      relay: Relay('irn'),
      active: true,
    );
  }

  @override
  Future<ApproveResponse> approveSession({
    required int id,
    required Map<String, Namespace> namespaces,
    Map<String, String>? sessionProperties,
    String? relayProtocol,
    ProposalRequestsResponses? proposalRequestsResponses,
  }) async {
    approvedIds.add(id);
    approvedNamespaces.add(namespaces);
    return ApproveResponse(topic: 'session-topic', session: _session);
  }

  @override
  Future<void> rejectSession({
    required int id,
    required ReownSignError reason,
  }) async {
    rejectedIds.add(id);
  }

  @override
  Future<void> disconnectSession({
    required String topic,
    required ReownSignError reason,
  }) async {
    disconnectedTopics.add(topic);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `implements` plus `noSuchMethod`: constructing a `GeniusApi` dlopens the
/// native framework and takes the test host with it.
class _FakeGeniusApi implements GeniusApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Harness {
  _Harness(this.walletKit, this.controller, this.cubit);

  final _FakeWalletKit walletKit;
  final WalletConnectController controller;
  final WalletDetailsCubit cubit;
}

/// Pumps the host under the app's real `navigatorKey` — the only context the
/// drawers and toasts are shown from.
Future<_Harness> _pumpHost(
  WidgetTester tester, {
  required _FakeWalletKit walletKit,
  model.Wallet? wallet,
  Future<void> Function()? init,
  WalletConnectController? controller,
}) async {
  controller ??= WalletConnectController(
    walletKit: walletKit,
    init: init ?? () async {},
  );
  WalletConnectController.instance = controller;
  final cubit = WalletDetailsCubit(
    initialState: WalletDetailsState(selectedWallet: wallet),
    geniusApi: _FakeGeniusApi(),
    networkTokensProvider: NetworkTokensProvider(),
  );

  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: navigatorKey,
      theme: ThemeData(extensions: [GWColors.dark()]),
      home: MultiProvider(
        providers: [
          Provider<GeniusApi>.value(value: _FakeGeniusApi()),
          ChangeNotifierProvider<NetworkProvider>.value(
            value: NetworkProvider(),
          ),
          BlocProvider<TransactionsCubit>.value(value: TransactionsCubit()),
        ],
        child: BlocProvider<WalletDetailsCubit>.value(
          value: cubit,
          child: const WalletConnectHost(child: SizedBox.shrink()),
        ),
      ),
    ),
  );
  // Let the controller's init complete and the host attach its listeners.
  await tester.pump();
  return _Harness(walletKit, controller, cubit);
}

void main() {
  setUp(() {
    resetPairingLinks();
    WalletConnectController.instance = null;
  });
  tearDown(() async {
    resetPairingLinks();
    WalletConnectController.instance = null;
  });

  test(
    'init throwing: ensureStarted is false and the next call retries',
    () async {
      var calls = 0;
      final controller = WalletConnectController(
        walletKit: _FakeWalletKit(),
        init: () async {
          calls++;
          if (calls == 1) {
            throw StateError('offline');
          }
        },
      );

      expect(await controller.ensureStarted(), isFalse);
      expect(controller.isStarted, isFalse);

      expect(await controller.ensureStarted(), isTrue);
      expect(calls, 2);
    },
  );

  test('a delete for another dApp keeps the tracked session', () async {
    final kit = _FakeWalletKit()..activeSessions = {'session-topic': _session};
    final controller = WalletConnectController(
      walletKit: kit,
      init: () async {},
    );
    await controller.ensureStarted();
    kit.onSessionConnect.broadcast(SessionConnect(_session));

    kit.onSessionDelete.broadcast(SessionDelete('another-dapps-topic'));

    expect(controller.session?.topic, 'session-topic');

    kit.onSessionDelete.broadcast(SessionDelete('session-topic'));

    expect(controller.session, isNull);
  });

  testWidgets('a link offered before any wallet is selected is not paired', (
    tester,
  ) async {
    final harness = await _pumpHost(tester, walletKit: _FakeWalletKit());

    offerPairingLink(_linkA);
    await tester.pump();

    expect(harness.walletKit.pairedUris, isEmpty);
    expect(pendingPairing.value, _wcUriA);
  });

  testWidgets('selecting a wallet pairs the pending link exactly once', (
    tester,
  ) async {
    final kit = _FakeWalletKit();
    final harness = await _pumpHost(tester, walletKit: kit);

    offerPairingLink(_linkA);
    await tester.pump();
    harness.cubit.injectMockWallet(_wallet);
    await tester.pump();
    await tester.pump();

    expect(kit.pairedUris, [_wcUriA]);
    expect(pendingPairing.value, isNull);
  });

  testWidgets('a proposal opens the approve drawer and approves nothing', (
    tester,
  ) async {
    final kit = _FakeWalletKit();
    await _pumpHost(tester, walletKit: kit, wallet: _wallet);

    kit.onSessionProposal.broadcast(_proposal());
    await tester.pumpAndSettle();

    expect(find.text('Test DApp'), findsOneWidget);
    expect(find.textContaining('Allow Test DApp to connect'), findsOneWidget);
    expect(kit.approvedIds, isEmpty);
    expect(kit.rejectedIds, isEmpty);

    await tester.tap(find.text('Deny'));
    await tester.pumpAndSettle();

    expect(kit.rejectedIds, [7]);
    expect(kit.approvedIds, isEmpty);
  });

  testWidgets('a host remounted onto a started controller hears proposals', (
    tester,
  ) async {
    final kit = _FakeWalletKit();
    final controller = WalletConnectController(
      walletKit: kit,
      init: () async {},
    );
    WalletConnectController.instance = controller;

    // First mount: the controller starts and the host subscribes.
    await _pumpHost(
      tester,
      walletKit: kit,
      wallet: _wallet,
      controller: controller,
    );
    // Leave the shell (/bridge, /network, ...): the host unmounts and its
    // kit subscriptions go with it.
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    // Come back: the same, already-started controller.
    await _pumpHost(
      tester,
      walletKit: kit,
      wallet: _wallet,
      controller: controller,
    );

    kit.onSessionProposal.broadcast(_proposal());
    await tester.pumpAndSettle();

    expect(find.text('Test DApp'), findsOneWidget);
  });

  testWidgets('an approved proposal names the selected wallet', (tester) async {
    final kit = _FakeWalletKit();
    await _pumpHost(tester, walletKit: kit, wallet: _wallet);

    kit.onSessionProposal.broadcast(_proposal());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Allow'));
    await tester.pumpAndSettle();

    expect(kit.approvedIds, [7]);
    final namespace = kit.approvedNamespaces.single['eip155']!;
    expect(namespace.accounts, contains('eip155:1:$_address'));
  });

  testWidgets(
    'a failed pairing toasts, leaks no symKey and takes the same link again',
    (tester) async {
      final logs = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        logs.add(message ?? '');
      };
      final kit = _FakeWalletKit()..failPair = true;
      try {
        await _pumpHost(tester, walletKit: kit, wallet: _wallet);

        offerPairingLink(_linkA);
        await tester.pumpAndSettle();

        expect(
          find.textContaining(
            "This WalletConnect link couldn't be used. Ask for a new one.",
          ),
          findsOneWidget,
        );
        expect(logs.any((line) => line.contains('symKey')), isFalse);

        // The failure forgot the link, so the very same one is accepted. The
        // host consumes the offer synchronously, so the pairing below is the
        // proof — not pendingPairing.
        offerPairingLink(_linkA);
        kit.failPair = false;
        await tester.pump();
        await tester.pump();
        expect(kit.pairedUris, [_wcUriA]);
      } finally {
        debugPrint = originalPrint;
      }
    },
  );

  testWidgets('the More sheet Disconnect row follows the session', (
    tester,
  ) async {
    final kit = _FakeWalletKit();
    final controller = WalletConnectController(
      walletKit: kit,
      init: () async {},
    );
    WalletConnectController.instance = controller;
    await controller.ensureStarted();

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        theme: ThemeData(extensions: [GWColors.dark()]),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => MoreSheet.show(context),
            child: const Text('open sheet'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();

    // No session: no Disconnect row.
    expect(find.text('Disconnect'), findsNothing);

    // A session arrives: the row appears, named after the dApp.
    kit.onSessionConnect.broadcast(SessionConnect(_session));
    await tester.pump();

    expect(find.text('Disconnect'), findsOneWidget);
    expect(find.text('Test DApp'), findsOneWidget);

    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();

    // The tap popped the sheet and disconnected the session.
    expect(find.byType(MoreSheetBody), findsNothing);
    expect(kit.disconnectedTopics, ['session-topic']);
  });

  testWidgets('a dApp-side delete removes the Disconnect row', (tester) async {
    final kit = _FakeWalletKit();
    final controller = WalletConnectController(
      walletKit: kit,
      init: () async {},
    );
    WalletConnectController.instance = controller;
    await controller.ensureStarted();

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        theme: ThemeData(extensions: [GWColors.dark()]),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => MoreSheet.show(context),
            child: const Text('open sheet'),
          ),
        ),
      ),
    );

    kit.onSessionConnect.broadcast(SessionConnect(_session));
    await tester.pump();

    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();
    expect(find.text('Disconnect'), findsOneWidget);

    kit.onSessionDelete.broadcast(SessionDelete('session-topic'));
    await tester.pump();

    expect(find.text('Disconnect'), findsNothing);
  });
}
