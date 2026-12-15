import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:genius_api/ffi/trust_wallet_api_ffi.dart';
import 'package:genius_api/src/genius_api.dart';
import 'package:genius_api/test/dev_overrides.dart';
import 'package:genius_api/tw/private_key.dart';
import 'package:genius_api/tw/stored_key_wallet.dart';
import 'package:genius_api/web3/api_response.dart';
import 'package:genius_api/web3/bridge_out_abi.dart';
import 'package:genius_api/web3/send_service.dart' show pollReceipt;
import 'package:genius_api/web3/utilities.dart';
import 'package:http/http.dart';
import 'package:wallet/wallet.dart' hide PrivateKey;
import 'package:web3dart/json_rpc.dart' show RPCError;
import 'package:web3dart/web3dart.dart';
import 'package:flutter/material.dart';

/// Decoding an EVM call yields addresses of this type, which `web3dart`
/// consumes but does not re-export. This package owns the dependency, so it
/// hands the type on rather than making every caller depend on `wallet`.
export 'package:wallet/wallet.dart' show EthereumAddress;

/// How long a single chain read may take before it counts as failed -- a
/// stalled RPC must not leave a form waiting on it forever. Variable only so
/// a test can shorten it.
Duration rpcReadTimeout = const Duration(seconds: 15);

class Web3 {
  final GeniusApi? geniusApi;

  Web3({this.geniusApi});

  // Should be the same accross most chains
  final multiCallContractAddress = EthereumAddress.fromHex(
    "0xca11bde05977b3631167028862be2a173976ca11",
  );

  static final abi = ContractAbi.fromJson('''[
          { "constant": true, "inputs": [], "name": "name", "outputs": [{ "name": "", "type": "string" }], "type": "function" },
          { "constant": true, "inputs": [], "name": "decimals", "outputs": [{ "name": "", "type": "uint8" }], "type": "function" },
          { "constant": true, "inputs": [{ "name": "_owner", "type": "address" }], "name": "balanceOf", "outputs": [{ "name": "balance", "type": "uint256" }], "type": "function" },
          { "constant": true, "inputs": [], "name": "symbol", "outputs": [{ "name": "", "type": "string" }], "type": "function" },
          { "constant": true, "inputs": [{ "name": "_owner", "type": "address" }, { "name": "_spender", "type": "address" }], "name": "allowance", "outputs": [{ "name": "remaining", "type": "uint256" }], "type": "function" },
          { "constant": false, "inputs": [{ "name": "_to", "type": "address" }, { "name": "_value", "type": "uint256" }], "name": "transfer", "outputs": [{ "name": "", "type": "bool" }], "type": "function" },
          { "constant": false, "inputs": [{ "name": "_spender", "type": "address" }, { "name": "_value", "type": "uint256" }], "name": "approve", "outputs": [{ "name": "success", "type": "bool" }], "type": "function" }
        ]''', '');

  Future<Map<String, dynamic>> fetchTokenDetailsMulticall({
    required String contractAddress,
    required String walletAddress,
    required String rpcUrl,
  }) async {
    final client = Web3Client(rpcUrl, Client());
    final multicallAbi = '''[
      {
        "constant": true,
        "inputs": [
          { "components": [{ "name": "target", "type": "address" }, { "name": "callData", "type": "bytes" }], "name": "calls", "type": "tuple[]" }
        ],
        "name": "aggregate",
        "outputs": [{ "name": "blockNumber", "type": "uint256" }, { "name": "returnData", "type": "bytes[]" }],
        "payable": false,
        "stateMutability": "view",
        "type": "function"
      }
    ]''';

    final multicallContract = DeployedContract(
      ContractAbi.fromJson(multicallAbi, "Multicall"),
      multiCallContractAddress,
    );

    final tokenContract = DeployedContract(
      abi,
      EthereumAddress.fromHex(contractAddress),
    );

    final List<List<dynamic>> calls = [
      [
        EthereumAddress.fromHex(contractAddress),
        _encodeFunctionCall(tokenContract, "symbol", []),
      ],
      [
        EthereumAddress.fromHex(contractAddress),
        _encodeFunctionCall(tokenContract, "decimals", []),
      ],
      [
        EthereumAddress.fromHex(contractAddress),
        _encodeFunctionCall(tokenContract, "name", []),
      ],
      [
        EthereumAddress.fromHex(contractAddress),
        _encodeFunctionCall(tokenContract, "balanceOf", [
          EthereumAddress.fromHex(walletAddress),
        ]),
      ],
    ];

    final List<dynamic> results = await _executeMulticall(
      client,
      multicallContract,
      calls,
    );

    if (results.length < 4) {
      debugPrint("⚠️ Multicall returned incomplete results: $results");
      return {};
    }

    // Decode responses properly
    final String symbol = _decodeString(results[0], "symbol");
    final int decimals = _decodeInt(results[1], "decimals");
    final String name = _decodeString(results[2], "name");
    final BigInt balance = _decodeBigInt(results[3], "balanceOf");

    await client.dispose();

    return {
      'symbol': symbol,
      'decimals': decimals,
      'name': name,
      'balance': balance.toDouble() / pow(10, decimals),
    };
  }

  /// **Encodes Function Call for Multicall**
  Uint8List _encodeFunctionCall(
    DeployedContract contract,
    String functionName,
    List<dynamic> params,
  ) {
    final function = contract.function(functionName);
    return function.encodeCall(params);
  }

  /// **Executes Multicall Request**
  Future<List<dynamic>> _executeMulticall(
    Web3Client client,
    DeployedContract multicallContract,
    List<List<dynamic>> calls,
  ) async {
    final ContractFunction aggregateFunction = multicallContract.function(
      "aggregate",
    );

    final List<dynamic> response = await client.call(
      contract: multicallContract,
      function: aggregateFunction,
      params: [calls],
    );

    if (response.length < 2 || response[1] is! List<dynamic>) {
      throw Exception("Invalid response from multicall: $response");
    }

    return response[1] as List<dynamic>; // Extract returnData
  }

  /// **Decodes String from Multicall**
  String _decodeString(dynamic data, String fieldName) {
    try {
      if (data is Uint8List) {
        return utf8
            .decode(data)
            .replaceAll(
              RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'),
              '',
            ) // Remove non-debugPrintable characters
            .trim();
      }
      return data.toString();
    } catch (e) {
      debugPrint("⚠️ Decoding error for $fieldName: $e");
      return '';
    }
  }

  /// **Decodes Int (e.g., Decimals) from Multicall Response**
  int _decodeInt(dynamic data, String fieldName) {
    try {
      if (data is Uint8List && data.isNotEmpty) {
        return data.last; // Extracts last byte for integer values
      }
      return int.tryParse(data.toString()) ?? 0;
    } catch (e) {
      debugPrint("⚠️ Decoding error for $fieldName: $e");
      return 0;
    }
  }

  /// **Decodes BigInt from Multicall**
  BigInt _decodeBigInt(dynamic data, String fieldName) {
    try {
      if (data is Uint8List) {
        return BigInt.parse(
          data.map((e) => e.toRadixString(16).padLeft(2, '0')).join(),
          radix: 16,
        );
      }
      return BigInt.tryParse(data.toString()) ?? BigInt.zero;
    } catch (e) {
      debugPrint("⚠️ Decoding error for $fieldName: $e");
      return BigInt.zero;
    }
  }

  Future<double> balanceOf({
    required String address,
    required String contractAddress,
    required String rpcUrl,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    EthereumAddress contractAddr = EthereumAddress.fromHex(contractAddress);

    final contract = DeployedContract(abi, contractAddr);

    final balanceFunction = contract.function('balanceOf');
    final decimalsFunction = contract.function('decimals');

    try {
      final tokenBalance = await client.call(
        contract: contract,
        function: balanceFunction,
        params: [EthereumAddress.fromHex(address)],
      );

      final tokenDecimals = await client.call(
        contract: contract,
        function: decimalsFunction,
        params: [],
      );

      final balanceWithDecimals =
          BigInt.parse(tokenBalance.first.toString()) /
          BigInt.from(10).pow(int.parse(tokenDecimals.first.toString()));

      await client.dispose();
      return balanceWithDecimals;
    } catch (e) {
      await client.dispose();
      return 0;
    }
  }

  /// The raw base-unit allowance [spender] holds over [owner]'s tokens.
  ///
  /// Raw, not scaled: a route's spend amount arrives in the same unit, and
  /// comparing it against a decimals-divided double is off by 10^decimals.
  Future<BigInt> allowance({
    required String owner,
    required String spender,
    required String contractAddress,
    required String rpcUrl,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    final contract = DeployedContract(
      abi,
      EthereumAddress.fromHex(contractAddress),
    );

    try {
      final result = await client.call(
        contract: contract,
        function: contract.function('allowance'),
        params: [
          EthereumAddress.fromHex(owner),
          EthereumAddress.fromHex(spender),
        ],
      );

      return BigInt.parse(result.first.toString());
    } catch (e) {
      // A failed read reports no allowance, never a phantom one: the worst it
      // can cost is one redundant approval, and it can never skip a needed one.
      return BigInt.zero;
    } finally {
      await client.dispose();
    }
  }

  /// [address]'s token balance as the exact integer the contract returned.
  /// Throws when it cannot be read.
  Future<BigInt> readTokenBalance({
    required String address,
    required String contractAddress,
    required String rpcUrl,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    final contract = DeployedContract(
      abi,
      EthereumAddress.fromHex(contractAddress),
    );

    try {
      final result = await client
          .call(
            contract: contract,
            function: contract.function('balanceOf'),
            params: [EthereumAddress.fromHex(address)],
          )
          .timeout(rpcReadTimeout);

      return BigInt.parse(result.first.toString());
    } finally {
      await client.dispose();
    }
  }

  /// [readTokenBalance], with a failed read as zero. Unlike [balanceOf]'s
  /// double, the raw integer keeps dust and long fractions unrounded.
  Future<BigInt> rawBalanceOf({
    required String address,
    required String contractAddress,
    required String rpcUrl,
  }) async {
    try {
      return await readTokenBalance(
        address: address,
        contractAddress: contractAddress,
        rpcUrl: rpcUrl,
      );
    } catch (e) {
      return BigInt.zero;
    }
  }

  Future<String> symbol({
    required String contractAddress,
    required String rpcUrl,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    EthereumAddress contractAddr = EthereumAddress.fromHex(contractAddress);

    final contract = DeployedContract(abi, contractAddr);
    final symbol = contract.function('symbol');

    try {
      final tokenSymbol = await client.call(
        contract: contract,
        function: symbol,
        params: [],
      );

      await client.dispose();
      return tokenSymbol.first;
    } catch (e) {
      await client.dispose();
      return '';
    }
  }

  Future<String> decimals({
    required String contractAddress,
    required String rpcUrl,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    EthereumAddress contractAddr = EthereumAddress.fromHex(contractAddress);

    final contract = DeployedContract(abi, contractAddr);
    final decimals = contract.function('decimals');

    try {
      final tokenDecimals = await client.call(
        contract: contract,
        function: decimals,
        params: [],
      );

      await client.dispose();
      return tokenDecimals.first;
    } catch (e) {
      await client.dispose();
      return '';
    }
  }

  Future<String> name({
    required String contractAddress,
    required String rpcUrl,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    EthereumAddress contractAddr = EthereumAddress.fromHex(contractAddress);

    final contract = DeployedContract(abi, contractAddr);
    final name = contract.function('name');

    try {
      final tokenName = await client.call(
        contract: contract,
        function: name,
        params: [],
      );

      await client.dispose();
      return tokenName.first;
    } catch (e) {
      await client.dispose();
      return '';
    }
  }

  Future<double> getBalance({
    required String rpcUrl,
    required String address,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    try {
      final balance = await client.getBalance(EthereumAddress.fromHex(address));
      final ethBalance = balance.getValueInUnit(EtherUnit.ether);

      await client.dispose();
      return ethBalance;
    } catch (e) {
      await client.dispose();
      return 0;
    }
  }

  /// Builds the burn for the `bridgeOut` form [contractAddress] has on
  /// [sourceChainId]. Refuses before the key is read where it has none.
  Future<ApiResponse<({Transaction tx, BridgeOutForm form})>>
  createBridgeOutTransaction({
    required String contractAddress,
    required String rpcUrl,
    required StoredKeyWallet wallet,
    required String amountToBurn,
    required int sourceChainId,
    required int destinationChainId,
    String? sgnsAccount,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    EthereumAddress contractAddr = EthereumAddress.fromHex(contractAddress);

    try {
      // Get Token Decimals
      final contract = DeployedContract(abi, contractAddr);
      final tokenDecimals = await client.call(
        contract: contract,
        function: contract.function('decimals'),
        params: [],
      );

      final burnAmountConverted = gnusBurnBaseUnits(
        amountToBurn,
        int.parse(tokenDecimals.first.toString()),
      );
      if (burnAmountConverted == null || burnAmountConverted == BigInt.zero) {
        return ApiResponse.error('Invalid amount to bridge: $amountToBurn');
      }

      final callResponse = await resolveBridgeOutCall(
        client: client,
        chainId: sourceChainId,
        contract: contractAddr,
        amount: burnAmountConverted,
        destinationChainId: destinationChainId,
        sgnsAccount: sgnsAccount,
      );
      final call = callResponse.data;
      if (!callResponse.isSuccess || call == null) {
        return ApiResponse.error(callResponse.errorMessage ?? "Error bridging");
      }

      final credentials = EthPrivateKey.fromHex(getPrivateKeyStr(wallet));
      final ownAddress = credentials.address;

      // Estimate Gas Price and Gas Limit
      final gasPrice = await client.getGasPrice();
      final gasLimit = await client.estimateGas(
        sender: ownAddress,
        to: contractAddr,
        data: call.function.encodeCall(call.params),
      );

      final hasFundsResponse = await hasEnoughFundsForGas(
        walletAddress: wallet.storedKey.account(0).address(),
        rpcUrl: rpcUrl,
        gasLimit: gasLimit,
        gasPrice: gasPrice,
      );

      if (!hasFundsResponse.isSuccess ||
          (hasFundsResponse.isSuccess && !hasFundsResponse.data!)) {
        return ApiResponse.error("Not enough funds for gas to bridge tokens");
      }

      // Create Transaction
      final transaction = Transaction.callContract(
        contract: call.contract,
        function: call.function,
        parameters: call.params,
        from: ownAddress,
        gasPrice: gasPrice,
        maxGas: gasLimit.toInt(),
      );

      return ApiResponse.success((tx: transaction, form: call.form));
    } catch (e) {
      return ApiResponse.error(e.toString());
    } finally {
      client.dispose();
    }
  }

  /// Signs and sends the burn. [form] is set once the chain's form is known,
  /// so the caller can apply the crediting rule.
  Future<({ApiResponse<String> burn, BridgeOutForm? form})>
  executeBridgeOutTransaction({
    required String contractAddress,
    required String rpcUrl,
    required StoredKeyWallet wallet,
    required String amountToBurn,
    required int sourceChainId,
    required int destinationChainId,
    String? sgnsAccount,
    Future<void> Function(String txHash)? beforeBroadcast,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    try {
      // Create Transaction
      final transactionResponse = await createBridgeOutTransaction(
        contractAddress: contractAddress,
        rpcUrl: rpcUrl,
        wallet: wallet,
        amountToBurn: amountToBurn,
        sourceChainId: sourceChainId,
        destinationChainId: destinationChainId,
        sgnsAccount: sgnsAccount,
      );

      final built = transactionResponse.data;
      if (!transactionResponse.isSuccess || built == null) {
        return (
          burn: ApiResponse<String>.error(
            transactionResponse.errorMessage ??
                'Not enough balance to pay for gas fees',
          ),
          form: null,
        );
      }

      final credentials = EthPrivateKey.fromHex(getPrivateKeyStr(wallet));

      return (
        burn: await broadcastSigned(
          client,
          credentials,
          built.tx,
          chainId: sourceChainId,
          beforeBroadcast: beforeBroadcast,
        ),
        form: built.form,
      );
    } catch (e) {
      ApiResponse.error(e.toString());
    } finally {
      client.dispose();
    }

    return (
      burn: ApiResponse<String>.error('Failed to bridge: unknown'),
      form: null,
    );
  }

  /// Signs [transaction], hands its hash to [beforeBroadcast] (a throw there
  /// cancels the send), then sends it. A send with no answer is settled by
  /// its receipt, or stays [ApiResponse.unconfirmed] when none arrives.
  static Future<ApiResponse<String>> broadcastSigned(
    Web3Client client,
    Credentials credentials,
    Transaction transaction, {
    required int chainId,
    Future<void> Function(String txHash)? beforeBroadcast,
    Future<void> Function(Duration delay) wait = Future<void>.delayed,
  }) async {
    Uint8List signed;
    final String txHash;
    try {
      signed = await client.signTransaction(
        credentials,
        transaction,
        chainId: chainId,
      );
      // web3dart before 3.0.3 leaves the 0x02 type byte to sendTransaction.
      if (transaction.isEIP1559 && signed.first >= 0xc0) {
        signed = prependTransactionType(0x02, signed);
      }
      txHash = bytesToHex(keccak256(signed), include0x: true);
      await beforeBroadcast?.call(txHash);
    } catch (e) {
      return ApiResponse.error(e.toString());
    }
    try {
      return ApiResponse.success(await client.sendRawTransaction(signed));
    } on RPCError catch (e) {
      // Only a JSON-RPC error proves the node refused the transaction.
      return ApiResponse.error(e.toString());
    } catch (e) {
      // ponytail: 25 reads 3 s apart, about 75 s. A burn that lands later
      // stays unconfirmed until the user checks it. Upgrade: re-read the
      // receipts of unconfirmed burns at startup.
      final receipt = await pollReceipt(
        hash: txHash,
        read: (h) => client.getTransactionReceipt(h).timeout(rpcReadTimeout),
        wait: wait,
        attempts: 25,
      );
      if (receipt == null) {
        return ApiResponse.unconfirmed(txHash, e.toString());
      }
      if (receipt.status == false) {
        return ApiResponse.reverted(txHash, 'Transaction reverted');
      }
      return ApiResponse.success(txHash);
    }
  }

  /// Grants [spender] an allowance of exactly [amount] raw base units.
  ///
  /// The amount is passed through untouched — the caller decides it, and the
  /// only caller can produce nothing but the amount being spent.
  Future<ApiResponse<String>> approve({
    required String contractAddress,
    required String rpcUrl,
    required StoredKeyWallet? wallet,
    required String spender,
    required BigInt amount,
    required int chainId,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    try {
      final contract = DeployedContract(
        abi,
        EthereumAddress.fromHex(contractAddress),
      );
      final spenderAddress = EthereumAddress.fromHex(spender);

      // Resolved as late as possible, and the same way the dApp signing path
      // resolves it, so an approval and the spend it enables share an owner.
      final privateKey = getDevPrivateKey() ?? getPrivateKeyStr(wallet);

      if (privateKey.isEmpty) {
        return ApiResponse.error('No signing key found for this wallet');
      }

      final credentials = EthPrivateKey.fromHex(privateKey);

      final transaction = Transaction.callContract(
        contract: contract,
        function: contract.function('approve'),
        parameters: [spenderAddress, amount],
        from: credentials.address,
      );

      final txHash = await client.sendTransaction(
        credentials,
        transaction,
        chainId: chainId,
      );

      return ApiResponse.success(txHash);
    } catch (e) {
      // Returned, not built and dropped: a rejected approval has to be able to
      // say why, and there is no generic trailing error to fall through to.
      return ApiResponse.error(e.toString());
    } finally {
      await client.dispose();
    }
  }

  Future<ApiResponse<EtherAmount?>> getBrigeOutGasCost({
    required String contractAddress,
    required String rpcUrl,
    required StoredKeyWallet wallet,
    required String amountToBurn,
    required int sourceChainId,
    required int destinationChainId,
    String? sgnsAccount,
  }) async {
    final transactionResponse = await createBridgeOutTransaction(
      contractAddress: contractAddress,
      rpcUrl: rpcUrl,
      wallet: wallet,
      amountToBurn: amountToBurn,
      sourceChainId: sourceChainId,
      destinationChainId: destinationChainId,
      sgnsAccount: sgnsAccount,
    );

    if (!transactionResponse.isSuccess) {
      return ApiResponse.error(
        transactionResponse.errorMessage ?? "Error bridging",
      );
    }

    return ApiResponse.success(transactionResponse.data?.tx.gasPrice);
  }

  double? getGasPriceInGwei(EtherAmount? gas) {
    return gas?.getValueInUnit(EtherUnit.gwei).toDouble();
  }

  Future<ApiResponse<bool>> hasEnoughFundsForGas({
    required String walletAddress,
    required String rpcUrl,
    required BigInt gasLimit, // Estimated gas limit
    required EtherAmount gasPrice, // Gas price in wei
  }) async {
    final client = Web3Client(rpcUrl, Client());

    try {
      // Get the wallet balance in wei
      final EthereumAddress address = EthereumAddress.fromHex(walletAddress);
      final EtherAmount balance = await client.getBalance(address);

      // Calculate total gas cost: gas price * gas limit
      final BigInt totalGasCost = gasPrice.getInWei * gasLimit;

      // Check if the balance is greater than or equal to the gas cost
      return ApiResponse.success(balance.getInWei >= totalGasCost);
    } catch (e) {
      return ApiResponse.error(e.toString());
    } finally {
      client.dispose();
    }
  }

  String getPrivateKeyStr(StoredKeyWallet? wallet) {
    if (wallet == null) {
      return '';
    }
    PrivateKey privateKey;
    if (wallet.storedKey.isMnemonic()) {
      privateKey = wallet.storedKey
          .wallet("")!
          .getKeyForCoin(TWCoinType.TWCoinTypeEthereum);
    } else {
      final maybePK = wallet.storedKey.privateKey(
        TWCoinType.TWCoinTypeEthereum,
        Uint8List(0),
      );
      if (maybePK == null) {
        return '';
      }
      privateKey = maybePK;
    }
    return privateKey
        .data()
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  Future<ApiResponse<String>> signAndSendTransaction({
    required Map<String, dynamic> tx,
    required String rpcUrl,
    required String privateKey,
    required int chainId,
  }) async {
    final client = Web3Client(rpcUrl, Client());

    try {
      final from = EthereumAddress.fromHex(tx['from']);
      final to = EthereumAddress.fromHex(tx['to']);
      final value = parseHexToBigInt(tx['value'] ?? '0x0');
      final gasLimit = parseHexToBigInt(tx['gas'] ?? tx['gasLimit'] ?? '0x0');
      final maxFeePerGas = parseHexToBigInt(tx['maxFeePerGas'] ?? '0x0');
      final maxPriorityFee = parseHexToBigInt(
        tx['maxPriorityFeePerGas'] ?? '0x0',
      );
      final data = tx['data'] != null ? hexToBytes(tx['data']) : Uint8List(0);

      final transaction = Transaction(
        from: from,
        to: to,
        value: EtherAmount.inWei(value),
        maxPriorityFeePerGas: EtherAmount.inWei(maxPriorityFee),
        maxFeePerGas: EtherAmount.inWei(maxFeePerGas),
        data: data,
        maxGas: gasLimit.toInt(),
      );

      if (privateKey.isEmpty) {
        return ApiResponse.error("No private key provided for signing");
      }

      final credentials = EthPrivateKey.fromHex(privateKey);
      // A stall here is on the nonce read, before anything is broadcast.
      var signed = await client
          .signTransaction(credentials, transaction, chainId: chainId)
          .timeout(rpcReadTimeout);
      // web3dart before 3.0.3 leaves the 0x02 type byte to sendTransaction,
      // so its signed EIP-1559 body is a bare RLP list (first byte >= 0xc0).
      if (transaction.isEIP1559 && signed.first >= 0xc0) {
        signed = prependTransactionType(0x02, signed);
      }
      final String txHash;
      try {
        txHash = await client
            .sendRawTransaction(signed)
            .timeout(rpcReadTimeout);
      } on RPCError catch (e) {
        // Only a JSON-RPC error proves the node refused the transaction.
        return ApiResponse.error("Sign/Send failed: $e");
      } catch (e) {
        // No answer, or one that isn't JSON (a gateway's 502 page after it
        // forwarded the call): the transaction may be on the network. Its hash
        // is known, so hand it back to be tracked instead of sent twice.
        return ApiResponse.unconfirmed(
          bytesToHex(keccak256(signed), include0x: true),
          "Sign/Send failed: $e",
        );
      }

      // Diagnostic only, and deliberately outside the send's failure path.
      // The transaction is already on the network by this point, so a failed
      // receipt read must not turn a real broadcast into a reported failure
      // and invite the caller to send it twice.
      try {
        final receipt = await client
            .getTransactionReceipt(txHash)
            .timeout(rpcReadTimeout);
        debugPrint("📦 Receipt for $txHash: $receipt");
      } catch (e) {
        debugPrint("📦 Receipt read failed for $txHash (already sent): $e");
      }

      return ApiResponse.success(txHash);
    } catch (e) {
      return ApiResponse.error("Sign/Send failed: $e");
    } finally {
      client.dispose();
    }
  }
}
