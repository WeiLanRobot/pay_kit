import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:developer' show log;

import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_wrappers.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'legacy_apple_checkout.dart';

enum ApplePurchaseFailure { cancelled, payment, verification, orderClosed, awaitingConfirmation }

extension on AppStorePurchaseDetails {
  String? get orderId {
    final direct = skPaymentTransaction.payment.applicationUsername;
    if (direct != null && direct.isNotEmpty) return direct;
    return skPaymentTransaction.originalTransaction?.payment.applicationUsername;
  }

  bool get paid =>
      status == PurchaseStatus.purchased || status == PurchaseStatus.restored;

  List<String> receiptRecord(String state, {String? receipt}) => [
        productID,
        purchaseID ?? '',
        receipt ?? verificationData.serverVerificationData,
        state
      ];
}

// 订单号与持久化的 owner 键一致。只有同一订单的操作互相等待。
class _OrderWork {
  bool buying = false;
  bool received = false;
  Future<void>? tail;
}

// Only a scoped route may run server verification. Only an explicit legacy
// route is returned to the receipt-only API, where delivery finishes payment.
sealed class _AppleRoute {
  const _AppleRoute();
}

class _Scoped extends _AppleRoute {
  const _Scoped(this.order, this.scope);
  final String order;
  final String scope;
}

class _Legacy extends _AppleRoute {
  const _Legacy();
}

class _DeliveredLegacy extends _AppleRoute {
  const _DeliveredLegacy();
}

class _Unassigned extends _AppleRoute {
  const _Unassigned();
}

class _Closed extends _AppleRoute {
  const _Closed();
}

/// 按业务传入的存储范围恢复订单，并在验单成功后完成交易。
class ApplePurchaseSession {
  ApplePurchaseSession(this.scope, this.isCurrent, this.verify, this.onSuccess,
      this.onFailure, this.changed,
      {InAppPurchase? store, this.onReconciliationNeeded})
      : store = store ?? InAppPurchase.instance;

  final InAppPurchase store;
  final String scope;
  final bool Function() isCurrent;
  final Future<bool> Function(String orderId, String receipt) verify;
  final void Function() onSuccess;
  final void Function(ApplePurchaseFailure) onFailure;
  final void Function() changed;
  final void Function()? onReconciliationNeeded;
  final _pending = <String, AppStorePurchaseDetails>{};
  final _submitted = <String>{};
  static final _orders = <String, _OrderWork>{};

  static void _release(String order, _OrderWork work) {
    if (!work.buying && work.tail == null) _orders.remove(order);
  }

  static Future<void> _schedule(String order, Future<void> Function() action,
      {bool received = false}) {
    final work = _orders.putIfAbsent(order, _OrderWork.new);
    if (received) work.received = true;
    final result = (work.tail ?? Future<void>.value()).then((_) => action());
    // A failed operation must not prevent the next session from retrying.
    final tail = result.catchError((Object _) {});
    work.tail = tail;
    return result.whenComplete(() {
      if (identical(work.tail, tail)) work.tail = null;
      _release(order, work);
    });
  }

  static String _ownerKey(String order) =>
      'pay_kit/apple/owner/${Uri.encodeComponent(order)}';

  static Future<void> _ownershipReady = Future.value();

  static const _unmatched = 'pay_kit/apple/unmatched/';
  static String _tokenKey(String token) => 'pay_kit/apple/token/${token.toLowerCase()}';
  static String _claimKey(String transaction) =>
      'pay_kit/apple/claim/${Uri.encodeComponent(transaction)}';

  static Future<_AppleRoute> _route(AppStorePurchaseDetails purchase,
      {Iterable<String> historicalScopes = const []}) async {
    await _ownershipReady;
    final prefs = await SharedPreferences.getInstance();
    final reference = purchase.orderId;
    final transaction = purchase.purchaseID;
    if (transaction != null && transaction.isNotEmpty) {
      final claim = prefs.getStringList(_claimKey(transaction));
      if (claim != null) {
        final owner = prefs.get(_ownerKey(claim.last));
        if (owner == true) return const _Closed();
        final mapped = reference == null ? null : prefs.getString(_tokenKey(reference));
        if ((owner != null && owner != claim.first) ||
            (mapped != null && mapped != claim.last)) {
          return _unassigned(prefs, purchase);
        }
        return _Scoped(claim.last, claim.first);
      }
    }

    if (purchase.paid) {
      if (transaction == null || transaction.isEmpty) return _unassigned(prefs, purchase);
      final legacyDelivery = LegacyAppleCheckout.deliveryState(prefs, transaction);
      if (legacyDelivery != null) return legacyDelivery ? const _Closed() : const _DeliveredLegacy();
    }

    if (reference != null && reference.isNotEmpty) {
      final uuid = Uuid.isValidUUID(fromString: reference);
      final mapped = uuid ? prefs.getString(_tokenKey(reference)) : null;
      final order = mapped ?? reference;
      final owner = prefs.get(_ownerKey(order));
      if (owner == true) return const _Closed();
      if (owner is String) return _Scoped(order, owner);
      final matches = historicalScopes.where((scope) =>
          prefs.containsKey('$scope/order/$order') || prefs.get(scope) == order).toSet();
      if (matches.length == 1) return _Scoped(order, matches.single);
      if (matches.isEmpty && mapped == null) {
        final wasQuarantined = transaction != null &&
            prefs.containsKey('$_unmatched${Uri.encodeComponent(transaction)}');
        if (!wasQuarantined &&
            (!uuid || LegacyAppleCheckout.uuidOrder(prefs, reference) != null)) {
          return const _Legacy();
        }
      }
    }
    return _unassigned(prefs, purchase);
  }

  static Future<_AppleRoute> _unassigned(SharedPreferences prefs,
      AppStorePurchaseDetails purchase) async {
    if (!purchase.paid) {
      // An unattributed unpaid terminal event carries no receipt to deliver.
      // The legacy adapter may finish it without notifying an unrelated page.
      return const _Legacy();
    }
    final record = purchase.receiptRecord('pending');
    final id = record[1];
    // An incomplete update cannot replace a better receipt already on disk.
    final suffix = id.isEmpty
        ? 'incomplete/${const Uuid().v5(Namespace.url.value, jsonEncode(record))}'
        : Uri.encodeComponent(id);
    final key = '$_unmatched$suffix';
    if ((!prefs.containsKey(key) || record[2].isNotEmpty) &&
        !await prefs.setStringList(key, record)) {
      throw StateError('Could not retain unassigned App Store receipt');
    }
    return const _Unassigned();
  }

  /// Device-wide receipts for trusted host-side reconciliation. Never guess the
  /// account from the visible page. Incomplete updates wait for StoreKit replay.
  static Future<List<({String productId, String transactionId, String receipt})>> unassignedReceipts() async {
    final prefs = await SharedPreferences.getInstance();
    return [
      for (final key in prefs.getKeys().where((key) => key.startsWith(_unmatched)))
        if (prefs.getStringList(key) case [final product, final transaction, final receipt, _])
          (productId: product, transactionId: transaction, receipt: receipt),
    ];
  }

  static Future<void> _bindTransaction(SharedPreferences prefs, String transaction,
      String scope, String order) async {
    final key = _claimKey(transaction);
    final existing = prefs.getStringList(key);
    if (existing != null) {
      if (existing.first != scope || existing.last != order) {
        throw StateError('Transaction already assigned');
      }
    } else if (!await prefs.setStringList(key, [scope, order])) {
      throw StateError('Could not assign receipt');
    }
  }

  /// Invoke only after the server identifies this transaction's account and
  /// order. Normal verification still has to succeed before StoreKit completion.
  Future<void> reconcileReceipt(String transactionId, String orderId) async {
    if (transactionId.isEmpty || orderId.trim().isEmpty) throw ArgumentError('Missing receipt identity');
    await _registered;
    await _schedule(orderId, () async {
      final prefs = await SharedPreferences.getInstance();
      if (!_current) return;
      final key = '$_unmatched${Uri.encodeComponent(transactionId)}';
      final receipt = prefs.getStringList(key);
      if (receipt == null || receipt[2].isEmpty) return;
      final claimKey = _claimKey(transactionId);
      final claim = prefs.getStringList(claimKey);
      if (claim != null && (claim.first != scope || claim.last != orderId)) {
        throw StateError('Transaction already assigned');
      }
      final owner = prefs.get(_ownerKey(orderId));
      if (owner == true && claim != null) {
        await prefs.remove(key);
        return;
      }
      if (owner != null && owner != scope) throw StateError('Order unavailable');
      final orderKey = '$_orderPrefix$orderId';
      final saved = prefs.get(orderKey);
      if (saved != null && saved != receipt[0] &&
          !(saved is List && saved.length == 4 && saved[0] == receipt[0] && saved[1] == transactionId)) {
        throw StateError('Receipt conflicts with stored order');
      }
      // SharedPreferences updates its in-memory index before yielding. Reserve
      // the transaction before the first write for this order.
      await _bindTransaction(prefs, transactionId, scope, orderId);
      await _rememberOwner(prefs, orderId);
      if (saved is! List && !await prefs.setStringList(orderKey, receipt)) {
        throw StateError('Could not persist reconciled receipt');
      }
      await prefs.remove(key);
      await _recoverReceipt(prefs, orderId);
    });
  }

  static Future<void> retainReceipts(List<PurchaseDetails> batch) async {
    await Future.wait(batch.whereType<AppStorePurchaseDetails>().where((p) => p.paid).map((p) async {
      final route = await _route(p);
      if (route is _Scoped) await _retainOrFinish(route, p);
    }));
  }

  // Legacy classification never waits for another order's network verification.
  static Future<List<PurchaseDetails>> purchasesForLegacy(
      List<PurchaseDetails> batch, {Iterable<String> legacyScopes = const [], InAppPurchase? store}) async {
    final routed = await Future.wait(batch.map((purchase) async {
      if (purchase is! AppStorePurchaseDetails) return purchase;
      final route = await _route(purchase, historicalScopes: legacyScopes);
      if (route is _DeliveredLegacy) {
        unawaited(LegacyAppleCheckout.finishDelivered(store ?? InAppPurchase.instance, purchase)
            .catchError(_logRetentionFailure));
      }
      if (route is _Scoped && purchase.status != PurchaseStatus.pending) {
        unawaited(_retainOrFinish(route, purchase, store: store));
      }
      return route is _Legacy ? purchase : null;
    }));
    return routed.whereType<PurchaseDetails>().toList();
  }

  static Future<void> _retainOrFinish(_Scoped route, AppStorePurchaseDetails purchase,
      {InAppPurchase? store}) =>
      _schedule(route.order, () async {
        final prefs = await SharedPreferences.getInstance();
        final owner = prefs.get(_ownerKey(route.order));
        if (owner != null && owner != route.scope) return;
        if (purchase.paid) {
          await _retainOwnedPurchase(prefs, purchase, route.order, scope: route.scope);
        } else {
          await _finishUnpaid(prefs, store ?? InAppPurchase.instance, route.scope, purchase, route.order);
        }
      }, received: purchase.paid).catchError(_logRetentionFailure);

  static void _logRetentionFailure(Object error, StackTrace stack) {
    log('Could not retain App Store receipt',
        name: 'pay_kit', error: error, stackTrace: stack);
  }

  static Future<void> _retainOwnedPurchase(
      SharedPreferences prefs, AppStorePurchaseDetails purchase, String order, {String? scope}) async {
    final owner = scope ?? prefs.get(_ownerKey(order));
    if (owner is! String) return;
    final key = '$owner/order/$order';
    final record = prefs.get(key);
    if (purchase.paid &&
        record is! List &&
        record != 'verified' &&
        (record == purchase.productID || prefs.get(owner) == order) &&
        purchase.verificationData.serverVerificationData.isNotEmpty) {
      if (!await prefs.setStringList(key, purchase.receiptRecord('pending'))) {
        throw StateError('Could not persist App Store receipt');
      }
    }
  }

  // All listeners enter this path through the per-order queue. Only its first
  // consumer finishes the StoreKit transaction and notifies the owning page.
  static final _listeners = <ApplePurchaseSession>{};

  static Future<void> _finishUnpaid(SharedPreferences prefs,
      InAppPurchase store, String scope, AppStorePurchaseDetails purchase, String order) async {
    final key = '$scope/order/$order';
    final record = prefs.get(key);
    final legacy = prefs.get(scope) == order;
    if (record is List || (record != purchase.productID && !legacy)) return;
    // StoreKit may redeliver an old cancellation after the app retries this
    // order. Only the attempt that actually ended may release its checkout.
    final reference = purchase.orderId;
    final attempt = reference != null && prefs.get(_tokenKey(reference)) == order
        ? ['token', reference.toLowerCase()]
        : ['legacy', order, purchase.purchaseID ?? ''];
    final finished = 'pay_kit/apple/unpaid/${jsonEncode(attempt)}';
    if (prefs.containsKey(finished)) return;
    final recipient = _recipient(store, scope, order);
    final previous = recipient?._pending[order];
    if (previous?.paid == true) return;
    final alreadyReported = previous != null;
    if (recipient != null) {
      recipient._pending[order] = purchase;
      recipient._submitted.remove(order);
      if (recipient._activeOrder == order) recipient._activeOrder = null;
      _notifyObserver(recipient.changed);
      if (!alreadyReported && recipient._canNotifyOrder(order)) {
        recipient._notifyFailure(purchase.status == PurchaseStatus.canceled
            ? ApplePurchaseFailure.cancelled : ApplePurchaseFailure.payment);
      }
    }
    try {
      if (purchase.pendingCompletePurchase) await store.completePurchase(purchase);
      if (!await prefs.setBool(finished, true)) {
        throw StateError('Could not persist finished App Store attempt');
      }
      await prefs.remove(key);
      if (legacy) await prefs.remove(scope);
      LegacyAppleCheckout.close(store, order);
    } catch (error, stack) {
      // StoreKit can redeliver after disposal. A live page can also retry now.
      log('Could not finish unpaid App Store transaction',
          name: 'pay_kit', error: error, stackTrace: stack);
      return;
    }
    recipient?._pending.remove(order);
    if (recipient != null && recipient._current) _notifyObserver(recipient.changed);
  }

  static ApplePurchaseSession? _recipient(
      InAppPurchase store, String scope, String order) {
    ApplePurchaseSession? checkout;
    ApplePurchaseSession? idle;
    ApplePurchaseSession? available;
    for (final session in _listeners) {
      if (session.scope != scope || session.store != store || !session._current) continue;
      if (session._submitted.contains(order) || session._pending.containsKey(order)) {
        return session;
      }
      if (session._activeOrder == order) checkout = session;
      if (!session.busy) idle ??= session;
      available ??= session;
    }
    // A busy page can retain cleanup work without displaying its outcome.
    return checkout ?? idle ?? available;
  }

  static Future<void> _closeOrder(SharedPreferences prefs, InAppPurchase store, String scope, String order) async {
    if (!await prefs.setBool(_ownerKey(order), true)) {
      throw StateError('Could not persist completed order ownership');
    }
    await prefs.remove('$scope/order/$order');
    if (prefs.get(scope) == order) await prefs.remove(scope);
    LegacyAppleCheckout.close(store, order);
    // Reopened pages can finish work retained by an older live session.
    for (final session in _listeners.toList()) {
      if (session.scope == scope && session._pending[order]?.paid == true) {
        session._pending.remove(order);
        session._submitted.remove(order);
        if (session._current) _notifyObserver(session.changed);
      }
    }
  }

  // Observers can update the UI, but their exceptions must never become
  // payment errors or prevent StoreKit completion. Verification is awaited
  // separately because its result determines whether a payment may finish.
  void _notifyFailure(ApplePurchaseFailure failure) =>
      _notifyObserver(() => onFailure(failure));

  static void _notifyObserver(void Function() notify) {
    try {
      notify();
    } catch (error, stack) {
      log('App Store observer failed', name: 'pay_kit', error: error, stackTrace: stack);
    }
  }

  String get _orderPrefix => '$scope/order/';
  StreamSubscription<List<PurchaseDetails>>? _subscription;
  bool _closed = false;
  String? _activeOrder;
  bool get busy => _activeOrder != null;
  // Before its first checkout a reopened page can display recovery outcomes.
  // Completing a checkout does not turn the page back into a recovery page.
  String? _displayOrder;
  bool _canNotifyOrder(String order) =>
      _current && (_displayOrder == null || _displayOrder == order);
  bool get hasPending => _pending.isNotEmpty;
  bool get _current => !_closed && isCurrent();

  void listen() {
    if (_closed || _subscription != null) return;
    _listeners.add(this);
    final registration = _ownershipReady.then((_) => _registerExistingOrders());
    _registered = registration;
    _ownershipReady = registration.catchError((Object _) {});
    final arriving = <(String, String, String)>{};
    List<Future<void>>? startup = [];
    Future<void> dispatch(AppStorePurchaseDetails purchase, bool atStartup) async {
      final route = await _route(purchase, historicalScopes: [scope, ...LegacyAppleCheckout.scopesFor(store)]);
      if (route is _DeliveredLegacy) {
        unawaited(LegacyAppleCheckout.finishDelivered(store, purchase).catchError(_logRetentionFailure));
        return;
      }
      if (route is _Unassigned) {
        final notify = onReconciliationNeeded;
        if (_current && notify != null) _notifyObserver(notify);
      }
      if (route is! _Scoped) return;
      if (route.scope != scope) {
        unawaited(_retainOrFinish(route, purchase, store: store));
        return;
      }
      final order = route.order;
      if (atStartup && purchase.paid && purchase.purchaseID?.isNotEmpty == true) {
        arriving.add((order, purchase.productID, purchase.purchaseID!));
      }
      unawaited(_schedule(order, () => _deliver(purchase, order), received: purchase.paid)
          .catchError((Object error) => _reportFailure(error, order)));
    }

    _subscription = store.purchaseStream.listen((batch) {
      for (final purchase in batch.whereType<AppStorePurchaseDetails>()) {
        if (purchase.status != PurchaseStatus.pending) {
          final dispatching = dispatch(purchase, startup != null).catchError(_logRetentionFailure);
          startup?.add(dispatching);
        }
      }
    }, onError: (Object error) {
      _activeOrder = null;
      if (_current) _notifyObserver(changed);
      if (_current) _notifyFailure(ApplePurchaseFailure.payment);
    });
    _recovery = registration.then<void>((_) async {
      final prefs = await SharedPreferences.getInstance();
      final classifications = startup!;
      startup = null;
      // Wait for routing of initial deliveries, never for network verification.
      await Future.wait(classifications);
      await _recoverReceipts(prefs, arriving);
    }).catchError((Object error) => _reportFailure(error));
  }

  Future<void> _registered = Future.value();
  Future<void> _recovery = Future.value();

  void _reportFailure(Object error, [String? order]) {
    if (order == null ? _current && _displayOrder == null : _canNotifyOrder(order)) {
      _notifyFailure(ApplePurchaseFailure.verification);
    }
    log('App Store session operation failed', name: 'pay_kit', error: error);
  }

  Future<void> _registerExistingOrders() async {
    final prefs = await SharedPreferences.getInstance();
    // 已打开的旧会话可从自己的记录确认归属，无需扫描宿主业务数据。
    final legacyOrder = prefs.get(scope);
    if (legacyOrder is String) await _rememberOwner(prefs, legacyOrder);
    for (final key in prefs.getKeys().where((k) => k.startsWith(_orderPrefix))) {
      await _rememberOwner(prefs, key.substring(_orderPrefix.length));
    }
  }

  Future<void> _recoverReceipts(SharedPreferences prefs, Set<(String, String, String)> skip) async {
    if (!_current) return;
    final tasks = <Future<void>>[];
    for (final key in prefs.getKeys().where((k) => k.startsWith(_orderPrefix))) {
      final order = key.substring(_orderPrefix.length);
      // Compare after any earlier receipt write for this order has completed.
      if (prefs.get(key) is List || _orders[order]?.tail != null) {
        tasks.add(_schedule(order, () async {
          final saved = prefs.get(key);
          if (saved is List && saved.length == 4 &&
              skip.contains((order, saved[0], saved[1]))) {
            return;
          }
          await _recoverReceipt(prefs, order);
        }));
      }
    }
    await Future.wait(tasks);
  }

  Future<void> _recoverReceipt(SharedPreferences prefs, String order) async {
    final key = '$_orderPrefix$order';
    final owner = prefs.get(_ownerKey(order));
    if (owner != null && owner != scope) return;
    final record = prefs.get(key) is List ? prefs.getStringList(key) : null;
    if (record == null || record.length != 4) return;
    final transaction = SKPaymentTransactionWrapper(
      payment: SKPaymentWrapper(
          productIdentifier: record[0], applicationUsername: order),
      transactionIdentifier: record[1].isEmpty ? null : record[1],
      transactionState: SKPaymentTransactionStateWrapper.purchased,
    );
    await _handle(
        AppStorePurchaseDetails.fromSKTransaction(transaction, record[2]), order);
  }

  Future<void> _rememberOwner(SharedPreferences prefs, String order) async {
    final key = _ownerKey(order);
    if (!prefs.containsKey(key) && !await prefs.setString(key, scope)) {
      throw StateError('Could not persist App Store order owner');
    }
  }

  Future<void> _resumeReceipt(SharedPreferences prefs, String orderId,
      String productId, _OrderWork activity) async {
    final key = '$_orderPrefix$orderId';
    await _schedule(orderId, () async {
      if (!_current || activity.received) return;
      final pending = _pending[orderId];
      final saved = prefs.get(key);
      if (pending != null && pending.productID == productId) {
        await _deliver(pending, orderId);
      } else if (saved is List &&
          saved.length == 4 &&
          saved.first == productId) {
        await _recoverReceipt(prefs, orderId);
      } else if (saved != null) {
        _notifyFailure(ApplePurchaseFailure.payment);
      }
    });
    if (_activeOrder == orderId) {
      _activeOrder = null;
      if (_current) _notifyObserver(changed);
    }
  }

  /// 当前收据验单流程仅支持 StoreKit 1，订单号不能为空。
  Future<void> buy(String orderId, String productId) async {
    if (!_current || busy) return;
    if (orderId.trim().isEmpty) {
      _notifyFailure(ApplePurchaseFailure.payment);
      return;
    }
    final activity = _orders.putIfAbsent(orderId, _OrderWork.new);
    if (activity.buying || activity.received) return;
    activity.buying = true;
    _displayOrder = orderId;
    _activeOrder = orderId;
    try {
      _notifyObserver(changed);
      await _registered;
      final prefs = await SharedPreferences.getInstance();
      if (!_current) return;
      final key = '$_orderPrefix$orderId';

      if (activity.received) return;
      bool hasSavedReceipt() =>
          _pending.containsKey(orderId) || prefs.get(key) is List;
      if (hasSavedReceipt()) {
        return await _resumeReceipt(prefs, orderId, productId, activity);
      }
      if (prefs.get(_ownerKey(orderId)) == true) {
        _activeOrder = null;
        _notifyObserver(changed);
        if (_current) _notifyFailure(ApplePurchaseFailure.awaitingConfirmation);
        return;
      }
      if (prefs.containsKey(key) || prefs.get(scope) == orderId) {
        _activeOrder = null;
        _notifyObserver(changed);
        if (_current) _notifyFailure(ApplePurchaseFailure.awaitingConfirmation);
        return;
      }
      if (!await store.isAvailable()) throw StateError('StoreKit unavailable');
      final result = await store.queryProductDetails({productId});
      if (!_current || activity.received || _activeOrder != orderId) return;
      final product =
          result.productDetails.singleWhere((p) => p.id == productId);
      if (product is! AppStoreProductDetails) {
        throw UnsupportedError('ApplePurchaseSession requires StoreKit 1');
      }
      if (hasSavedReceipt()) {
        return await _resumeReceipt(prefs, orderId, productId, activity);
      }
      final owner = prefs.get(_ownerKey(orderId));
      if (owner == true) {
        _activeOrder = null;
        _notifyObserver(changed);
        if (_current) _notifyFailure(ApplePurchaseFailure.awaitingConfirmation);
        return;
      }
      if (owner is String && owner != scope) {
        throw StateError('Order already used');
      }
      await _rememberOwner(prefs, orderId);
      if (!_current || activity.received || _activeOrder != orderId) return;
      // 先持久化，再拉起支付。不同订单互不覆盖。
      if (!await prefs.setString(key, productId)) {
        throw StateError('Could not persist App Store order');
      }
      if (activity.received) return;
      if (!_current || _activeOrder != orderId) {
        if (prefs.get(key) == productId) await prefs.remove(key);
        return;
      }
      if (prefs.get(_ownerKey(orderId)) != scope || prefs.get(key) != productId) {
        throw StateError('Order changed during checkout');
      }
      final token = const Uuid().v4();
      if (!await prefs.setString(_tokenKey(token), orderId)) {
        await prefs.remove(key);
        throw StateError('Could not persist App Store token');
      }
      if (activity.received) return;
      if (!_current || _activeOrder != orderId) {
        if (prefs.get(key) == productId) await prefs.remove(key);
        return;
      }
      _submitted.add(orderId);
      bool started;
      try {
        started = await store.buyConsumable(purchaseParam: PurchaseParam(
            productDetails: product, applicationUserName: token));
      } on PlatformException catch (error) {
        if (error.code != 'storekit_duplicate_product_object') rethrow;
        started = false; // StoreKit explicitly refused to add this payment.
      }
      if (!started) {
        if (!activity.received && prefs.get(key) == productId) {
          await prefs.remove(key);
          await prefs.remove(_tokenKey(token));
        }
        throw StateError('StoreKit rejected purchase');
      }
    } catch (error, stack) {
      if (activity.received || _activeOrder != orderId) return;
      _submitted.remove(orderId);
      log('Unable to start App Store purchase',
          name: 'pay_kit', error: error, stackTrace: stack);
      if (_activeOrder == orderId) _activeOrder = null;
      if (_current) {
        _notifyObserver(changed);
        _notifyFailure(ApplePurchaseFailure.payment);
      }
    } finally {
      activity.buying = false;
      _release(orderId, activity);
      if (activity.received && _activeOrder == orderId) {
        _activeOrder = null;
        if (_current) _notifyObserver(changed);
      }
    }
  }

  Future<void> retry() async {
    final pending = _pending.entries.toList();
    if (pending.isEmpty) {
      await _recovery;
      return;
    }
    await Future.wait([
      for (final entry in pending)
        _schedule(entry.key, () async {
          if (_pending[entry.key] == entry.value) {
            await _deliver(entry.value, entry.key);
          }
        }).catchError((Object error) => _reportFailure(error, entry.key)),
    ]);
  }

  Future<void> _deliver(AppStorePurchaseDetails purchase, String order) async {
    final prefs = await SharedPreferences.getInstance();
    final key = '$_orderPrefix$order';
    if (prefs.get(_ownerKey(order)) == true) {
      final stale = _pending.remove(order);
      _submitted.remove(order);
      if (stale != null && _current) _notifyObserver(changed);
      return;
    }
    final record = prefs.get(key);
    final legacy = prefs.get(scope) == order;
    if (!purchase.paid) {
      await _finishUnpaid(prefs, store, scope, purchase, order);
      return;
    }
    if (record == null && !legacy) return;
    final recipient = _recipient(store, scope, order);
    if (recipient != null && recipient != this &&
        (recipient._submitted.contains(order) || recipient._pending.containsKey(order))) {
      // Its own stream listener handles delivery. Persist before yielding so a
      // page closed in the meantime can recover on its next visit.
      await _retainOwnedPurchase(prefs, purchase, order, scope: scope);
      return;
    }
    if (purchase.paid &&
        record is! List &&
        record != 'verified' &&
        (record == purchase.productID || legacy)) {
      try {
        if (purchase.verificationData.serverVerificationData.isEmpty ||
            !await prefs.setStringList(
                key, purchase.receiptRecord('pending'))) {
          throw StateError('Could not persist App Store receipt');
        }
      } catch (_) {
        _pending[order] = purchase;
        if (_activeOrder == order) _activeOrder = null;
        if (_current) {
          _notifyObserver(changed);
          if (_canNotifyOrder(order)) _notifyFailure(ApplePurchaseFailure.verification);
        }
        return;
      }
    }
    await _handle(purchase, order);
  }

  Future<void> _handle(AppStorePurchaseDetails purchase, String order) async {
    final recipient = _recipient(store, scope, order);
    if (!_current) {
      if (recipient != null) await recipient._handle(purchase, order);
      return;
    }
    // Startup recovery also respects the live checkout that submitted the order.
    if (recipient != null && recipient != this && recipient._submitted.contains(order)) {
      await recipient._handle(purchase, order);
      return;
    }
    // A historical receipt may be verified while this page is buying another
    // order. Its untagged UI callbacks must not be delivered to that checkout.
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!_current) return;
      final owner = prefs.get(_ownerKey(order));
      if (owner != null && owner != scope) return;
      final key = '$scope/order/$order';
      final record = prefs.get(key);
      final saved = record is List ? prefs.getStringList(key) : null;
      final marker = saved == null ? record : saved.first;
      final legacy = prefs.get(scope) == order;
      if (marker != purchase.productID && marker != 'verified' && !legacy) {
        return;
      }
      final paid = purchase.paid;
      if (saved != null && (!paid ||
          saved.length != 4 ||
          saved[0] != purchase.productID ||
          saved[1].isEmpty ||
          saved[1] != purchase.purchaseID)) {
        // A terminal event from another attempt cannot consume the saved receipt.
        if (_canNotifyOrder(order)) _notifyFailure(ApplePurchaseFailure.verification);
        return;
      }
      if (paid) {
        final transaction = purchase.purchaseID;
        if (transaction != null && transaction.isNotEmpty) {
          await _bindTransaction(prefs, transaction, scope, order);
          // A later StoreKit update can supply the token missing in its first
          // delivery. Remove the orphan only after the order owns a saved copy.
          if (saved != null) {
            final key = '$_unmatched${Uri.encodeComponent(transaction)}';
            if (prefs.containsKey(key)) await prefs.remove(key);
          }
        }
        var receipt = purchase.verificationData.serverVerificationData;
        if (receipt.isEmpty && saved != null) receipt = saved[2];
        _pending[order] = purchase;
        // A legacy string marker alone cannot identify a verified transaction.
        if (saved?.last != 'verified') {
          if (receipt.isEmpty || !await verify(order, receipt)) {
            throw StateError('Receipt verification failed');
          }
          if (!await prefs.setStringList(
              key, purchase.receiptRecord('verified', receipt: receipt))) {
            throw StateError('Could not persist verified order');
          }
        }
      }
      if (purchase.pendingCompletePurchase) {
        await store.completePurchase(purchase);
      }
      await _closeOrder(prefs, store, scope, order);
      _pending.remove(order);
      _submitted.remove(order);
      if (_canNotifyOrder(order)) _notifyObserver(onSuccess);
    } catch (_) {
      if (_canNotifyOrder(order)) {
        _notifyFailure(_pending.containsKey(order)
            ? ApplePurchaseFailure.verification
            : ApplePurchaseFailure.payment);
      }
    } finally {
      if (_activeOrder == order) _activeOrder = null;
      if (_current) _notifyObserver(changed);
    }
  }

  void dispose() {
    _closed = true;
    _listeners.remove(this);
    unawaited(_subscription?.cancel());
  }
}
