import 'dart:async';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:genius_api/genius_api.dart';
import 'package:genius_api/types/wallet_type.dart';
import 'package:genius_wallet/components/toast/toast_manager.dart';
import 'package:genius_wallet/dashboard/transactions/cubit/transactions_cubit.dart';
import 'package:genius_wallet/dev/dev_flags.dart' show kShowDevTools;
import 'package:genius_wallet/gnus_bridge/gnus_rpc_handler.dart';
import 'package:genius_wallet/navigation/router.dart';
import 'package:genius_wallet/providers/network_provider.dart';
import 'package:genius_wallet/reown/approve_dapp_connection_drawer.dart';
import 'package:genius_wallet/reown/gnus_wallet_connect.dart';
import 'package:genius_wallet/reown/handle_dapp_requests.dart';
import 'package:genius_wallet/reown/utilities.dart';
import 'package:genius_wallet/reown/wallet_connect_controller.dart';
import 'package:genius_wallet/reown/wallet_connect_link.dart';
import 'package:genius_wallet/wallets/cubit/wallet_details_cubit.dart';
import 'package:provider/provider.dart';
import 'package:reown_walletkit/reown_walletkit.dart' hide Wallet;

/// Sits over the shell in both layouts so the dApp listeners live in exactly
/// one place and a pairing deep link is answered wherever it arrived.
class WalletConnectHost extends StatefulWidget {
  const WalletConnectHost({
    super.key,
    required this.child,
    this.devBuild = kDebugMode && kShowDevTools,
  });

  final Widget child;

  /// Whether a loopback page may be trusted without Verify.
  final bool devBuild;

  @override
  State<WalletConnectHost> createState() => _WalletConnectHostState();
}

class _WalletConnectHostState extends State<WalletConnectHost> {
  late final WalletConnectController _controller;
  late final GeniusApi _geniusApi;
  late final WalletDetailsCubit _walletDetailsCubit;
  late final TransactionsCubit _transactionsCubit;
  late final GnusRpcHandler _gnusHandler;
  late final StreamSubscription<WalletDetailsState> _walletSub;

  bool _listenersAttached = false;
  void Function()? _sessionRequestDisposer;
  void Function()? _gnusRequestDisposer;
  late final void Function(SessionProposalEvent?) _sessionProposalHandler;

  ({String? address, WalletType? type, int? chainId}) _watched = (
    address: null,
    type: null,
    chainId: null,
  );
  Future<void> _synced = Future<void>.value();

  @override
  void initState() {
    super.initState();
    _controller = WalletConnectController.instance;
    _geniusApi = context.read<GeniusApi>();
    _walletDetailsCubit = context.read<WalletDetailsCubit>();
    _transactionsCubit = context.read<TransactionsCubit>();
    _gnusHandler = context.read<GnusRpcHandler>();
    _sessionProposalHandler = _onSessionProposal;

    _watched = _watch(_walletDetailsCubit.state);
    _walletSub = _walletDetailsCubit.stream.listen((state) {
      _maybePairPendingLink();
      _onWalletDetails(state);
    });
    _controller.addListener(_onControllerChanged);
    pendingPairing.addListener(_maybePairPendingLink);

    // Starts the wallet kit (and restores any active session); a failure is
    // only logged here and retried by the next pair or connect press.
    unawaited(_controller.ensureStarted());
    // A remount lands on an already-started controller, which returns from
    // ensureStarted without notifying — attach here too, not only from the
    // change notification.
    _onControllerChanged();
    _maybePairPendingLink();
  }

  @override
  void dispose() {
    pendingPairing.removeListener(_maybePairPendingLink);
    _controller.removeListener(_onControllerChanged);
    unawaited(_walletSub.cancel());
    if (_listenersAttached) {
      _controller.walletKit.onSessionProposal.unsubscribe(
        _sessionProposalHandler,
      );
      _sessionRequestDisposer?.call();
      _gnusRequestDisposer?.call();
      _listenersAttached = false;
    }
    super.dispose();
  }

  void _onControllerChanged() {
    if (_controller.isStarted && !_listenersAttached) {
      _attachWalletKitListeners();
    }
  }

  void _maybePairPendingLink() {
    final wcUri = pendingPairing.value;
    if (wcUri == null || _walletDetailsCubit.state.selectedWallet == null) {
      return;
    }
    // Cleared before pairing: the notifier and the cubit can both fire for
    // one link, and a second link arriving mid-pair must not be lost to a
    // stale value either.
    pendingPairing.value = null;
    unawaited(
      _controller.pair(wcUri).then((paired) {
        if (paired) {
          return;
        }
        forgetPairingLink(wcUri);
        if (navigatorKey.currentContext != null) {
          showToast(
            navigatorKey.currentContext!,
            "This WalletConnect link couldn't be used. Ask for a new one.",
            type: ToastType.error,
          );
        }
      }),
    );
  }

  void _attachWalletKitListeners() {
    if (_listenersAttached) {
      return;
    }
    _listenersAttached = true;

    _sessionRequestDisposer = handleDappRequests(
      walletKit: _controller.walletKit,
      geniusApi: _geniusApi,
      walletDetailsCubit: _walletDetailsCubit,
      transactionsCubit: _transactionsCubit,
    );
    _gnusRequestDisposer = handleGnusRequests(
      walletKit: _controller.walletKit,
      handler: _gnusHandler,
      devBuild: widget.devBuild,
    );
    _controller.walletKit.onSessionProposal.subscribe(_sessionProposalHandler);
  }

  Future<void> _reject(int id, ReownSignError reason) async {
    try {
      await _controller.walletKit.rejectSession(id: id, reason: reason);
    } catch (e) {
      debugPrint('WalletConnect reject failed ${e.runtimeType}');
    }
  }

  void _toast(String message, ToastType type) {
    final context = navigatorKey.currentContext;
    if (context != null) {
      showToast(context, message, type: type);
    }
  }

  static ({String? address, WalletType? type, int? chainId}) _watch(
    WalletDetailsState state,
  ) => (
    address: state.selectedWallet?.address.toLowerCase(),
    type: state.selectedWallet?.walletType,
    chainId: state.selectedNetwork?.chainId,
  );

  // One pass at a time, so two quick switches reach a page in order.
  void _onWalletDetails(WalletDetailsState state) {
    final previous = _watched;
    final next = _watch(state);
    if (next == previous) {
      return;
    }
    _watched = next;
    _synced = _synced.then((_) async {
      try {
        if (next.address != previous.address || next.type != previous.type) {
          await _syncAccounts(state.selectedWallet);
        }
        final chainId = next.chainId;
        if (chainId != previous.chainId && chainId != null) {
          await _syncChain(chainId);
        }
      } catch (e) {
        debugPrint('WalletConnect sync failed ${e.runtimeType}');
      }
    });
  }

  static List<String> _chainsOf(Namespace namespace) =>
      namespace.chains ??
      [for (final a in namespace.accounts) a.substring(0, a.lastIndexOf(':'))];

  // A gnus session follows the selected wallet: its site already holds a
  // wallet-wide connection. An ordinary dApp sees only an account it was
  // approved for, so any other wallet reads as none. A wallet that cannot sign
  // is never shared.
  Future<void> _syncAccounts(Wallet? wallet) async {
    final signer = wallet != null && walletCanSign(wallet) ? wallet : null;
    for (final session in _controller.walletKit.getActiveSessions().values) {
      final eip155 = session.namespaces['eip155'];
      if (eip155 == null) {
        continue;
      }
      final follows = eip155.methods.any(isGnusMethod);
      if (signer != null && follows) {
        try {
          await _controller.walletKit.updateSession(
            topic: session.topic,
            namespaces: {
              ...session.namespaces,
              'eip155': Namespace(
                chains: eip155.chains,
                accounts: [
                  for (final chain in _chainsOf(eip155))
                    '$chain:${signer.address}',
                ],
                methods: eip155.methods,
                events: eip155.events,
              ),
            },
          );
        } catch (e) {
          debugPrint('WalletConnect session update failed ${e.runtimeType}');
          continue;
        }
      }
      final shared = follows
          ? signer != null
          : canTransactFrom(signer?.address, signer, eip155.accounts);
      final chains = _chainsOf(eip155);
      if (chains.isNotEmpty) {
        await _emit(session, 'accountsChanged', [
          if (shared) signer!.address,
        ], chains.first);
      }
    }
  }

  Future<void> _syncChain(int chainId) async {
    final chain = 'eip155:$chainId';
    for (final session in _controller.walletKit.getActiveSessions().values) {
      final eip155 = session.namespaces['eip155'];
      if (eip155 != null && _chainsOf(eip155).contains(chain)) {
        await _emit(session, 'chainChanged', chainId, chain);
      }
    }
  }

  Future<void> _emit(
    SessionData session,
    String name,
    Object data,
    String chain,
  ) async {
    if (!session.namespaces['eip155']!.events.contains(name)) {
      return;
    }
    try {
      await _controller.walletKit.emitSessionEvent(
        topic: session.topic,
        chainId: chain,
        event: SessionEventParams(name: name, data: data),
      );
    } catch (e) {
      debugPrint('WalletConnect $name not sent ${e.runtimeType}');
    }
  }

  /// The selected wallet when it can sign. Otherwise the proposal is
  /// rejected, the user is told why, and the result is null.
  Future<Wallet?> _signerOrReject(int proposalId) async {
    final wallet = _walletDetailsCubit.state.selectedWallet;
    if (wallet != null && walletCanSign(wallet)) {
      return wallet;
    }
    await _reject(
      proposalId,
      ReownSignError(
        code: Errors.getSdkError(Errors.UNSUPPORTED_ACCOUNTS).code,
        message: 'The selected wallet cannot sign',
      ),
    );
    _toast(
      'The selected wallet cannot sign. Switch to a wallet that can sign, '
      'then connect again.',
      ToastType.error,
    );
    return null;
  }

  Future<void> _onSessionProposal(SessionProposalEvent? event) async {
    if (event == null) {
      return;
    }
    if (await _signerOrReject(event.id) == null) {
      return;
    }
    final metadata = event.params.proposer.metadata;
    final gnusMethods = requestedGnusMethods(event.params);
    var dappUrl = metadata.url;
    var dappName = metadata.name;
    String? iconUrl = metadata.icons.isNotEmpty ? metadata.icons.first : null;
    if (gnusMethods.isNotEmpty) {
      final check = gnusProposalOrigin(
        event.verifyContext,
        metadata.url,
        devBuild: widget.devBuild,
      );
      final origin = check.origin;
      if (origin == null) {
        final flagged = check.refusal == GnusRefusal.flagged;
        await _reject(
          event.id,
          ReownSignError(
            code: 5000,
            message: flagged
                ? 'Site flagged by WalletConnect Verify'
                : 'Site could not be verified',
          ),
        );
        _toast(
          flagged
              ? 'WalletConnect flagged this site as unsafe, so it was not '
                    'connected.'
              : 'This site could not be verified, so it was not connected.',
          ToastType.error,
        );
        return;
      }
      // Only the origin was verified: a page's own name and icon could pose
      // as another site.
      dappUrl = origin.value;
      dappName = Uri.parse(origin.value).host;
      iconUrl = null;
    }

    if (!mounted || navigatorKey.currentContext == null) {
      // Nobody can show the approve drawer: reject rather than leave the
      // dApp waiting on a proposal that will never be answered.
      await _reject(
        event.id,
        Errors.getSdkError(Errors.USER_REJECTED).toSignError(),
      );
      return;
    }
    // Read before the drawer awaits: every chain the wallet can sign on,
    // not just mainnet, because a session approved for one chain can never
    // carry a request for another. A catalogue entry with no RPC is one
    // the wallet cannot act on, so it is not claimed.
    final chainIds = Provider.of<NetworkProvider>(
      context,
      listen: false,
    ).networks.where(canSignOn).map((network) => network.chainId!).toList();

    try {
      final approved = await ApproveDappConnectionDrawer.show(
        context: navigatorKey.currentContext!,
        dappName: dappName,
        dappUrl: dappUrl,
        dappDescription: metadata.description,
        iconUrl: iconUrl,
      );
      if (approved != true) {
        _toast('DApp connection was rejected.', ToastType.error);
        await _reject(
          event.id,
          Errors.getSdkError(Errors.USER_REJECTED).toSignError(),
        );
        return;
      }
      // The user may have switched wallets while the drawer was open.
      final signer = await _signerOrReject(event.id);
      if (signer == null) {
        return;
      }
      final chains = <int>{
        ...(chainIds.isEmpty ? const [1] : chainIds),
        if (gnusMethods.isNotEmpty) kGnusWalletConnectChainId,
      };
      await _controller.walletKit.approveSession(
        id: event.id,
        namespaces: {
          'eip155': eip155Namespace(
            chainIds: chains,
            address: signer.address,
            methods: [...supportedMethods, ...gnusMethods],
            events: [...eip155Events, ...requestedGnusEvents(event.params)],
          ),
        },
      );
    } catch (e) {
      debugPrint('WalletConnect proposal failed ${e.runtimeType}');
      // The page must not wait on a proposal this wallet could not finish.
      await _reject(
        event.id,
        const ReownSignError(code: -32000, message: 'Could not connect'),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
