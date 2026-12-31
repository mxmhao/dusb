# dusb

[![pub version](https://img.shields.io/pub/v/dusb.svg)](https://pub.dev/packages/dusb)
[![License: BSD-3-Clause](https://img.shields.io/badge/License-BSD--3--Clause-blue.svg)](https://github.com/mxmhao/dusb/blob/main/LICENSE)
[![Dart SDK ^3.12.2](https://img.shields.io/badge/Dart%20SDK-%5E3.12.2-0175C2.svg)](https://dart.dev)
[![CI](https://github.com/mxmhao/dusb/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/mxmhao/dusb/actions/workflows/ci.yml)

> **中文版可能滞后，以[英文版](README.md)为准。**
> 本页代码块与英文版同源（照登同一份，不做单独维护）。

纯 Dart 的 USB host 侧用户态库。dusb 经 dart:ffi **直调**操作系统的
USB 栈——macOS IOKit、Windows WinUSB、Linux usbfs——**无 libusb、
无随包编译产物**（无需编译、无需附带原生件）。API 按 Dart 惯例
（Future/Stream、异常而非 Result）；架构思想仿 Rust 的 [nusb]。

[nusb]: https://github.com/kevinmehall/nusb

## 特性

- **三层传输 API**，每个 bulk/interrupt 端点通用：带超时的一次性
  `read`/`write`、Future-per-transfer 的 `submit`（FIFO 完成序）、
  流水线 `stream`/`sink`（运行中可调深度）。
- **双层数据通道**：缺省 owned `Uint8List`（恰好一次拷贝）；热路径
  显式零拷贝缓冲租约。
- **hotplug** 原生单订阅 `Stream`，per-id 插/拔规整化 + 基线合并模式。
- **类型化异常**：可穷举的小层级、附原始 OS 码；任何传输结局——
  取消、超时、断连——都经该传输的 Future 终结。
- **结构化设备选择**（`requestDevice` + `UsbDeviceSelector`）、带
  平台子类的总线枚举、严格校验的描述符树解析。
- 运行于 **Dart VM**（CLI 工具、服务、Flutter 桌面应用）；Android 上
  以 `fromFd` 子集形态工作（设备发现归应用层）。

## 平台支持

| | macOS | Windows | Linux | Android |
|---|---|---|---|---|
| 枚举 / hotplug | ✅ | ✅ | ✅ | 经应用层（`UsbManager`） |
| open / claim / 传输 | ✅ | ✅（WinUSB 设备，见下） | ✅ | ✅ 经 `openFromFd(fd)` |
| 控制传输 | 接口级 | 仅接口级 | 设备级 + 接口级 | 设备级 + 接口级 |
| 零拷贝（DMA 直达） | ✅ | ✅ | ✅（usbfs mmap） | ✅（同后端） |

Dart SDK ^3.12.2；纯 Dart 包，无原生构建步骤。

## 快速上手

```dart
import 'package:dusb/dusb.dart';

Future<void> main() async {
  // 枚举；按 VID/PID 取设备（无 context / init 调用）。
  final dev = await requestDevice([
    const UsbDeviceSelector(vendorId: 0x1234, productId: 0x5678),
  ]);
  if (dev == null) return;

  // 对象链：open → claim → endpoint。
  final handle = await dev.open();
  final iface = await handle.claimInterface(0);
  final inEp = iface.endpoint(0x81) as UsbInEndpoint;   // 地址定方向
  final outEp = iface.endpoint(0x01) as UsbOutEndpoint;

  // 带超时的一次性收发 ……
  final reply = await inEp.read(512, timeout: const Duration(seconds: 2));
  await outEp.write(reply);

  // …… Future-per-transfer、FIFO 完成序（多在飞 = 流水线；
  // 完成顺序 = 提交顺序）……
  final f1 = inEp.submit(512);
  final f2 = inEp.submit(512);
  print('${(await f1).actualLength} + ${(await f2).actualLength} bytes');

  // …… 或流水线 stream / sink。
  final sub = inEp.stream(numTransfers: 4).listen(print);
  await outEp.sink(bufferSize: 4096).close();

  await sub.cancel();
  await iface.release();
  await handle.close();   // 句柄总回收：取消在飞、回收池、关 fd
}
```

完整导览——控制传输、字符串描述符、interrupt 端点、hotplug、错误
处理与零拷贝租约——见 [example/quickstart.dart](example/quickstart.dart)
（与本页代码段保持等价）。

### 错误处理

失败带类型而非只有消息——有部分数据时一并携带：

```dart
try {
  await inEp.read(512);
} on UsbStallException {
  await inEp.clearHalt();
} on UsbTransferDisconnectedException catch (e) {
  print('device gone mid-transfer, got ${e.actualLength} bytes');
} on UsbTimeoutException catch (e) {
  print('timeout, got ${e.actualLength} bytes');
}
```

控制传输失败的完整 catch 面 = `UsbControlException`；
`UsbTransferException` 覆盖端点传输；`UsbException` 是全库基类。

### 零拷贝租约（opt-in）

热路径一次分配循环复用：带 `UsbBuffer` 提交即 OS 直写池内存
（`r.data` 是缓冲视图——要留到下一次提交之后须拷一份）。缓冲内存
至 `handle.close()` 前始终有效，旧视图永不悬垂。租约契约详见
`UsbBuffer` API 文档。

### hotplug

```dart
final sub = watchDevices().listen((e) {
  switch (e) {
    case UsbDeviceConnected(:final device):
      print('connected: ${device.product}');
    case UsbDeviceDisconnected(:final id):
      print('gone: $id');
  }
});
```

同 id 插/拔严格交替；重枚举对完整交付（旧视图失效，重新 list 取新
视图）。`Connected` 不承诺 `open()` 立即成功——时序敏感场景重试。

## 平台须知

**Windows——驱动是硬前提。** 普通 USB 设备出厂绑类驱动（HID、存储、
串口……），**不装 WinUSB 不能被 dusb 使用**。换绑驱动会使设备原功能
立即失效（键盘失灵、盘符消失）——动手前务必核对 VID/PID（`dusb -v`
可查）。修复路径：现成设备用 Zadig、批量部署用签名 INF + pnputil、
设备作者实现 WCID 固件。claim 遇不兼容驱动以
`UsbIncompatibleDriverException` 失败，携带结构化修复提示。

**Linux——权限。** 枚举、字符串 getter、hotplug 监听零权限；`open()`
起需要 `/dev/bus/usb` 设备节点的**写**权限（usbfs 完成通知仅对写模式
fd 置位——纯收数据也必须带写权限）。正解是按 VID/PID 的 udev 规则
（桌面会话 `TAG+="uaccess"`，服务形态用组 + mode）；对节点 `chmod`
重插即失效。被拒的 `open()` 抛 `UsbPermissionDeniedException`，消息
内附修复指引。

**Android——fromFd 子集。** `listDevices()` / `watchDevices()` /
`listBuses()` 在 Android 不受支持：发现与权限弹窗归应用层
（`android.hardware.usb.UsbManager`）。库的入口是
`UsbDeviceHandle.openFromFd(fd)`，fd 取自
`UsbDeviceConnection.getFileDescriptor()`——之后的一切（claim、控制、
bulk、stream）与桌面形态完全同构。同一接缝亦服务 Linux 桌面沙箱
（Flatpak / xdg-desktop-portal 代理 fd）。全链工作示例（Kotlin 权限
流 + bulk 往返 + 拔线处理）见
[example/android_fromfd/](example/android_fromfd/)。

## 与 nusb 的差异

dusb 紧跟 nusb；刻意偏离如下：

- **异常即结果**，非 `Completion` 值——Dart 惯例；部分数据随异常
  携带（`actualLength` / `partialData`）。
- **`UsbBuffer` 显式租约**，非 `Buffer` 所有权转移——Dart 的
  `Uint8List` 无所有权；以「池内存 close 前恒有效」替代析构期安全。
- **sealed 端点类**（`UsbInEndpoint`/`UsbOutEndpoint`），非幻影类型
  `Endpoint<EpType, Dir>`。
- **三平台均排除 root hub**（nusb macOS 侧含）——设备集合跨平台
  一致优先；Linux 的 root hub 视图经 `listBuses()` 仍可达。
- **`reset()` / `setConfiguration()` 废句柄**，非 reset-and-continue——
  统一的跨平台确定性收尾（独立异常类型与真断连分型；close 仍必须调）。
- **平台子类**（`UsbLinuxDevice`、`UsbWindowsDevice`、
  `UsbMacosDevice` 等），非平台扩展 trait——公开 API 首次出现平台
  类型名。null 表示「取不到」，绝不伪造空串。
- **alt setting 精确错误映射**（Windows/Linux），nusb 折通用桶——
  「设备拒绝该 alt」与「无响应/超时」是可区分的处置信息。
- **sink 背压 = 内部队列**——Dart 的 `void add` 无法像 nusb 写侧那样
  阻塞；上限旋钮是 `setNumTransfers`，超限入内存队列（自行控速）。
- **Windows 断连后提交冻结**——断连事件已投递、句柄未 close 的窗口
  内，新 bulk 提交以 Disconnected 完成终结，而非被受理进挂死；
  nusb（与 libusb）在该窗口挂死。
- **`speed` = 构造期快照**（非每调 ioctl），枚举与 `openFromFd` 两路
  同口径。

## 许可证

BSD-3-Clause，见 [LICENSE](LICENSE)。
