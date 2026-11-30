import 'dart:async';
import 'dart:developer' show log;

import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

typedef LegacyPurchaseFilter =
    Future<List<PurchaseDetails>> Function(
      List<PurchaseDetails>, {
      Iterable<String> legacyScopes,
      InAppPurchase? store,
    });

/// A legacy callback has no order argument. Keep its UI lock attached to the
/// submitting instance and dispatch a legacy transaction to just one listener.
class LegacyAppleCheckout {
  LegacyAppleCheckout(this.store, this.onReleased);

  final InAppPurchase store;
  final void Function() onReleased;
  static final _streams = Map<InAppPurchase, _LegacyStream>.identity();
  _LegacyStream? _stream;
  String? _order;
  Set<String> _scopes = {};
  Future<void> Function(PurchaseDetails)? _receive;
  void Function()? _onStreamError;

  bool get busy => _order != null;
  bool get listening => _stream != null;
  bool owns(String order) => _order == order;

  bool matches(String reference) =>
      owns(reference) ||
      (Uuid.isValidUUID(fromString: reference) &&
          _order?.toLowerCase() == reference.toLowerCase());

  static String? referenceOf(PurchaseDetails purchase) {
    if (purchase is! AppStorePurchaseDetails) return null;
    final transaction = purchase.skPaymentTransaction;
    final direct = transaction.payment.applicationUsername;
    if (direct != null && direct.isNotEmpty) return direct;
    final original = transaction.originalTransaction?.payment.applicationUsername;
    return original == null || original.isEmpty ? null : original;
  }

  bool begin(String order) {
    if (busy || (_stream?.pages.any((page) => page.matches(order)) ?? false)) {
      return false;
    }
    _order = order;
    return true;
  }

  void release() {
    if (!busy) return;
    _order = null;
    onReleased();
    _stream?.drain();
  }

  static void close(InAppPurchase store, String order) {
    final stream = _streams[store];
    if (stream == null) return;
    for (final page in stream.pages.toList()) {
      if (page.matches(order)) page.release();
    }
  }

  static Iterable<String> scopesFor(InAppPurchase store) =>
      _streams[store]?.pages.expand((page) => page._scopes).toSet() ?? const {};

  static String _uuidKey(String uuid) =>
      'pay_kit/apple/legacy-uuid/${uuid.toLowerCase()}';

  static String? uuidOrder(SharedPreferences prefs, String uuid) =>
      prefs.getString(_uuidKey(uuid));

  static Future<void> remember(String order) async {
    if (!Uuid.isValidUUID(fromString: order)) return;
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(_uuidKey(order), order)) {
      throw StateError('Could not record legacy UUID order');
    }
  }

  static Future<void> forgetRejected(String order) async {
    if (!Uuid.isValidUUID(fromString: order)) return;
    final prefs = await SharedPreferences.getInstance();
    if (uuidOrder(prefs, order) == order) await prefs.remove(_uuidKey(order));
  }

  // A legacy receipt callback confirms delivery when it returns. Remember
  // that separately from StoreKit completion, which can fail and be retried.
  static String _deliveryKey(String transaction) =>
      'pay_kit/apple/legacy-delivery/${Uri.encodeComponent(transaction)}';

  static bool? deliveryState(SharedPreferences prefs, String transaction) =>
      prefs.getBool(_deliveryKey(transaction));

  Future<void> deliverPaid(AppStorePurchaseDetails purchase,
      Future<void> Function(String receipt)? deliver) async {
    final id = purchase.purchaseID;
    if (id == null || id.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final key = _deliveryKey(id);
    final completed = deliveryState(prefs, id);
    if (completed == true) return;
    if (completed == null) {
      final receipt = purchase.verificationData.serverVerificationData;
      if (deliver == null || receipt.isEmpty) return;
      await deliver(receipt);
      if (!await prefs.setBool(key, false)) throw StateError('Could not record receipt delivery');
    }
    await finishDelivered(store, purchase);
  }

  static final _finishing = <(InAppPurchase, String), Future<void>>{};

  static Future<void> finishDelivered(InAppPurchase store, AppStorePurchaseDetails purchase) {
    final transaction = purchase.purchaseID!;
    final key = (store, transaction);
    return _finishing.putIfAbsent(key, () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (deliveryState(prefs, transaction) != false) return;
        if (purchase.pendingCompletePurchase) await store.completePurchase(purchase);
        if (!await prefs.setBool(_deliveryKey(transaction), true)) {
          throw StateError('Could not record StoreKit completion');
        }
      } finally {
        _finishing.remove(key);
      }
    });
  }

  void listen(
    Iterable<String> scopes,
    LegacyPurchaseFilter filter,
    Future<void> Function(PurchaseDetails) receive,
    void Function() onError,
  ) {
    final stream = _streams.putIfAbsent(
      store,
      () => _LegacyStream(store, filter),
    );
    _stream = stream;
    _scopes = Set.of(scopes);
    _receive = receive;
    _onStreamError = onError;
    stream.pages.add(this);
    stream.listen();
    stream.drain();
  }

  void dispose() {
    final stream = _stream;
    _stream = null;
    _receive = null;
    _onStreamError = null;
    release();
    if (stream == null) return;
    stream.pages.remove(this);
    if (stream.pages.isEmpty) {
      _streams.remove(store);
      unawaited(stream.subscription?.cancel());
    } else {
      stream.drain();
    }
  }
}

class _LegacyStream {
  _LegacyStream(this.store, this.filter);

  final InAppPurchase store;
  final LegacyPurchaseFilter filter;
  final pages = <LegacyAppleCheckout>{};
  StreamSubscription<List<PurchaseDetails>>? subscription;
  final _queued = <Object, PurchaseDetails>{};
  final _delivering = <Object>{};
  bool _done = false;
  bool _drainScheduled = false;
  int _classifying = 0;

  void _finishStream() {
    if (!_done || _drainScheduled || _classifying != 0 || _delivering.isNotEmpty) return;
    for (final page in pages.toList()) {
      page.dispose();
    }
  }

  void listen() {
    subscription ??= store.purchaseStream.listen(
      (batch) async {
        _classifying++;
        try {
          final routed = await filter(
            batch,
            legacyScopes: LegacyAppleCheckout.scopesFor(store),
            store: store,
          );
          if (pages.isEmpty) return;
          for (final purchase in routed) {
            if (purchase.status == PurchaseStatus.pending) continue;
            final key = purchase.purchaseID ?? purchase;
            if (!_delivering.contains(key)) _queued[key] = purchase;
          }
          drain();
        } catch (error, stack) {
          log(
            'Could not route legacy App Store transactions',
            name: 'pay_kit',
            error: error,
            stackTrace: stack,
          );
        } finally {
          _classifying--;
          _finishStream();
        }
      },
      onError: (Object error) {
        for (final page in pages.toList()) {
          page.release();
          page._onStreamError?.call();
        }
      },
      onDone: () {
        _done = true;
        _finishStream();
      },
    );
  }

  void drain() {
    if (_drainScheduled) return;
    _drainScheduled = true;
    scheduleMicrotask(() {
      _drainScheduled = false;
      _dispatchAvailable();
      _finishStream();
    });
  }

  void _dispatchAvailable() {
    for (final entry in _queued.entries.toList()) {
      final purchase = entry.value;
      final raw = LegacyAppleCheckout.referenceOf(purchase);
      LegacyAppleCheckout? recipient;
      for (final page in pages) {
        if (raw != null && page.matches(raw)) {
          recipient = page;
          break;
        }
        if (raw != null && !page.busy) recipient ??= page;
      }
      // Unattributed unpaid terminal events can finish without a UI recipient.
      final unpaid =
          purchase.status == PurchaseStatus.error ||
          purchase.status == PurchaseStatus.canceled;
      if (recipient == null && !unpaid) continue;
      _queued.remove(entry.key);
      _delivering.add(entry.key);
      unawaited(_deliver(entry.key, purchase, recipient));
    }
  }

  Future<void> _deliver(
    Object key,
    PurchaseDetails purchase,
    LegacyAppleCheckout? recipient,
  ) async {
    try {
      if (recipient == null) {
        if (purchase.pendingCompletePurchase) {
          await store.completePurchase(purchase);
        }
      } else {
        await recipient._receive!(purchase);
      }
    } catch (error, stack) {
      log(
        'Legacy App Store transaction remains unfinished',
        name: 'pay_kit',
        error: error,
        stackTrace: stack,
      );
    } finally {
      _delivering.remove(key);
      _finishStream();
    }
  }
}
