# pay_kit

Flutter 支付插件，支持微信支付、支付宝支付、苹果内购（In-App Purchase）。

## 功能特性

- ✅ 微信支付
- ✅ 支付宝支付
- ✅ 苹果内购 (iOS In-App Purchase)
- ✅ 支付结果统一处理
- ✅ 可配置的国际化文案
- ✅ 自定义 Toast/Loading 注入

## 安装

最低支持 Flutter 3.32.0（Dart 3.8.0）。

在 `pubspec.yaml` 中添加依赖：

```yaml
dependencies:
  pay_kit:
    git:
      url: https://github.com/WeiLanRobot/pay_kit.git
```

## 使用方法

### 1. 初始化

在使用前需要注入配置：

```dart
import 'package:pay_kit/pay_kit.dart';

PayKit.initialize(
  DefaultPayConfig(
    showToastHandler: (message, {isTip, lengthLong}) {
      // 你的 Toast 实现
    },
    showLoadingHandler: () {
      // 显示 Loading
    },
    dismissLoadingHandler: () {
      // 隐藏 Loading
    },
    logHandler: (tag, message) {
      // 日志输出
    },
  ),
);
```

### 2. 微信支付

```dart
final payKit = PayKit();

// 检查微信是否安装
final installed = await payKit.isWechatInstalled();

// 发起支付
await payKit.payWithWechat(
  appId: 'your_app_id',
  partnerId: 'your_partner_id',
  prepayId: 'your_prepay_id',
  nonceStr: 'your_nonce_str',
  timeStamp: 'your_timestamp',
  sign: 'your_sign',
  onResult: (bool success, int code, String message) {
    // 处理支付结果
  },
);
```

### 3. 支付宝支付

```dart
final payKit = PayKit();

// 检查支付宝是否安装
final installed = await payKit.isAlipayInstalled();

// 发起支付
await payKit.payWithAlipay(
  'your_order_info',
  onResult: (bool success, int code, String message) {
    // 处理支付结果
  },
);
```

### 4. 苹果内购

不同业务订单使用不同的订单号。苹果明确返回取消或失败并完成交易收尾后，宿主可按自己的订单规则用原订单号重试。已有付款收据时，使用原订单号补验。

```dart
final buyEngine = BuyEngine();

// scope 由宿主提供，同一账号和业务重进时保持一致。
buyEngine.initializeWithOrderId((receipt, orderId) async {
  return await verifyOnServer(orderId, receipt); // 服务端确认交付后返回 true
}, scope: accountScope);

// createOrderOnServer 由宿主实现，返回服务端为本次购买新建的业务订单号。
final orderId = await createOrderOnServer(productId);
buyEngine.buyProduct(productId, orderId);

// 页面销毁时清理
@override
void dispose() {
  buyEngine.dispose();
  super.dispose();
}
```

验单失败后调用 `await buyEngine.retryPendingReceipts()`，重进相同 scope 也会恢复已保存的收据。该入口支持 StoreKit 1。旧 `initialize` 仍可使用，其单参数回调无法确认异步验单结果。

直接使用 `ApplePurchaseSession` 时，页面首次调用 `buy` 前可以收到同一 scope 的恢复结果。开始购买后，页面的成功和失败提示跟随最近一次受理的订单，即使这笔订单已经结束。其他订单仍可通过带订单号的 `verify` 补验。取消或失败交易的 StoreKit 收尾也可通过 `retry()` 重试，不会改变另一笔订单的购买状态。

订单归属由 SDK 保存的 Apple 交易号绑定、下单时的 UUID 映射和已登记的历史订单记录确定。带订单号入口继续把原业务订单号传给验单回调。旧入口提交 UUID 业务订单时会先保存旧入口标记，因此重进后仍能交付。历史非 UUID 订单保留旧回调兼容。缺少标识或 UUID 缺乏本地归属证据的付款会进入待对账列表，即使当时只有旧入口在监听。

旧支付页的购买状态绑定到本页提交的业务订单号。对账验单和 StoreKit 收尾完成后会释放对应订单的页面锁；同商品的其他付款或收据重发不会解锁本页。旧收据回调抛错时保留交易；回调已返回且交付状态已落盘后，重放只重试 StoreKit 收尾。宿主可以在带订单号入口通过可选的 `onReconciliationNeeded` 接收提醒，并在重新打开支付页时查询积压记录。

使用 `ApplePurchaseSession.unassignedReceipts()` 读取设备上的待对账交易。请将交易号、商品和收据交给服务端确认所属账号和订单，仅对服务端确认属于当前 scope 的交易调用 `await buyEngine.reconcileReceipt(transactionId, orderId)`。SDK 仍会等待正常验单成功才完成交易。交易号或收据不完整时需要等待 StoreKit 补发。对账期间不使用商品 ID 推断本页付款结果。

如果发布过使用 `ApplePurchaseSession` 的 1.3.0，且新版保留旧支付页，请在旧页调用 `buyEngine.initialize(onReceipt, legacyScopes: previousPaymentScopes)`。传入历史支付专用 scope（包括可能有未完成订单的账号）。即使用户尚未重新打开原页面，旧入口也会按回调订单号检查这些 scope，把收据留给原订单。未提供的历史 scope 无法据此识别；多个 scope 同时匹配时保留交易等待核对。

旧版本留下的结束标记无法区分取消和成功。使用该订单号重试时会收到 `awaitingConfirmation`，由宿主核对结果。插件不判定业务订单是否过期或关闭。

已有收据的订单再次调用购买入口时，只补验或补完成该笔交易。如果同单付款回调在商品查询期间到达，支付结果由该交易回调通知；即使验单仍在排队，也不会再次拉起购买。只有下单记录时，重进支付页或重启后再次提交原单会提示“支付结果待确认”。宿主应核对原订单状态，不能用再次购买来探测是否已付款。原支付页关闭后，只要仍有支付入口监听，归属明确的取消或失败交易也会按需完成。不同订单可能同时进入验单回调，宿主应使用回调传入的订单号，并根据苹果交易标识幂等发货。

## 配置项

### PayConfig 接口

| 方法 | 说明 |
|------|------|
| `showToast(message, {isTip, lengthLong})` | 显示 Toast 提示 |
| `showLoading()` | 显示加载中 |
| `dismissLoading()` | 隐藏加载中 |
| `getMessage(PayMessageKey key)` | 获取国际化文案 |
| `log(tag, message)` | 日志输出 |

### PayMessageKey 枚举

| Key | 默认文案 |
|-----|---------|
| `success` | 支付成功 |
| `payFailed` | 支付失败，请重试 |
| `payCancel` | 已取消支付 |
| `networkError` | 网络连接失败，请检查网络 |
| `processing` | 正在处理中... |
| `unsupportedWechat` | 当前微信版本不支持 |
| `authFailed` | 授权失败 |
| `noProduct` | 暂无商品 |
| `queryProductFailed` | 查询商品信息失败 |
| `unableConnectStore` | 无法连接到商店 |
| `productNotFound` | 未找到该商品 |
| `noProductToPurchase` | 当前没有可购买的商品 |
| `repeatRequest` | 请求过于频繁，请稍后重试 |

## 依赖

- [in_app_purchase](https://pub.dev/packages/in_app_purchase) - 苹果内购
- [in_app_purchase_storekit](https://pub.dev/packages/in_app_purchase_storekit) - StoreKit 支持
- [alipay_payment](https://pub.dev/packages/alipay_payment) - 支付宝支付
- [wechat_bridge](https://pub.dev/packages/wechat_bridge) - 微信支付

## License

MIT License