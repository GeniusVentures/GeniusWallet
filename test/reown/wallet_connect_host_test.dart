// The pairing host and the shared controller: the two pieces that make a
// `geniuswallet://wc` deep link end in the same approve drawer a QR code
// reaches. The rule this file holds is that the link is a secret (it carries
// a symKey) and a proposal is never approved without a tap, no matter which
// entrance brought it in — and that a wallet which cannot sign never gets one
// through.
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genius_api/ffi/trust_wallet_api_ffi.dart';
import 'package:genius_api/genius_api.dart';
import 'package:genius_api/models/network.dart';
import 'package:genius_api/models/wallet.dart' as model;
import 'package:genius_api/types/wallet_type.dart';
import 'package:genius_wallet/components/overlay/more_sheet.dart';
import 'package:genius_wallet/dashboard/transactions/cubit/transactions_cubit.dart';
import 'package:genius_wallet/gnus_bridge/gnus_rpc_handler.dart';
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

import '../gnus_bridge/gnus_fakes.dart';
import 'fake_wallet_kit.dart';

const _address = '0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

const _wallet = model.Wallet(
  coinType: TWCoinType.TWCoinTypeEthereum,
  walletName: 'Wallet A',
  currencySymbol: 'ETH',
  walletType: WalletType.privateKey,
  balance: 0,
  address: _address,
);

const _otherAddress = '0x9999999999999999999999999999999999999999';

const _eth = Network(
  name: 'Ethereum',
  symbol: 'ETH',
  nativeSymbol: 'eth',
  chainId: 1,
  rpcUrl: 'https://eth.invalid',
);

const _base = Network(
  name: 'Base',
  symbol: 'base',
  nativeSymbol: 'eth',
  chainId: 8453,
  rpcUrl: 'https://base.invalid',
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
  final Event<SessionExpire> _sessionExpire = Event();

  @override
  Event<SessionProposalEvent> get onSessionProposal => _sessionProposal;
  @override
  Event<SessionConnect> get onSessionConnect => _sessionConnect;
  @override
  Event<SessionDelete> get onSessionDelete => _sessionDelete;
  @override
  Event<SessionRequestEvent> get onSessionRequest => _sessionRequest;
  @override
  Event<SessionExpire> get onSessionExpire => _sessionExpire;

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

/// The gnus listeners are attached but never answer in these tests.
class _FakeGnusHandler implements GnusRpcHandler {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Fixed [NetworkProvider.networks], so the approved chains are the ones a
/// test names rather than whatever the asset catalogue holds.
class _SeededNetworks extends NetworkProvider {
  _SeededNetworks(this._networks);

  final List<Network> _networks;

  @override
  List<Network> get networks => _networks;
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
            value: _SeededNetworks(const [_eth, _base]),
          ),
          BlocProvider<TransactionsCubit>.value(value: TransactionsCubit()),
          RepositoryProvider<GnusRpcHandler>.value(value: _FakeGnusHandler()),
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

/// Pumps the host over a [GnusHarness]: a real handler behind the gnus
/// listeners and a cubit whose state a test pushes.
Future<FakeWalletKit> _pumpGnusHost(
  WidgetTester tester,
  GnusHarness h,
  FakeWalletKit kit, {
  bool devBuild = false,
}) async {
  final controller = WalletConnectController(walletKit: kit, init: () async {});
  WalletConnectController.instance = controller;
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: navigatorKey,
      theme: ThemeData(extensions: [GWColors.dark()]),
      home: MultiProvider(
        providers: [
          Provider<GeniusApi>.value(value: h.api),
          ChangeNotifierProvider<NetworkProvider>.value(
            value: _SeededNetworks(const [_eth, _base]),
          ),
          BlocProvider<TransactionsCubit>.value(value: TransactionsCubit()),
          RepositoryProvider<GnusRpcHandler>.value(value: h.build()),
        ],
        child: BlocProvider<WalletDetailsCubit>.value(
          value: h.walletDetails,
          child: WalletConnectHost(
            devBuild: devBuild,
            child: const SizedBox.shrink(),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return kit;
}

WalletDetailsState _state(model.Wallet? wallet) =>
    WalletDetailsState(selectedWallet: wallet, selectedNetwork: gnusTestAmoy);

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

  group('a wallet that cannot sign', () {
    final cannotSign = <String, model.Wallet?>{
      'none selected': null,
      'tracking': gnusTestWallet.copyWith(walletType: WalletType.tracking),
      'sgnus': gnusTestWallet.copyWith(walletType: WalletType.sgnus),
    };

    for (final entry in cannotSign.entries) {
      for (final gnus in [false, true]) {
        testWidgets(
          '${entry.key} refuses ${gnus ? 'a gnus' : 'an ordinary'} proposal',
          (tester) async {
            final h = (await tester.runAsync(GnusHarness.create))!;
            final kit = FakeWalletKit();
            await _pumpGnusHost(tester, h, kit);
            h.walletDetails.push(_state(entry.value));

            kit.proposal.broadcast(
              proposalEvent(
                methods: gnus
                    ? const ['gnus_getAccounts']
                    : const ['eth_sendTransaction'],
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));

            expect(kit.approvals, isEmpty);
            expect(
              kit.rejections.single.reason.code,
              Errors.getSdkError(Errors.UNSUPPORTED_ACCOUNTS).code,
            );
            expect(find.text('Allow'), findsNothing);
            expect(find.textContaining('cannot sign'), findsOneWidget);
            await tester.pumpAndSettle(const Duration(seconds: 10));
            await tester.runAsync(h.dispose);
          },
        );
      }
    }

    testWidgets('switching to a wallet that can sign is read at the next '
        'proposal', (tester) async {
      final h = (await tester.runAsync(GnusHarness.create))!;
      final kit = FakeWalletKit();
      await _pumpGnusHost(tester, h, kit);
      h.walletDetails.push(
        _state(gnusTestWallet.copyWith(walletType: WalletType.tracking)),
      );

      kit.proposal.broadcast(proposalEvent(id: 1));
      await tester.pumpAndSettle(const Duration(seconds: 10));
      expect(kit.rejections, hasLength(1));

      h.walletDetails.push(
        _state(gnusTestWallet.copyWith(address: _otherAddress)),
      );
      kit.proposal.broadcast(proposalEvent(id: 2));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle();

      final eip155 = kit.approvals.single.namespaces['eip155']!;
      expect(kit.approvals.single.id, 2);
      expect(eip155.accounts, everyElement(endsWith(_otherAddress)));
      await tester.runAsync(h.dispose);
    });

    testWidgets('a wallet switched to one that cannot sign while the drawer is '
        'open is not approved', (tester) async {
      final h = (await tester.runAsync(GnusHarness.create))!;
      final kit = FakeWalletKit();
      await _pumpGnusHost(tester, h, kit);

      kit.proposal.broadcast(proposalEvent());
      await tester.pumpAndSettle();
      h.walletDetails.push(
        _state(gnusTestWallet.copyWith(walletType: WalletType.tracking)),
      );
      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle(const Duration(seconds: 10));

      expect(kit.approvals, isEmpty);
      expect(kit.rejections, hasLength(1));
      await tester.runAsync(h.dispose);
    });
  });

  group('sessions follow the selected wallet and network', () {
    const base = Network(
      name: 'Base',
      symbol: 'base',
      nativeSymbol: 'eth',
      chainId: 8453,
      rpcUrl: 'https://base.invalid',
    );
    final oldAddress = gnusTestWallet.address;

    Future<void> push(
      WidgetTester tester,
      GnusHarness h,
      model.Wallet? wallet, {
      Network network = gnusTestAmoy,
    }) async {
      h.walletDetails.push(
        WalletDetailsState(selectedWallet: wallet, selectedNetwork: network),
      );
      // A pump, not pumpEventQueue: in fake async the queue drainer waits on
      // a zero-delay timer that only a pump can fire.
      await tester.pump();
    }

    FakeWalletKit seededKit() => FakeWalletKit()
      ..activeSessions['t1'] = sessionData(
        topic: 't1',
        chains: const ['eip155:1', 'eip155:80002'],
        methods: const ['eth_sendTransaction', 'gnus_getAccounts'],
        events: const ['chainChanged', 'accountsChanged'],
        address: oldAddress,
      )
      ..activeSessions['t2'] = sessionData(
        topic: 't2',
        chains: const ['eip155:8453'],
        methods: const ['eth_sendTransaction'],
        events: const ['chainChanged', 'accountsChanged'],
        address: oldAddress,
      );

    testWidgets('a switch updates the gnus session on its own chains, and '
        'tells an ordinary dApp only that it has no account', (tester) async {
      final h = (await tester.runAsync(GnusHarness.create))!;
      final kit = await _pumpGnusHost(tester, h, seededKit());
      final other = gnusTestWallet.copyWith(address: _otherAddress);

      await push(tester, h, other);

      expect(kit.updates.map((u) => u.topic), ['t1']);
      final first = kit.updates.single.namespaces['eip155']!;
      expect(first.accounts, [
        'eip155:1:$_otherAddress',
        'eip155:80002:$_otherAddress',
      ]);
      expect(first.methods, ['eth_sendTransaction', 'gnus_getAccounts']);
      expect(first.events, ['chainChanged', 'accountsChanged']);
      expect(
        [for (final e in kit.emits) (e.topic, e.chainId, e.event.name)],
        [
          ('t1', 'eip155:1', 'accountsChanged'),
          ('t2', 'eip155:8453', 'accountsChanged'),
        ],
      );
      expect(kit.emits.map((e) => e.event.data), [
        [_otherAddress],
        <String>[],
      ]);
      await tester.runAsync(h.dispose);
    });

    testWidgets('switching back to the wallet an ordinary dApp was given names '
        'it again', (tester) async {
      final h = (await tester.runAsync(GnusHarness.create))!;
      final kit = await _pumpGnusHost(tester, h, seededKit());

      await push(tester, h, gnusTestWallet.copyWith(address: _otherAddress));
      await push(tester, h, gnusTestWallet);

      expect(kit.updates.map((u) => u.topic), ['t1', 't1']);
      expect(
        [
          for (final e in kit.emits)
            if (e.topic == 't2') e.event.data,
        ],
        [
          <String>[],
          [oldAddress],
        ],
      );
      await tester.runAsync(h.dispose);
    });

    testWidgets('a switch to a wallet that cannot sign leaves the account and '
        'sends none', (tester) async {
      final h = (await tester.runAsync(GnusHarness.create))!;
      final kit = await _pumpGnusHost(tester, h, seededKit());

      await push(
        tester,
        h,
        gnusTestWallet.copyWith(walletType: WalletType.tracking),
      );

      expect(kit.updates, isEmpty);
      expect(kit.emits.map((e) => e.event.data), [<String>[], <String>[]]);
      expect(kit.emits.map((e) => e.event.name).toSet(), {'accountsChanged'});
      await tester.runAsync(h.dispose);
    });

    testWidgets(
      'a network switch tells only the session that approved the chain',
      (tester) async {
        final h = (await tester.runAsync(GnusHarness.create))!;
        final kit = await _pumpGnusHost(tester, h, seededKit());

        await push(tester, h, gnusTestWallet, network: base);

        expect(
          [for (final e in kit.emits) (e.topic, e.chainId, e.event.name)],
          [('t2', 'eip155:8453', 'chainChanged')],
        );
        expect(kit.emits.single.event.data, 8453);
        expect(kit.updates, isEmpty);
        await tester.runAsync(h.dispose);
      },
    );

    testWidgets('a change to neither account nor chain sends nothing', (
      tester,
    ) async {
      final h = (await tester.runAsync(GnusHarness.create))!;
      final kit = await _pumpGnusHost(tester, h, seededKit());

      h.walletDetails.push(
        const WalletDetailsState(
          selectedWallet: gnusTestWallet,
          selectedNetwork: gnusTestAmoy,
          selectedWalletBalance: '5',
        ),
      );
      await tester.pump();

      expect(kit.updates, isEmpty);
      expect(kit.emits, isEmpty);
      await tester.runAsync(h.dispose);
    });

    testWidgets('one session that cannot be updated does not stop the other', (
      tester,
    ) async {
      final h = (await tester.runAsync(GnusHarness.create))!;
      final kit = seededKit()..failUpdateTopics.add('t1');
      await _pumpGnusHost(tester, h, kit);

      await push(tester, h, gnusTestWallet.copyWith(address: _otherAddress));

      expect(kit.updates, isEmpty);
      expect(kit.emits.map((e) => e.topic), ['t2']);
      await tester.runAsync(h.dispose);
    });

    testWidgets('two quick switches reach the page in order', (tester) async {
      final h = (await tester.runAsync(GnusHarness.create))!;
      final kit = await _pumpGnusHost(tester, h, seededKit());

      h.walletDetails.push(
        WalletDetailsState(
          selectedWallet: gnusTestWallet.copyWith(address: _otherAddress),
          selectedNetwork: gnusTestAmoy,
        ),
      );
      await push(tester, h, gnusTestWallet);

      final addresses = [
        for (final e in kit.emits)
          if (e.topic == 't1') (e.event.data as List).single,
      ];
      expect(addresses, [_otherAddress, oldAddress]);
      await tester.runAsync(h.dispose);
    });
  });
}
