// The navbar's Connect field reports the WalletKit session the shared
// controller owns — including its disappearance, whether the wallet or the
// dApp ended it. A stale "Connected" label invites a tap that can only fail.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genius_wallet/reown/reown_connect_button.dart';
import 'package:genius_wallet/reown/wallet_connect_controller.dart';
import 'package:genius_wallet/theme/gw_colors.dart';
import 'package:reown_walletkit/reown_walletkit.dart';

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

class _FakeWalletKit implements ReownWalletKit {
  final List<String> disconnectedTopics = [];
  final Event<SessionConnect> _sessionConnect = Event();
  final Event<SessionDelete> _sessionDelete = Event();

  @override
  Event<SessionConnect> get onSessionConnect => _sessionConnect;
  @override
  Event<SessionDelete> get onSessionDelete => _sessionDelete;

  @override
  Map<String, SessionData> getActiveSessions() => {_session.topic: _session};

  @override
  Future<void> disconnectSession({
    required String topic,
    required ReownSignError reason,
  }) async {
    disconnectedTopics.add(topic);
    _sessionDelete.broadcast(SessionDelete(topic));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<WalletConnectController> _pumpButton(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1200, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final controller = WalletConnectController(
    walletKit: _FakeWalletKit(),
    init: () async {},
  );
  WalletConnectController.instance = controller;
  await controller.ensureStarted();

  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(extensions: [GWColors.dark()]),
      home: const Scaffold(body: ReownConnectButton()),
    ),
  );
  return controller;
}

void main() {
  setUp(() {
    WalletConnectController.instance = null;
  });
  tearDown(() {
    WalletConnectController.instance = null;
  });

  testWidgets('the label follows the wallet disconnecting', (tester) async {
    await _pumpButton(tester);

    expect(find.text('Disconnect'), findsOneWidget);

    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();

    expect(find.text('Connect'), findsOneWidget);
  });

  testWidgets('the label follows a dApp-side delete', (tester) async {
    final controller = await _pumpButton(tester);
    final kit = controller.walletKit;

    kit.onSessionDelete.broadcast(SessionDelete(_session.topic));
    await tester.pumpAndSettle();

    expect(find.text('Connect'), findsOneWidget);
  });
}
