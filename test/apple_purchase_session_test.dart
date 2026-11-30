import 'dart:async';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import 'package:pay_kit/pay_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_wrappers.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StoreKit2Product extends Fake implements AppStoreProduct2Details {
  @override
  String get id => '17';
}

class _Store extends Fake implements InAppPurchase {
  _Store({bool sync = false})
      : events = StreamController<List<PurchaseDetails>>.broadcast(sync: sync);
  final StreamController<List<PurchaseDetails>> events;
  bool failNextCompletion = false;
  String? rejectNext;
  final finished = <PurchaseDetails>[];
  ProductDetails product = AppStoreProductDetails.fromSKProduct(SKProductWrapper(
      productIdentifier: '17',
      localizedTitle: '',
      localizedDescription: '',
      price: '1',
      priceLocale: SKPriceLocaleWrapper(
          currencyCode: 'CNY', currencySymbol: '¥', countryCode: 'CN')));
  final requested = <PurchaseParam>[];
  Completer<ProductDetailsResponse>? lookup;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async =>
      lookup?.future ??
      Future.value(
          ProductDetailsResponse(productDetails: [product], notFoundIDs: []));
  @override
  Future<bool> buyConsumable(
      {required PurchaseParam purchaseParam, bool autoConsume = true}) async {
    requested.add(purchaseParam);
    final code = rejectNext;
    rejectNext = null;
    if (code != null) throw PlatformException(code: code);
    return true;
  }

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => events.stream;
  @override
  Future<void> completePurchase(PurchaseDetails purchase) async {
    if (failNextCompletion) {
      failNextCompletion = false;
      throw StateError('StoreKit completion failed');
    }
    finished.add(purchase);
  }
}

AppStorePurchaseDetails _purchase(String? order) =>
    AppStorePurchaseDetails.fromSKTransaction(
        SKPaymentTransactionWrapper(
          payment: SKPaymentWrapper(
              productIdentifier: '17', applicationUsername: order),
          transactionIdentifier: 'transaction-$order',
          transactionState: SKPaymentTransactionStateWrapper.purchased,
        ),
        'receipt-for-$order');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const scope = 'test-user-dog';
  late _Store store;
  late ApplePurchaseSession apple;
  late List<String> checked;
  var accept = true;
  setUp(() {
    SharedPreferences.setMockInitialValues({
      scope: 'legacy',
      '$scope/order/old': '17',
      '$scope/order/new': '17',
    });
    store = _Store();
    checked = [];
    accept = true;
    apple = ApplePurchaseSession(scope, () => true, (id, receipt) async {
      checked.add('$id:$receipt');
      return accept;
    }, () {}, (_) {}, () {}, store: store)
      ..listen();
  });
  Future<void> expectOrder(PurchaseParam request, String order) async {
    final token = request.applicationUserName!;
    expect(Uuid.isValidUUID(fromString: token), isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('pay_kit/apple/token/$token'), order);
  }
  Future<void> finishDelivery() async {
    await store.events.close();
    // 事件流关闭后，模拟支付队列仍有异步写入和验单回调。
    await pumpEventQueue();
  }

  tearDown(() async {
    apple.dispose();
    await store.events.close();
  });
  for (final differentTransaction in [false, true]) {
    test('打开页面时收到空收据（交易号不同 $differentTransaction）', () async {
      await pumpEventQueue();
      apple.dispose();
      await store.events.close();
      store = _Store(sync: true);
      final prefs = await SharedPreferences.getInstance();
      const key = '$scope/order/old';
      final record = [
        '17', differentTransaction ? 'other-tx' : 'transaction-old',
        'saved-receipt', differentTransaction ? 'verified' : 'pending'
      ];
      await prefs.setStringList(key, record);
      apple = ApplePurchaseSession(scope, () => true, (order, receipt) async {
        checked.add('$order:$receipt');
        return true;
      }, () {}, (_) {}, () {}, store: store)..listen();
      final empty = AppStorePurchaseDetails.fromSKTransaction(
          _purchase('old').skPaymentTransaction, '');
      store.events.add([empty]);
      await pumpEventQueue();
      if (differentTransaction) {
        expect(checked, isEmpty);
        expect(store.finished.single.purchaseID, 'other-tx');
        expect(prefs.containsKey(key), isFalse);
      } else {
        expect(checked, ['old:saved-receipt']);
        expect(store.finished, [empty]);
        expect(prefs.containsKey(key), isFalse);
      }
    });
  }

  test('空订单号在进入忙碌状态前报错，下一次购买可正常发起', () async {
    apple.dispose();
    final failures = <ApplePurchaseFailure>[];
    final states = <bool>[];
    apple = ApplePurchaseSession(scope, () => true, (_, __) async => true,
        () {}, failures.add, () => states.add(apple.busy), store: store);
    for (final id in ['', '   ']) {
      await apple.buy(id, '17');
      expect(apple.busy, isFalse);
    }
    expect(states, isEmpty);
    expect(failures, List.filled(2, ApplePurchaseFailure.payment));
    expect(store.requested, isEmpty);
    await apple.buy('valid', '17');
    await expectOrder(store.requested.single, 'valid');
  });

  test('StoreKit 2 在写订单和拉起支付前失败，并释放购买状态', () async {
    apple.dispose();
    final failures = <ApplePurchaseFailure>[];
    apple = ApplePurchaseSession(scope, () => true, (_, __) async => true,
        () {}, failures.add, () {}, store: store);
    final supported = store.product;
    store.product = _StoreKit2Product();
    await apple.buy('sk2', '17');
    expect(failures, [ApplePurchaseFailure.payment]);
    expect(apple.busy, isFalse);
    expect(store.requested, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('$scope/order/sk2'), isFalse);
    expect(prefs.containsKey('pay_kit/apple/owner/sk2'), isFalse);
    store.product = supported;
    await apple.buy('sk1', '17');
    await expectOrder(store.requested.single, 'sk1');
  });

  test('发起支付使用原订单，等待回调期间忽略第二次购买', () async {
    await apple.buy('created', '17');
    await apple.buy('second', '17');
    await expectOrder(store.requested.single, 'created');
    expect(
        (await SharedPreferences.getInstance())
            .getString('$scope/order/created'),
        '17');
    store.events.add([_purchase('created')]);
    await finishDelivery();
    expect(checked, ['created:receipt-for-created']);
    expect(apple.busy, isFalse);
  });
  test('同一订单再次购买只补验已有收据', () async {
    accept = false;
    await apple.buy('repeat', '17');
    store.events.add([_purchase('repeat')]);
    await pumpEventQueue();
    accept = true;
    await apple.buy('repeat', '17');
    expect(store.requested, hasLength(1));
    expect(store.finished.single.purchaseID, 'transaction-repeat');
    expect(checked, List.filled(2, 'repeat:receipt-for-repeat'));
    expect(apple.busy, isFalse);
  });

  test('查询商品期间原订单收到收据，查询结束后不会重新下单', () async {
    accept = false;
    store.lookup = Completer<ProductDetailsResponse>();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$scope/order/old');
    final buying = apple.buy('old', '17');
    await pumpEventQueue();
    await prefs.setString('$scope/order/old', '17');
    store.events.add([_purchase('old')]);
    await pumpEventQueue();
    store.lookup!.complete(ProductDetailsResponse(
        productDetails: [store.product], notFoundIDs: []));
    await buying;
    expect(store.requested, isEmpty);
    expect(apple.hasPending, isTrue);
    expect((await SharedPreferences.getInstance()).getStringList('$scope/order/old')![2],
        'receipt-for-old');
  });

  for (final queryFails in [false, true]) {
    test('旧交易成功后商品查询结束，只通知一次成功（查询失败 $queryFails）', () async {
      apple.dispose();
      final outcomes = <String>[];
      apple = ApplePurchaseSession(scope, () => true, (_, __) async => true,
          () => outcomes.add('success'), (f) => outcomes.add(f.name), () {},
          store: store)..listen();
      store.lookup = Completer<ProductDetailsResponse>();
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('$scope/order/old');
      final buying = apple.buy('old', '17');
      await pumpEventQueue();
      await prefs.setString('$scope/order/old', '17');
      store.events.add([_purchase('old')]);
      await pumpEventQueue();
      if (queryFails) {
        store.lookup!.completeError(StateError('lookup failed'));
      } else {
        store.lookup!.complete(ProductDetailsResponse(
            productDetails: [store.product], notFoundIDs: []));
      }
      await buying;
      expect(outcomes, ['success']);
      expect(store.requested, isEmpty);
      expect(apple.busy, isFalse);
    });
  }

  for (final callbackFirst in [false, true]) {
    test('付款回调等待其他订单验单时禁止同单下单（回调先到 $callbackFirst）', () async {
      apple.dispose();
      final gate = Completer<bool>();
      final failures = <ApplePurchaseFailure>[];
      apple = ApplePurchaseSession(scope, () => true, (id, _) async {
        checked.add(id);
        return id == 'new' ? await gate.future : true;
      }, () {}, failures.add, () {}, store: store)..listen();
      store.events.add([_purchase('new')]);
      await pumpEventQueue();
      expect(checked, ['new']);
      store.lookup = Completer<ProductDetailsResponse>();
      if (callbackFirst) {
        store.events.add([_purchase('old')]);
        await pumpEventQueue();
      }
      final buying = apple.buy('old', '17');
      await pumpEventQueue();
      if (!callbackFirst) {
        store.events.add([_purchase('old')]);
        await pumpEventQueue();
      }
      store.lookup!.complete(ProductDetailsResponse(
          productDetails: [store.product], notFoundIDs: []));
      await buying;
      expect(store.requested, isEmpty);
      expect(failures, [ApplePurchaseFailure.awaitingConfirmation]);
      gate.complete(true);
      await pumpEventQueue();
      expect(checked, ['new', 'old']);
      expect(store.finished, hasLength(2));
      expect(apple.busy, isFalse);
    });
  }

  for (final keepPage in [false, true]) {
    for (final status in [PurchaseStatus.error, PurchaseStatus.canceled]) {
      test('页面保留=$keepPage，旧入口先监听时仅完成一次 ${status.name}', () async {
        apple.dispose();
        final legacy = BuyEngine(store: store)..initialize((_) => fail('未付款'));
        final failures = <ApplePurchaseFailure>[];
        apple = ApplePurchaseSession(scope, () => true, (_, __) async => fail('未付款'),
            () {}, failures.add, () {}, store: store)..listen();
        await apple.buy('in-flight', '17');
        final pageB = ApplePurchaseSession(scope, () => true, (_, __) async => true,
            () {}, failures.add, () {}, store: store)..listen();
        await pageB.buy('in-flight', '17');
        expect(store.requested, hasLength(1));
        expect(failures, [ApplePurchaseFailure.awaitingConfirmation]);
        pageB.dispose();
        if (!keepPage) apple.dispose();
        final event = _purchase('in-flight')..status = status;
        store.events.add([event]);
        await pumpEventQueue();
        store.events.add([event]);
        await pumpEventQueue();
        expect(store.finished, [event]);
        expect(failures, [
          ApplePurchaseFailure.awaitingConfirmation,
          if (keepPage) status == PurchaseStatus.error
              ? ApplePurchaseFailure.payment : ApplePurchaseFailure.cancelled,
        ]);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey('$scope/order/in-flight'), isFalse);
        expect(prefs.get('pay_kit/apple/owner/in-flight'), scope);
        legacy.dispose();
      });
    }
  }
  test('旧入口收到归属收据后立即重开原会话，不再次支付', () async {
    await pumpEventQueue();
    apple.dispose();
    final gate = Completer<bool>();
    final other = ApplePurchaseSession('other', () => true,
        (_, __) => gate.future, () {}, (_) {}, () {}, store: store)..listen();
    final legacy = BuyEngine(store: store)..initialize((_) => fail('错误的旧回调'));
    try {
      await other.buy('block', '17');
      store.events.add([_purchase('block')]);
      await pumpEventQueue();
      other.dispose();
      store.events.add([_purchase('old')]);
      await Future<void>.delayed(Duration.zero);
      apple = ApplePurchaseSession(scope, () => true, (id, _) async {
        checked.add(id);
        return true;
      }, () {}, (_) => fail('原交易恢复失败'), () {}, store: store)..listen();
      await apple.buy('old', '17');
      await apple.retry();
      expect(checked, ['old']);
      await expectOrder(store.requested.single, 'block');
      expect(store.finished.single.purchaseID, 'transaction-old');
    } finally {
      gate.complete(true);
      await pumpEventQueue();
      other.dispose();
      legacy.dispose();
    }
  });

  test('同批 B 仍在验单，A 失败后可以独立补验完成', () async {
    await pumpEventQueue();
    apple.dispose();
    final gate = Completer<bool>();
    apple = ApplePurchaseSession(scope, () => true, (id, _) async {
      checked.add(id);
      return id == 'new' ? await gate.future : accept;
    }, () {}, (_) {}, () {}, store: store)..listen();
    accept = false;
    store.events.add([_purchase('old'), _purchase('new')]);
    await pumpEventQueue();
    try {
      accept = true;
      await apple.buy('old', '17').timeout(const Duration(seconds: 2));
      expect(checked.where((id) => id == 'old'), hasLength(2));
      expect(store.finished.single.purchaseID, 'transaction-old');
      expect(store.requested, isEmpty);
    } finally {
      gate.complete(true);
      await pumpEventQueue();
    }
  });

  test('查询商品期间退出，不再发起购买', () async {
    store.lookup = Completer<ProductDetailsResponse>();
    final buying = apple.buy('closed', '17');
    await Future<void>.delayed(Duration.zero);
    apple.dispose();
    store.lookup!.complete(ProductDetailsResponse(
        productDetails: [store.product], notFoundIDs: []));
    await buying;
    expect(store.requested, isEmpty);
    expect(store.events.hasListener, isFalse);
  });
  test('延迟交易绑定原订单，未知交易不会占用新订单', () async {
    store.events.add([
      _purchase(null),
      _purchase('other'),
      _purchase('old'),
      _purchase('legacy')
    ]);
    await finishDelivery();
    expect(checked, ['old:receipt-for-old', 'legacy:receipt-for-legacy']);
    expect(store.finished, hasLength(2));
    expect(
        (await SharedPreferences.getInstance()).getString('$scope/order/new'),
        '17');
  });
  test('验单失败保留交易，重试成功后才通知 StoreKit 完成', () async {
    accept = false;
    store.events.add([_purchase('new')]);
    await finishDelivery();
    expect(store.finished, isEmpty);
    expect(apple.hasPending, isTrue);
    accept = true;
    await apple.retry();
    expect(store.finished, hasLength(1));
    expect(apple.hasPending, isFalse);
  });
  test('验单失败退出后，重新进入按原订单补验，无需 StoreKit 重发', () async {
    accept = false;
    store.events.add([_purchase('new')]);
    await finishDelivery();
    apple.dispose();
    final recovered = Completer<void>();
    store = _Store();
    apple = ApplePurchaseSession(scope, () => true, (id, receipt) async {
      checked.add('$id:$receipt');
      return true;
    }, recovered.complete, (_) => fail('补验失败'), () {}, store: store)
      ..listen();
    await recovered.future;
    expect(checked, ['new:receipt-for-new', 'new:receipt-for-new']);
    expect(store.finished.single.purchaseID, 'transaction-new');
    expect(
        (await SharedPreferences.getInstance()).containsKey('$scope/order/new'),
        isFalse);
    store.events.add([_purchase('new')]);
    await finishDelivery();
    expect(checked, hasLength(2));
    expect(store.finished, hasLength(1));
  });
  for (final separate in [false, true]) {
    test('${separate ? '分批' : '同批'}第一笔验单时退出，重进后仍能补验第二笔', () async {
      apple.dispose();
      final started = Completer<void>();
      final firstResult = Completer<bool>();
      apple = ApplePurchaseSession(scope, () => true, (id, receipt) {
        checked.add('$id:$receipt');
        // 不同订单可以同时验单，页面退出时两笔都可能已交给服务端。
        if (!started.isCompleted) started.complete();
        return firstResult.future;
      }, () {}, (_) {}, () {}, store: store)
        ..listen();

      store.events.add([_purchase('old'), if (!separate) _purchase('new')]);
      await started.future;
      if (separate) {
        store.events.add([_purchase('new')]);
        await Future<void>.delayed(Duration.zero);
      }
      apple.dispose();
      firstResult.complete(true);

      apple = ApplePurchaseSession(scope, () => true, (id, receipt) async {
        checked.add('$id:$receipt');
        return true;
      }, () {}, (_) {}, () {}, store: store)
        ..listen();
      // 等待新页面初始化时已排入队列的补验，无需商店重发事件。
      await apple.retry();
      expect(checked, ['old:receipt-for-old', 'new:receipt-for-new']);
      expect(store.finished.map((p) => p.purchaseID),
          ['transaction-old', 'transaction-new']);
    });
  }
  test('验单成功但 StoreKit 完成失败，重进只补完成，不重复验单', () async {
    store.failNextCompletion = true;
    store.events.add([_purchase('new')]);
    await finishDelivery();
    expect(checked, ['new:receipt-for-new']);
    expect(store.finished, isEmpty);
    apple.dispose();
    store = _Store();
    apple = ApplePurchaseSession(scope, () => true, (id, receipt) async {
      checked.add('$id:$receipt');
      return true;
    }, () {}, (_) => fail('补完成失败'), () {}, store: store)
      ..listen();
    await apple.retry();
    expect(checked, ['new:receipt-for-new']);
    expect(store.finished.single.purchaseID, 'transaction-new');
    expect(
        (await SharedPreferences.getInstance()).containsKey('$scope/order/new'),
        isFalse);
  });
  for (final status in [PurchaseStatus.canceled, PurchaseStatus.error]) {
    test('收到 ${status.name} 后释放购买按钮且不验单', () async {
      await apple.buy('created', '17');
      final event = _purchase('created')..status = status;
      store.events.add([event]);
      await finishDelivery();
      expect(checked, isEmpty);
      expect(apple.busy, isFalse);
      expect(apple.hasPending, isFalse);
      expect(
          (await SharedPreferences.getInstance())
              .containsKey('$scope/order/created'),
          isFalse);
      await apple.buy('next', '17');
      await expectOrder(store.requested.last, 'next');
    });
  }
  test('升级后先打开旧入口，未登记的 1.3.0 订单回到原 scope 补验', () async {
    await pumpEventQueue();
    apple.dispose();
    final prefs = await SharedPreferences.getInstance();
    const oldScope = 'v130-user';
    await prefs.setString('$oldScope/order/late', '17');
    await prefs.setString('cart/order/late', '17');
    expect(prefs.containsKey('pay_kit/apple/owner/late'), isFalse);
    final legacy = BuyEngine(store: store)
      ..initialize(checked.add, legacyScopes: [oldScope]);
    store.events.add([_purchase('late'), _purchase('plain')]);
    await pumpEventQueue();
    legacy.dispose();
    expect(checked, ['receipt-for-plain']);
    expect(store.finished.map((p) => p.purchaseID), ['transaction-plain']);
    expect(prefs.get('cart/order/late'), '17');
    apple = ApplePurchaseSession(oldScope, () => true, (order, receipt) async {
      checked.add('$order:$receipt');
      return true;
    }, () {}, (_) => fail('原订单恢复失败'), () {}, store: store)..listen();
    await pumpEventQueue();
    expect(checked.last, 'late:receipt-for-late');
    expect(store.finished.last.purchaseID, 'transaction-late');
  });

  test('同订单的另一笔非空交易不能消费已验单记录', () async {
    store.failNextCompletion = true;
    store.events.add([_purchase('old')]);
    await pumpEventQueue();
    final prefs = await SharedPreferences.getInstance();
    final verified = prefs.getStringList('$scope/order/old');
    expect(verified?.last, 'verified');
    final different = AppStorePurchaseDetails.fromSKTransaction(
        SKPaymentTransactionWrapper(
          payment: const SKPaymentWrapper(
              productIdentifier: '17', applicationUsername: 'old'),
          transactionIdentifier: 'different-transaction',
          transactionState: SKPaymentTransactionStateWrapper.purchased,
        ), 'different-receipt');
    store.events.add([different]);
    await pumpEventQueue();
    expect(store.finished, isEmpty);
    expect(prefs.getStringList('$scope/order/old'), verified);
    await apple.retry();
    expect(checked, ['old:receipt-for-old']);
    expect(store.finished.single.purchaseID, 'transaction-old');
  });

  for (final status in [PurchaseStatus.canceled, PurchaseStatus.error]) {
    test('支付 ${status.name} 后同单可重试，旧回调不会终止新尝试', () async {
      PayKit.initialize(DefaultPayConfig());
      final engine = BuyEngine(store: store);
      var closed = 0;
      engine.initializeWithOrderId((_, __) async => true, scope: 'checkout',
          onOrderClosed: () => closed++);
      engine.buyProduct('17', 'cancelled-order');
      await pumpEventQueue();
      final first = _purchase(store.requested.single.applicationUserName)..status = status;
      store.events.add([first]);
      await pumpEventQueue();
      engine.buyProduct('17', 'cancelled-order');
      await pumpEventQueue();
      expect(closed, 0);
      expect(store.requested, hasLength(2));
      final second = store.requested.last.applicationUserName;
      expect(second, isNot(store.requested.first.applicationUserName));
      store.events.add([first]);
      await pumpEventQueue();
      expect(store.finished, [first]);
      final paid = _purchase(second);
      store.events.add([paid, paid]);
      await pumpEventQueue();
      expect(store.finished, [first, paid]);
      engine.dispose();
    });
  }

  test('旧入口重进后交付没有归属记录的付款', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    final first = BuyEngine(store: store)..initialize(checked.add);
    first.buyProduct('17', 'previous');
    await pumpEventQueue();
    first.dispose();
    final reopened = BuyEngine(store: store)..initialize(checked.add);
    store.events.add([_purchase('previous')]);
    await pumpEventQueue();
    expect(checked, ['receipt-for-previous']);
    expect(store.finished.single.purchaseID, 'transaction-previous');
    reopened.dispose();
  });

  test('新订单仍在验单时，同批旧订单能独立完成', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    final verification = Completer<bool>();
    final verifying = Completer<void>();
    final owner = BuyEngine(store: store);
    owner.initializeWithOrderId((receipt, order) {
      verifying.complete();
      return verification.future;
    }, scope: scope);
    final legacy = BuyEngine(store: store)..initialize(checked.add);
    owner.buyProduct('17', 'slow');
    await pumpEventQueue();
    store.events.add([_purchase('slow'), _purchase('previous')]);
    await verifying.future;
    try {
      await pumpEventQueue();
      expect(checked, ['receipt-for-previous']);
      expect(store.finished.single.purchaseID, 'transaction-previous');
    } finally {
      verification.complete(true);
      await pumpEventQueue();
      legacy.dispose();
      owner.dispose();
    }
  });

  for (final legacyFirst in [true, false]) {
    test('新旧入口同时监听只交付一次（旧入口先监听 $legacyFirst）', () async {
      apple.dispose();
      PayKit.initialize(DefaultPayConfig());
      final legacy = BuyEngine(store: store);
      final receipts = <String>[];
      if (legacyFirst) legacy.initialize(receipts.add);
      final owner = BuyEngine(store: store);
      owner.initializeWithOrderId((receipt, order) async {
        checked.add(order);
        return true;
      }, scope: scope);
      if (!legacyFirst) legacy.initialize(receipts.add);
      owner.buyProduct('17', 'owned');
      await pumpEventQueue();
      store.events.add([_purchase('owned'), _purchase('previous')]);
      await pumpEventQueue();
      // 苹果可能以不同的事件对象重发已经完成的交易。
      store.events.add([_purchase('owned')]);
      await pumpEventQueue();
      expect(checked, ['owned']);
      expect(receipts, ['receipt-for-previous']);
      expect(store.finished.map((p) => p.purchaseID),
          unorderedEquals(['transaction-owned', 'transaction-previous']));
      owner.dispose();
      legacy.dispose();
    });
  }

  test('旧入口支付同一商品时保留其他会话的延迟交易', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    final legacy = BuyEngine(store: store);
    final legacyReceipts = <String>[];
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('lastOrderId', 'legacy-current');
    legacy.initialize(legacyReceipts.add);
    legacy.buyProduct('17', 'legacy-current');
    await pumpEventQueue();
    store.events.add([_purchase('new'), _purchase('legacy-current')]);
    await pumpEventQueue();
    expect(legacyReceipts, ['receipt-for-legacy-current']);
    expect(store.finished.map((p) => p.purchaseID),
        ['transaction-legacy-current']);
    expect(prefs.containsKey('pay_kit/apple/receipt/legacy-current/17'), isFalse);
    legacy.dispose();
    apple = ApplePurchaseSession(scope, () => true, (order, receipt) async {
      checked.add('$order:$receipt');
      return true;
    }, () {}, (_) => fail('补验失败'), () {}, store: store)
      ..listen();
    await apple.retry();
    expect(checked, ['new:receipt-for-new']);
    expect(store.finished.last.purchaseID, 'transaction-new');
  });
  test('带订单号入口重进，迟到的旧收据不能算到新订单', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    final first = BuyEngine(store: store);
    first.initializeWithOrderId((_, __) async => fail('closed'), scope: scope);
    first.buyProduct('17', 'first');
    await pumpEventQueue();
    first.dispose();
    final reopened = BuyEngine(store: store);
    reopened.initializeWithOrderId((receipt, order) async {
      checked.add('$order:$receipt');
      return true;
    }, scope: scope);
    reopened.buyProduct('17', 'second');
    await pumpEventQueue();
    store.events
        .add([_purchase('first'), _purchase(null), _purchase('second')]);
    await pumpEventQueue();
    expect(checked, ['first:receipt-for-first', 'second:receipt-for-second']);
    expect(store.finished.map((p) => p.purchaseID),
        ['transaction-first', 'transaction-second']);
    reopened.dispose();
  });

  for (final legacy in [false, true]) {
    test('B 收到 A 的延迟收据，切回 A 自动补验（旧格式 $legacy）', () async {
      final id = legacy ? 'legacy' : 'for-A';
      if (!legacy) await apple.buy(id, '17');
      apple.dispose();
      final b = ApplePurchaseSession('B', () => true,
          (_, __) async => fail('wrong owner'), () {}, (_) {}, () {},
          store: store)
        ..listen();
      store.events.add([_purchase(id)]);
      await pumpEventQueue();
      expect(store.finished, isEmpty);
      b.dispose();
      apple = ApplePurchaseSession(scope, () => true, (order, receipt) async {
        checked.add('$order:$receipt');
        return true;
      }, () {}, (_) => fail('recovery failed'), () {}, store: store)
        ..listen();
      await apple.retry();
      expect(checked, ['$id:receipt-for-$id']);
      expect(store.finished.single.purchaseID, 'transaction-$id');
    });
  }

  test('验单返回 false 后留单，重试与苹果重发不会重复完成', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    final engine = BuyEngine(store: store);
    engine.initializeWithOrderId((receipt, order) async {
      checked.add(order);
      return accept;
    }, scope: scope);
    accept = false;
    engine.buyProduct('17', 'rejected');
    await pumpEventQueue();
    store.events.add([_purchase('rejected')]);
    await pumpEventQueue();
    expect(store.finished, isEmpty);
    expect(engine.hasPendingReceipts, isTrue);
    accept = true;
    store.events.add([_purchase('rejected')]);
    await engine.retryPendingReceipts();
    await pumpEventQueue();
    expect(checked, ['rejected', 'rejected']);
    expect(store.finished, hasLength(1));
    expect(store.requested, hasLength(1));
    engine.dispose();
  });

  test('跨会话收据不改写同名业务记录', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('cart/order/foreign', '17');
    store.events.add([_purchase('foreign')]);
    await pumpEventQueue();
    expect(prefs.get('cart/order/foreign'), '17');
    expect(checked, isEmpty);
    expect(store.finished, isEmpty);
  });

  test('新入口商品查询期间显示加载且重复点击不重复下单', () async {
    apple.dispose();
    final events = <String>[];
    PayKit.initialize(DefaultPayConfig(
      showLoadingHandler: () => events.add('show'),
      dismissLoadingHandler: () => events.add('dismiss'),
      messageResolver: (key) => key.name,
      showToastHandler: (msg, {isTip = false, lengthLong = false}) =>
          events.add(msg),
    ));
    final engine = BuyEngine(store: store);
    engine.initializeWithOrderId((_, __) async => true, scope: scope);
    store.lookup = Completer<ProductDetailsResponse>();
    engine.buyProduct('17', 'one');
    engine.buyProduct('17', 'two');
    expect(events, ['show', 'processing']);
    store.lookup!.complete(ProductDetailsResponse(
        productDetails: [store.product], notFoundIDs: []));
    await pumpEventQueue();
    await expectOrder(store.requested.single, 'one');
    store.events.add([_purchase('one')]);
    await pumpEventQueue();
    expect(events, ['show', 'processing', 'dismiss']);
    engine.dispose();
  });

  for (final leave in [false, true]) {
    test('同 scope 的新订单交给发起页，退出后由存活页面补验（退出=$leave）', () async {
      final outcomes = <String>[];
      final buyer = ApplePurchaseSession(scope, () => true, (order, _) async {
        outcomes.add('verify $order');
        return true;
      }, () => outcomes.add('success'), (_) => fail('unexpected failure'),
          () {}, store: store)..listen();
      addTearDown(buyer.dispose);
      await buyer.buy('fresh', '17');
      if (leave) buyer.dispose();
      store.events.add([_purchase('fresh')]);
      await pumpEventQueue();
      expect(store.finished, hasLength(1));
      expect(checked, leave ? ['fresh:receipt-for-fresh'] : isEmpty);
      expect(outcomes, leave ? isEmpty : ['verify fresh', 'success']);
      if (!leave) {
        expect(buyer.busy, isFalse);
        await buyer.buy('next', '17');
        expect(store.requested, hasLength(2));
      }
    });
  }

  for (final status in [PurchaseStatus.canceled, PurchaseStatus.error]) {
    test('未付款交易收尾失败释放当前页，重试仅收尾（${status.name}）', () async {
      apple.dispose();
      final failures = <ApplePurchaseFailure>[];
      apple = ApplePurchaseSession(scope, () => true, (_, __) async => fail('未付款'),
          () => fail('未付款'), failures.add, () {}, store: store)..listen();
      await apple.buy('fresh', '17');
      store.failNextCompletion = true;
      final event = _purchase('fresh')..status = status;
      store.events.add([event]);
      await pumpEventQueue();
      expect(apple.busy, isFalse);
      expect(apple.hasPending, isTrue);
      expect(store.finished, isEmpty);
      await apple.buy('next', '17');
      await apple.retry();
      expect(apple.busy, isTrue);
      expect(store.requested, hasLength(2));
      expect(store.finished, [event]);
      expect(apple.hasPending, isFalse);
      expect(failures, [status == PurchaseStatus.canceled
          ? ApplePurchaseFailure.cancelled : ApplePurchaseFailure.payment]);
    });
  }

  for (final accepted in [true, false]) {
    test('补验已退出页面的 A 不触发正在购买 B 的页面结果（验单=$accepted）', () async {
      await apple.buy('A', '17');
      apple.dispose();
      final results = <String>[];
      apple = ApplePurchaseSession(scope, () => true, (order, _) async {
        checked.add(order);
        return order == 'B' || accepted;
      }, () => results.add('success'), (failure) => results.add(failure.name),
          () {}, store: store)..listen();
      await apple.buy('B', '17');
      store.events.add([_purchase('A')]);
      await pumpEventQueue();
      expect(checked, ['A']);
      expect(results, isEmpty);
      expect(apple.busy, isTrue);
      expect(apple.hasPending, !accepted);
      store.events.add([_purchase('B')]);
      await pumpEventQueue();
      expect(checked, ['A', 'B']);
      expect(results, ['success']);
      expect(apple.busy, isFalse);
    });
  }

  for (final accepted in [false, true]) {
    test('历史补验跨过整笔新购买，结果仍然属于原订单（$accepted）', () async {
      apple.dispose();
      final gate = Completer<bool>();
      final results = <String>[];
      apple = ApplePurchaseSession(scope, () => true, (order, _) async {
        checked.add(order);
        return order == 'old' ? await gate.future : true;
      }, () => results.add('success'), (f) => results.add(f.name),
          () {}, store: store)..listen();
      store.events.add([_purchase('old')]);
      await pumpEventQueue();
      expect(checked, ['old']);
      await apple.buy('B', '17');
      store.events.add([_purchase('B')]);
      await pumpEventQueue();
      expect(results, ['success']);
      expect(apple.busy, isFalse);
      gate.complete(accepted);
      await pumpEventQueue();
      expect(results, ['success']);
      expect(apple.hasPending, !accepted);
      expect(store.finished.length, accepted ? 2 : 1);
    });
  }

  test('其他订单占用页面时也能重试历史取消交易，不提示该页面支付失败', () async {
    apple.dispose();
    final results = <String>[];
    apple = ApplePurchaseSession(scope, () => true, (_, __) async => true,
        () => results.add('success'), (f) => results.add(f.name), () {},
        store: store)..listen();
    await apple.buy('B', '17');
    store.failNextCompletion = true;
    final cancel = _purchase('old')..status = PurchaseStatus.canceled;
    store.events.add([cancel]);
    await pumpEventQueue();
    expect(apple.busy, isTrue);
    expect(apple.hasPending, isTrue);
    expect(results, isEmpty);
    await apple.retry();
    expect(store.finished, [cancel]);
    expect(apple.hasPending, isFalse);
    expect(apple.busy, isTrue);
    store.events.add([_purchase('B'), cancel]);
    await pumpEventQueue();
    expect(results, ['success']);
    expect(store.finished, hasLength(2));
  });

  test('UUID 重进仍能交给原订单；重发只完成一次', () async {
    await apple.buy('external-123', '17');
    final token = store.requested.single.applicationUserName!;
    apple.dispose();
    apple = ApplePurchaseSession(scope, () => true, (id, _) async {
      checked.add(id);
      return true;
    }, () {}, (_) {}, () {}, store: store)..listen();
    final legacyCalls = <String>[];
    final legacy = BuyEngine(store: store)..initialize(legacyCalls.add);
    addTearDown(legacy.dispose);
    store.events.add([_purchase(token.toUpperCase())]);
    await pumpEventQueue();
    store.events.add([_purchase(token)]);
    await pumpEventQueue();
    expect(checked, ['external-123']);
    expect(legacyCalls, isEmpty);
    expect(store.finished, hasLength(1));
  });

  test('未归属付款先保存，跨账号认领被拒，原账号对账后才可补验', () async {
    final legacyCalls = <String>[];
    final legacy = BuyEngine(store: store)..initialize(legacyCalls.add);
    addTearDown(legacy.dispose);
    await apple.buy('claimed', '17');
    store.events.add([_purchase(null)]);
    await pumpEventQueue();
    expect(legacyCalls, isEmpty);
    expect(checked, isEmpty);
    expect(store.finished, isEmpty);
    expect(apple.busy, isTrue);
    final receipt = (await ApplePurchaseSession.unassignedReceipts()).single;
    expect(receipt.productId, '17');
    final other = ApplePurchaseSession('B', () => true, (_, __) async => true,
        () {}, (_) {}, () {}, store: store)..listen();
    addTearDown(other.dispose);
    await expectLater(other.reconcileReceipt(receipt.transactionId, 'claimed'), throwsStateError);
    accept = false;
    await apple.reconcileReceipt(receipt.transactionId, 'claimed');
    expect(checked, ['claimed:receipt-for-null']);
    expect(store.finished, isEmpty);
    expect(apple.hasPending, isTrue);
    accept = true;
    await apple.retry();
    store.events.add([_purchase(null)]);
    await pumpEventQueue();
    expect(legacyCalls, isEmpty);
    expect(checked, List.filled(2, 'claimed:receipt-for-null'));
    expect(await ApplePurchaseSession.unassignedReceipts(), isEmpty);
    expect(store.finished, hasLength(1));
  });

  test('缺少标识再补发 UUID，只验原订单；另一笔同商品付款仍等待自己的结果', () async {
    await apple.buy('A', '17');
    final token = store.requested.single.applicationUserName!;
    apple.dispose();
    var alerts = 0;
    apple = ApplePurchaseSession(scope, () => true, (order, _) async {
      checked.add(order);
      return true;
    }, () {}, (_) => fail('不能把未知交易当成本页结果'), () {},
        store: store, onReconciliationNeeded: () => alerts++)..listen();
    await apple.buy('B', '17');
    AppStorePurchaseDetails event(String? reference) =>
        AppStorePurchaseDetails.fromSKTransaction(SKPaymentTransactionWrapper(
          payment: SKPaymentWrapper(productIdentifier: '17', applicationUsername: reference),
          transactionIdentifier: 'tx-A', transactionState: SKPaymentTransactionStateWrapper.purchased,
        ), 'receipt-A');
    store.events.add([event(null)]);
    await pumpEventQueue();
    expect(alerts, 1);
    expect(apple.busy, isTrue);
    store.events.add([event(token)]);
    await pumpEventQueue();
    store.events.add([event(null)]);
    await pumpEventQueue();
    expect(checked, ['A']);
    expect(store.finished, hasLength(1));
    expect(apple.busy, isTrue);
    expect(await ApplePurchaseSession.unassignedReceipts(), isEmpty);
    store.events.add([_purchase(store.requested.last.applicationUserName)]);
    await pumpEventQueue();
    expect(checked, ['A', 'B']);
    expect(apple.busy, isFalse);
  });

  test('同 scope 的另一页完成后，本页重试会清除过期待验状态', () async {
    accept = false;
    store.events.add([_purchase('old')]);
    await pumpEventQueue();
    expect(apple.hasPending, isTrue);
    final other = ApplePurchaseSession(scope, () => true, (_, __) async => true,
        () {}, (_) {}, () {}, store: store)..listen();
    addTearDown(other.dispose);
    await other.retry();
    expect(apple.hasPending, isFalse);
    await apple.retry();
    expect(apple.hasPending, isFalse);
    expect(checked, hasLength(1));
    expect(store.finished, hasLength(1));
  });

  for (final definitive in [true, false]) {
    test('入队异常按确定性决定能否重新提交（明确拒绝=$definitive）', () async {
      store.rejectNext = definitive ? 'storekit_duplicate_product_object' : 'channel-error';
      await apple.buy('fresh', '17');
      await apple.buy('fresh', '17');
      expect(store.requested, hasLength(definitive ? 2 : 1));
      expect(apple.busy, definitive);
    });
  }

  test('宿主成功通知抛错不会改写交易结果', () async {
    apple.dispose();
    final calls = <String>[];
    apple = ApplePurchaseSession(scope, () => true, (_, __) async => true, () {
      calls.add('success');
      throw StateError('page observer');
    }, (failure) => calls.add(failure.name), () {}, store: store)..listen();
    await apple.buy('fresh', '17');
    store.events.add([_purchase(store.requested.single.applicationUserName)]);
    await pumpEventQueue();
    expect(calls, ['success']);
    expect(store.finished, hasLength(1));
    expect(apple.busy, isFalse);
    expect(apple.hasPending, isFalse);
  });

  test('本地映射丢失的 UUID 付款先对账，旧监听不得提前结束交易', () async {
    PayKit.initialize(DefaultPayConfig());
    await apple.buy('account-order-A', '17');
    final token = store.requested.single.applicationUserName!;
    apple.dispose();
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();

    final legacyReceipts = <String>[];
    final legacy = BuyEngine(store: store)..initialize(legacyReceipts.add);
    addTearDown(legacy.dispose);
    final event = _purchase(token);
    store.events.add([event]);
    await pumpEventQueue();
    expect(legacyReceipts, isEmpty);
    expect(store.finished, isEmpty);
    final record = (await ApplePurchaseSession.unassignedReceipts()).single;
    expect(record.transactionId, event.purchaseID);

    apple = ApplePurchaseSession(scope, () => true, (order, receipt) async {
      checked.add('$order:$receipt');
      return true;
    }, () {}, (_) {}, () {}, store: store)..listen();
    await apple.reconcileReceipt(record.transactionId, 'account-order-A');
    store.events.add([_purchase(token)]);
    await pumpEventQueue();
    expect(checked, ['account-order-A:receipt-for-$token']);
    expect(legacyReceipts, isEmpty);
    expect(store.finished.map((p) => p.purchaseID), [record.transactionId]);
    expect(await ApplePurchaseSession.unassignedReceipts(), isEmpty);
  });

  test('有旧入口提交记录的 UUID 业务订单重开后仍走旧回调', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    const order = '6d74d500-d134-420f-a824-27af7c2c28b5';
    final first = BuyEngine(store: store)..initialize(checked.add);
    first.buyProduct('17', order);
    await pumpEventQueue();
    final reference = store.requested.single.applicationUserName;
    expect(reference, isNotNull);
    first.dispose();

    final reopened = BuyEngine(store: store)..initialize(checked.add);
    addTearDown(reopened.dispose);
    store.events.add([_purchase(reference)]);
    await pumpEventQueue();
    expect(checked, ['receipt-for-$reference']);
    expect(store.finished.single.purchaseID, 'transaction-$reference');
    expect(await ApplePurchaseSession.unassignedReceipts(), isEmpty);
  });

  test('历史 scope 已有的 UUID 业务订单可以由原会话恢复', () async {
    await pumpEventQueue();
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    const order = 'a8f635dc-a9b1-4f3c-a44b-b80729d6bff1';
    const historicalScope = 'historic-account';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$historicalScope/order/$order', '17');
    final legacyReceipts = <String>[];
    final legacy = BuyEngine(store: store)
      ..initialize(legacyReceipts.add, legacyScopes: [historicalScope]);
    addTearDown(legacy.dispose);
    store.events.add([_purchase(order)]);
    await pumpEventQueue();
    expect(legacyReceipts, isEmpty);
    expect(store.finished, isEmpty);

    apple = ApplePurchaseSession(historicalScope, () => true, (id, _) async {
      checked.add(id);
      return true;
    }, () {}, (_) {}, () {}, store: store)..listen();
    await apple.retry();
    expect(checked, [order]);
    expect(store.finished.single.purchaseID, 'transaction-$order');
    expect(await ApplePurchaseSession.unassignedReceipts(), isEmpty);
  });

  test('对账只释放发起该订单的旧页面，其他付款仍等待自己的结果', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    final legacyReceipts = <String>[];
    final legacy = BuyEngine(store: store)..initialize(legacyReceipts.add);
    addTearDown(legacy.dispose);
    legacy.buyProduct('17', 'legacy-A');
    await pumpEventQueue();
    AppStorePurchaseDetails withoutToken(String transactionId) =>
        AppStorePurchaseDetails.fromSKTransaction(
          SKPaymentTransactionWrapper(
            payment: const SKPaymentWrapper(productIdentifier: '17'),
            transactionIdentifier: transactionId,
            transactionState: SKPaymentTransactionStateWrapper.purchased,
          ),
          'receipt-$transactionId',
        );
    store.events.add([withoutToken('foreign-tx'), withoutToken('legacy-tx')]);
    await pumpEventQueue();
    expect(legacyReceipts, isEmpty);
    expect(store.finished, isEmpty);
    apple = ApplePurchaseSession(scope, () => true, (id, _) async {
      checked.add(id);
      return true;
    }, () {}, (_) {}, () {}, store: store)..listen();
    await apple.reconcileReceipt('foreign-tx', 'foreign-order');
    legacy.buyProduct('17', 'must-still-wait');
    await pumpEventQueue();
    expect(store.requested, hasLength(1));

    await apple.reconcileReceipt('legacy-tx', 'legacy-A');
    legacy.buyProduct('17', 'legacy-B');
    await pumpEventQueue();
    expect(store.requested, hasLength(2));
    expect(checked, ['foreign-order', 'legacy-A']);
    expect(legacyReceipts, isEmpty);
    expect(store.finished.map((p) => p.purchaseID), ['foreign-tx', 'legacy-tx']);
    store.events.add([withoutToken('legacy-tx')]);
    await pumpEventQueue();
    legacy.buyProduct('17', 'must-still-wait-for-B');
    await pumpEventQueue();
    expect(store.requested, hasLength(2));
    expect(store.finished, hasLength(2));
  });

  for (final throwingObserver in ['changed', 'onFailure']) {
    test('取消交易的 $throwingObserver 抛错也能收尾且不改写结果', () async {
      apple.dispose();
      var cancelArrived = false;
      final failures = <ApplePurchaseFailure>[];
      apple = ApplePurchaseSession(scope, () => true,
          (_, __) async => fail('取消无需验单'), () => fail('取消不能报告成功'),
          (failure) {
        failures.add(failure);
        if (throwingObserver == 'onFailure') throw StateError('cancel observer');
      }, () {
        if (cancelArrived && throwingObserver == 'changed') {
          throw StateError('view observer');
        }
      }, store: store)..listen();
      await apple.buy('cancelled-A', '17');
      cancelArrived = true;
      final reference = store.requested.single.applicationUserName;
      final event = _purchase(reference)..status = PurchaseStatus.canceled;
      store.events.add([event]);
      await pumpEventQueue();
      store.events.add([event]);
      await pumpEventQueue();
      expect(failures, [ApplePurchaseFailure.cancelled]);
      expect(store.finished, [event]);
      expect(apple.busy, isFalse);
      expect(apple.hasPending, isFalse);
    });
  }

  test('历史收据的 scope 与已登记归属冲突时不验单、不完成', () async {
    await apple.retry();
    apple.dispose();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pay_kit/apple/owner/conflict', 'A');
    await prefs.setStringList('B/order/conflict', ['17', 'tx-A', 'receipt-A', 'pending']);
    apple = ApplePurchaseSession('B', () => true, (order, _) async {
      checked.add(order);
      return true;
    }, () {}, (_) {}, () {}, store: store)..listen();
    await apple.retry();
    expect(checked, isEmpty);
    expect(store.finished, isEmpty);
    expect(prefs.getString('pay_kit/apple/owner/conflict'), 'A');
    expect(prefs.containsKey('B/order/conflict'), isTrue);
  });

  test('启动时无标识的重放不会挡住同笔已保存收据的恢复', () async {
    apple.dispose();
    await store.events.close();
    store = _Store(sync: true);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('$scope/order/old',
        ['17', 'transaction-null', 'saved', 'pending']);
    apple = ApplePurchaseSession(scope, () => true, (order, receipt) async {
      checked.add('$order:$receipt');
      return true;
    }, () {}, (_) {}, () {}, store: store)..listen();
    store.events.add([_purchase(null)]);
    await apple.retry();
    expect(checked, ['old:saved']);
    expect(store.finished, hasLength(1));
    expect(await ApplePurchaseSession.unassignedReceipts(), isEmpty);
  });

  test('同时打开的旧页面只交付一次，各自只释放自己的订单', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    final first = <String>[];
    final second = <String>[];
    final a = BuyEngine(store: store)..initialize(first.add);
    final b = BuyEngine(store: store)..initialize(second.add);
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    a.buyProduct('17', 'A');
    b.buyProduct('17', 'B');
    await pumpEventQueue();
    store.events.add([_purchase('B'), _purchase('past')]);
    await pumpEventQueue();
    store.events.add([_purchase('B')]);
    await pumpEventQueue();
    expect(first, isEmpty);
    expect(second, ['receipt-for-B', 'receipt-for-past']);
    expect(store.finished, hasLength(2));
    a.buyProduct('17', 'blocked');
    b.buyProduct('17', 'next');
    await pumpEventQueue();
    expect(store.requested.map((r) => r.applicationUserName), ['A', 'B', 'next']);
  });

  test('旧回调抛错保留收据；交付成功后收尾失败的重放只补完成', () async {
    apple.dispose();
    PayKit.initialize(DefaultPayConfig());
    var accepted = false;
    final calls = <String>[];
    final legacy = BuyEngine(store: store)..initialize((receipt) {
      calls.add(receipt);
      if (!accepted) throw StateError('Receipt not delivered');
    });
    addTearDown(legacy.dispose);
    legacy.buyProduct('17', 'fresh');
    await pumpEventQueue();
    store.events.add([_purchase('fresh')]);
    await pumpEventQueue();
    expect(store.finished, isEmpty);
    accepted = true;
    store.failNextCompletion = true;
    store.events.add([_purchase('fresh')]);
    await pumpEventQueue();
    expect(store.finished, isEmpty);
    legacy.dispose();
    apple = ApplePurchaseSession(scope, () => true, (_, __) async => fail('已交付'),
        () {}, (_) {}, () {}, store: store)..listen();
    store.events.add([_purchase('fresh')]);
    await pumpEventQueue();
    expect(calls, List.filled(2, 'receipt-for-fresh'));
    expect(store.finished, hasLength(1));
  });

  test('进入后立即退出可安全取消订阅', () async {
    apple.dispose();
    expect(store.events.hasListener, isFalse);
    store.events.add([_purchase('old')]);
    await finishDelivery();
    expect(checked, isEmpty);
  });
}
