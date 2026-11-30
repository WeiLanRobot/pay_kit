import 'dart:io';
import 'dart:developer' show log;

import 'package:flutter/services.dart';

import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_wrappers.dart';

import 'apple_purchase_session.dart';
import 'legacy_apple_checkout.dart';
import '../config/pay_config.dart';
import '../config/pay_config_holder.dart';

typedef ReceiptCallback = Function(String receipt);

/// 苹果内购引擎
class BuyEngine {
  BuyEngine({InAppPurchase? store})
    : _inAppPurchase = store ?? InAppPurchase.instance;
  late final _legacy = LegacyAppleCheckout(
    _inAppPurchase,
    () => _observe(() => payConfigHolder.config.dismissLoading()),
  );
  ApplePurchaseSession? _orders;
  final InAppPurchase _inAppPurchase;

  /// 防止重复点击购买
  bool _isPurchasing = false;

  /// Use the same account/business scope after reopening the payment page.
  /// Return true only after successful verification. False or an exception retains the receipt.
  void initializeWithOrderId(
    Future<bool> Function(String receipt, String orderId) onReceipt, {
    required String scope,
    void Function()? onOrderClosed,
    void Function()? onReconciliationNeeded,
  }) {
    if (_legacy.listening || _orders != null) return;
    final config = payConfigHolder.config;
    _orders = ApplePurchaseSession(
      'pay_kit/buy_engine/${Uri.encodeComponent(scope)}',
      () => true,
      (orderId, receipt) => onReceipt(receipt, orderId),
      () {},
      (failure) {
        if (failure == ApplePurchaseFailure.orderClosed &&
            onOrderClosed != null) {
          onOrderClosed();
          return;
        }
        final message = switch (failure) {
          ApplePurchaseFailure.cancelled => PayMessageKey.payCancel,
          ApplePurchaseFailure.awaitingConfirmation =>
            PayMessageKey.awaitingConfirmation,
          ApplePurchaseFailure.orderClosed => PayMessageKey.orderClosed,
          _ => PayMessageKey.payFailed,
        };
        config.showToast(config.getMessage(message), isTip: true);
      },
      _updateOrderLoading,
      store: _inAppPurchase,
      onReconciliationNeeded: onReconciliationNeeded,
    )..listen();
  }

  void _updateOrderLoading() {
    final busy = _orders?.busy == true;
    if (_isPurchasing == busy) return;
    _isPurchasing = busy;
    final config = payConfigHolder.config;
    if (busy) {
      config.showLoading();
    } else {
      config.dismissLoading();
    }
  }

  bool get hasPendingReceipts => _orders?.hasPending ?? false;

  Future<void> retryPendingReceipts() async {
    await _orders?.retry();
  }

  /// Assign a server-confirmed unassigned transaction to this checkout scope.
  Future<void> reconcileReceipt(String transactionId, String orderId) async {
    final orders = _orders;
    if (orders == null) {
      throw StateError('Initialize an order-aware session first');
    }
    await orders.reconcileReceipt(transactionId, orderId);
  }

  static void _observe(void Function() observer) {
    try {
      observer();
    } catch (error, stack) {
      log(
        'PayKit UI observer failed',
        name: 'pay_kit',
        error: error,
        stackTrace: stack,
      );
    }
  }

  void initialize(
    ReceiptCallback? receiptCallback, {
    Iterable<String> legacyScopes = const [],
  }) {
    if (_legacy.listening || _orders != null) return;
    _legacy.listen(
      legacyScopes,
      ApplePurchaseSession.purchasesForLegacy,
      (purchase) => _deliverLegacy(purchase, receiptCallback),
      () => _toast(PayMessageKey.payFailed),
    );
  }

  void _toast(PayMessageKey message) {
    _observe(() {
      final config = payConfigHolder.config;
      config.showToast(config.getMessage(message), isTip: true);
    });
  }

  void buyProduct(String productId, String orderId) async {
    if (_isPurchasing || _legacy.busy) {
      _toast(PayMessageKey.processing);
      return;
    }
    final orders = _orders;
    if (orders != null) {
      await orders.buy(orderId, productId);
      return;
    }
    if (!_legacy.begin(orderId)) {
      _toast(PayMessageKey.processing);
      return;
    }
    _observe(() => payConfigHolder.config.showLoading());
    try {
      final available = await _inAppPurchase.isAvailable();
      if (!_legacy.owns(orderId)) return;
      if (!available) {
        _reject(orderId, PayMessageKey.unableConnectStore);
        return;
      }
      if (Platform.isIOS) {
        await _inAppPurchase
            .getPlatformAddition<InAppPurchaseStoreKitPlatformAddition>()
            .setDelegate(_PaymentQueueDelegate());
      }
      final result = await _inAppPurchase.queryProductDetails({productId});
      if (!_legacy.owns(orderId)) return;
      if (result.error != null) {
        _reject(orderId, PayMessageKey.queryProductFailed);
        return;
      }
      if (result.productDetails.isEmpty) {
        _reject(orderId, PayMessageKey.noProduct);
        return;
      }
      if (result.notFoundIDs.isNotEmpty) {
        _reject(orderId, PayMessageKey.noProductToPurchase);
        return;
      }
      final product = result.productDetails.singleWhere(
        (item) => item.id == productId,
      );
      await LegacyAppleCheckout.remember(orderId);
      if (!_legacy.owns(orderId)) return;
      bool started;
      try {
        started = await _inAppPurchase.buyConsumable(
          purchaseParam: PurchaseParam(
            productDetails: product,
            applicationUserName: orderId,
          ),
        );
      } on PlatformException catch (error) {
        if (error.code != 'storekit_duplicate_product_object') rethrow;
        started = false;
      }
      if (!started && _legacy.owns(orderId)) {
        await LegacyAppleCheckout.forgetRejected(orderId);
        _reject(orderId, PayMessageKey.payFailed);
      }
    } catch (error, stack) {
      log(
        'Could not start legacy purchase',
        name: 'pay_kit',
        error: error,
        stackTrace: stack,
      );
      _reject(orderId, PayMessageKey.payFailed);
    }
  }

  void _reject(String order, PayMessageKey error) {
    if (!_legacy.owns(order)) return;
    _legacy.release();
    _toast(error);
  }

  Future<void> _deliverLegacy(
    PurchaseDetails purchase,
    ReceiptCallback? callback,
  ) async {
    final reference = LegacyAppleCheckout.referenceOf(purchase);
    final forThisCheckout = reference != null && _legacy.matches(reference);
    final paid =
        purchase.status == PurchaseStatus.purchased ||
        purchase.status == PurchaseStatus.restored;
    try {
      if (paid) {
        if (purchase is AppStorePurchaseDetails) {
          await _legacy.deliverPaid(purchase, callback == null
              ? null : (receipt) async { await callback(receipt); });
        }
        return;
      } else {
        _toast(
          purchase.status == PurchaseStatus.canceled
              ? PayMessageKey.payCancel
              : PayMessageKey.payFailed,
        );
      }
      if (purchase.pendingCompletePurchase) {
        await _inAppPurchase.completePurchase(purchase);
      }
    } finally {
      // The router only selects a busy page for its exact order. A callback
      // can outlive its page, so do not release a subsequent checkout.
      if (forThisCheckout && _legacy.matches(reference)) _legacy.release();
    }
  }

  void dispose() {
    _orders?.dispose();
    _orders = null;
    if (_isPurchasing) _updateOrderLoading();
    _legacy.dispose();
    if (Platform.isIOS) {
      _inAppPurchase
          .getPlatformAddition<InAppPurchaseStoreKitPlatformAddition>()
          .setDelegate(null);
    }
  }
}

class _PaymentQueueDelegate implements SKPaymentQueueDelegateWrapper {
  @override
  bool shouldContinueTransaction(
    SKPaymentTransactionWrapper transaction,
    SKStorefrontWrapper storefront,
  ) {
    return false;
  }

  @override
  bool shouldShowPriceConsent() {
    return false;
  }
}
