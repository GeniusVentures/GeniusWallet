import 'dart:async';

import 'package:flutter/material.dart';
import 'package:genius_api/genius_api.dart';
import 'package:genius_wallet/components/toast/toast_manager.dart';
import 'package:genius_wallet/dashboard/transactions/cubit/transactions_cubit.dart';
import 'package:genius_wallet/navigation/router.dart';
import 'package:genius_wallet/providers/network_provider.dart';
import 'package:genius_wallet/reown/approve_dapp_connection_drawer.dart';
import 'package:genius_wallet/reown/handle_dapp_requests.dart';
import 'package:genius_wallet/reown/reown_connect_button.dart'
    show supportedMethods;
import 'package:genius_wallet/reown/utilities.dart';
import 'package:genius_wallet/reown/wallet_connect_controller.dart';
import 'package:genius_wallet/reown/wallet_connect_link.dart';
import 'package:genius_wallet/wallets/cubit/wallet_details_cubit.dart';
import 'package:provider/provider.dart';
import 'package:reown_walletkit/reown_walletkit.dart';

/// Sits over the shell in both layouts so the dApp listeners live in exactly
/// one place and a pairing deep link is answered wherever it arrived.
class WalletConnectHost extends StatefulWidget {
  const WalletConnectHost({super.key, required this.child});

  final Widget child;

  @override
  State<WalletConnectHost> createState() => _WalletConnectHostState();
}

class _WalletConnectHostState extends State<WalletConnectHost> {
  late final WalletConnectController _controller;
  late final GeniusApi _geniusApi;
  late final WalletDetailsCubit _walletDetailsCubit;
  late final TransactionsCubit _transactionsCubit;
  late final StreamSubscription<WalletDetailsState> _walletSub;

  bool _listenersAttached = false;
  void Function()? _sessionRequestDisposer;
  late final void Function(SessionProposalEvent?) _sessionProposalHandler;

  @override
  void initState() {
    super.initState();
    _controller = WalletConnectController.instance;
    _geniusApi = context.read<GeniusApi>();
    _walletDetailsCubit = context.read<WalletDetailsCubit>();
    _transactionsCubit = context.read<TransactionsCubit>();
    _sessionProposalHandler = _onSessionProposal;

    _walletSub = _walletDetailsCubit.stream.listen(
      (_) => _maybePairPendingLink(),
    );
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
    _walletSub.cancel();
    if (_listenersAttached) {
      _controller.walletKit.onSessionProposal.unsubscribe(
        _sessionProposalHandler,
      );
      _sessionRequestDisposer?.call();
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
    _controller.walletKit.onSessionProposal.subscribe(_sessionProposalHandler);
  }

  Future<void> _onSessionProposal(SessionProposalEvent? event) async {
    if (event == null) {
      return;
    }

    final metadata = event.params.proposer.metadata;
    final dappName = metadata.name;
    final dappDescription = metadata.description;
    final dappUrl = metadata.url;
    final dappIcon = metadata.icons.isNotEmpty ? metadata.icons.first : null;

    if (!mounted) {
      // Nobody can show the approve drawer: reject rather than leave the
      // dApp waiting on a proposal that will never be answered.
      await _controller.walletKit.rejectSession(
        id: event.id,
        reason: Errors.getSdkError(Errors.USER_REJECTED).toSignError(),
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
    final walletAddress =
        _walletDetailsCubit.state.selectedWallet?.address ?? '';

    debugPrint("🔵 Connection requested from $dappName ($dappUrl $dappIcon)");

    try {
      final bool? approved = await ApproveDappConnectionDrawer.show(
        context: navigatorKey.currentContext!,
        dappName: dappName,
        dappUrl: dappUrl,
        dappDescription: dappDescription,
        iconUrl: dappIcon,
      );

      if (approved == null || !approved) {
        debugPrint("❌ Connection request rejected by user");
        if (navigatorKey.currentContext != null) {
          showToast(
            navigatorKey.currentContext!,
            "DApp connection was rejected.",
            type: ToastType.error,
          );
        }

        await _controller.walletKit.rejectSession(
          id: event.id,
          reason: Errors.getSdkError(Errors.USER_REJECTED).toSignError(),
        );
        return;
      }

      await _controller.walletKit.approveSession(
        id: event.id,
        namespaces: {
          'eip155': eip155Namespace(
            chainIds: chainIds.isEmpty ? const [1] : chainIds,
            address: walletAddress,
            methods: supportedMethods,
          ),
        },
      );
    } catch (e) {
      debugPrint('❌ Session proposal handling failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
