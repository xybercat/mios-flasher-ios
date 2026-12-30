# MIOS Flasher · iOS（九号 TFT 2.5.15「米系」仪表固件 / 主题刷写器）

把 Android 版 `miosflasher_v1.7.1.apk`（`com.mios.flasher`，来自 [ninebot-tft-miui-firmware](https://github.com/ampm801031-ux/ninebot-tft-miui-firmware)）**完整逆向后重写为 Swift/SwiftUI 的 iOS 实现**，协议层与 Android 原实现逐字节一致，由 GitHub Actions 云端编译产出**未签名 IPA**。

> 只用于自己车辆仪表的固件升级与主题维护。刷机有风险，请确认 TFT 版本为 **2.5.15（0x025F）** 再操作。
>
> **Git 历史中不包含第三方固件包与主题包**（云端构建时会从上游 v1.7.1 Release 临时下载并打进入 IPA）（`mios-tft.bin`、原厂回滚包、`xiaomi_os.ntm` / `eva_system01.ntm` 等均已移除且不进入 Git 历史），请自行从官方 APK / Release 提取后通过 App 的「导入本地固件 / 本地主题」加载，或自行放入 `App/Resources/` 本地构建。

---

## 1. 和 Android 版的差异（平台约束导致的必然改动）

| 能力 | Android 原版 | iOS 版 |
| --- | --- | --- |
| BLE 连接 / Encryption2 认证 | ✅ | ✅ 完全一致（同一套 AES-128/SHA-1 帧格式、同一 counter/MAC 规则） |
| 车机 Wi-Fi 参数读取（SSID/密码/IP/端口） | ✅ | ✅ 通过 TFT(35) 寄存器 227/235/239/243 读取 |
| 加入车机热点 | 代码内 Wi-Fi Direct 自动连接 | ⚠️ **需手动**：系统设置 → 无线局域网 → 选车机 SSID（iOS 禁止第三方 App 无授权加入热点；`NEHotspotConfiguration` 需要专属 entitlement，未签名 IPA 无法使用） |
| 固件 OTA（TCP 16868） | ✅ | ✅ 同一 BEGIN/WRITE/CRC/RESET 流程、128 B 分块、批量 ack、断点续传 |
| 主题管理（MTH1，TCP/UDP 16869） | ✅ | ✅ 同一 `MTH1` 报文、8 槽位、分页 LIST、CRC32 逐块校验；v1.6.5 起含 `/data` 容量统计、只读文件浏览、残留回收，v1.7.1 起含智能续航 v2 容量锚定与学习诊断 |
| 固件包校验（D2X5） | ✅ | ✅ 4 分区 + 4 个 .md5 + 尾部魔数 + xip/MMU/romfs 结构校验全保留 |
| 内置资源 | APK assets | ⚠️ 仓库不分发第三方固件/主题二进制；本地仅有文件时 App 会启用内置选项并校验 SHA-256，否则使用本地导入 |

iOS 端额外做的：
- 配对密钥保存在 **Keychain**（Android 用 SharedPreferences 明文），支持"自动登录 → 过期自动清除 → 重新配对"。
- 版本寄存器读回后做 **2.5.15 硬校验提示**（`0x025F`）。
- 全流程中文日志面板，可一键复制。

---

## 2. 目录结构

```
App/
  MiOSFlasherApp.swift        SwiftUI 入口
  AppModel.swift              全部业务编排（状态机 + 后台队列 + 日志）
  BLE/VehicleSession.swift    CoreBluetooth GATT + Encryption2 会话 + 寄存器读写
  BLE/PairingKeyStore.swift   Keychain 配对密钥
  Net/NWChannel.swift         NWConnection 阻塞封装（串行读写队列）
  Net/TcpOtaLink.swift        固件 OTA 的 OtaLink 实现（32 KB 聚合发送）
  Net/RpcChannels.swift       主题服务 TCP（4 B LE 长度前缀）/ UDP（重试）通道
  Views/ContentView.swift     卡片式 UI
  Resources/                  可选的本地固件/主题（已被 .gitignore 忽略，不随仓库分发）
Packages/MiOSFlasherCore/     纯 Foundation 的协议核心（可在 Linux/macOS 直接跑测试）
  Sources/MiOSFlasherCore/
    Hash.swift                自实现 MD5 / SHA-1 / SHA-256 / CRC32
    AES128.swift              AES-128 ECB 单块加密
    NinebotEncryption2.swift  Encryption2（initial mask / 会话帧 / MAC / counter）
    NinebotFrame.swift        BLE 明文帧、IAP 帧、checksum16、iapCrc
    FirmwareValidator.swift   D2X5 固件包校验
    NtmPackage.swift          NTM1 主题包校验
    MthClient.swift           MTH1 客户端（hello/catalog/upload/select/delete + FS_STAT/FS_LIST/FS_DELETE）
    TftOtaSession.swift       TCP 16868 刷机会话
    Inflate.swift / ZipArchive.swift  手写 raw DEFLATE + 只读 ZIP（读固件内分区）
    VehicleInfo.swift         车型表、版本格式化、IP 解析、Wi-Fi 信息
  Tests/MiOSFlasherCoreTests/ 协议与校验用例（未放夹具时固件/主题夹具用例自动 XCTSkip）
Support/Info.plist            蓝牙/本地网络权限声明
project.yml                   XcodeGen 工程描述
.github/workflows/build-ipa.yml  云端编译 + 打包未签名 IPA
```

协议层不依赖 UIKit / CoreBluetooth / Network.framework，所以能在 Linux 上 `swift test`，CI 里也会先跑一遍再编译 App。

---

## 3. 协议要点（逆向结论）

### 3.1 BLE（Nordic UART 或 Ninebot 私有 UART）

- 服务：`6E400001-B5A3-F393-E0A9-E50E24DCCA9E`（TX `…0002` / RX `…0003`），否则 `6E400001-0000-0000-006E-696E65626F74`。
- 明文帧：`5A A5 len dst cmd index payload…`（无校验，完整性靠 Encryption2 的 MAC）。
  - `cmd`：`1` READ、`2` WRITE、`3` WRITE_NR、`4` READ_RESP、`5` WRITE_RESP
  - `board`：`35` TFT、`1` DIS、`62` APP（本机源地址）
- 登录握手：
  1. 发加密 initial 帧 `5AA5003E045B00` → 回 `cmd=4, index=0x5B`，`frame[6]` 表示车辆是否已存密钥，`frame[7..23]` 为 authParameter，`frame[23..37]` 为 14 位 SN。
  2. 首次配对：`0x5C` + 32 B 随机 secret（60 s 内按车把键）→ `frame[6]==1` 成功 → 密钥 = `secret[0..16]`。
  3. 认证：`0x5D` + SN → 回 `index=0x5D`，`frame[6]==1` 为成功。
- 寄存器格式：`rw` 后**小端**（`u16le` / `u32le`），与 IAP 帧的**大端** checksum 相反，实现里严格区分。

### 3.2 Encryption2

```
initialMask = AES128(SHA1(name[0..16] + CONST)[0..16], CONST)      CONST = 97CFB802844143DE56002B3B34780A5D
sessionKey  = SHA1(password16 + auth16)[0..16]
frame       = header[3] + counterXor(body) + MAC[4] + counter(hi,lo)
nonce(13)   = [0,0,cnt_hi,cnt_lo, auth[0..8]]
counterXor  = AES(sessionKey, [1]+nonce+[0]+[blockIndex])      逐 16 B 块
MAC         = AES(sessionKey, [89]+nonce+[0]+[len-3])          首块
tag         = state[0..4] XOR mask[0..4]
```
初次帧没有 MAC，改为 `[0,0,~sumLo,~sumHi,0,0]` 和 `initialMask[i&15]` 掩码——与 Android 输出逐字节一致（`CryptoVectorTests` 用 ecj 编译的原版 Java 生成参考向量）。

### 3.3 固件 OTA（TCP 16868）

```
IAP 帧 = 5A A5 len 3E dst cmd index payload ckLo ckHi
checksum16 = ~sum(buf[2..len+7]) & 0xFFFF
BEGIN(7)  = u32le(size) + md5(16)
WRITE(8)  = 128 B 块，index = packetIndex % batchAck
CRC(9)    = u32le(iapCrc)，iapCrc = ~sum(all bytes)
RESET(10) = [0]，随后等 0.6 s
```
ack 帧 `cmd∈7..11`，`index` 即 status；`payload.u16le(1)` 是批量 ack 包数，`payload[6]&0x80==0` 时 `payload.i32le(3)` 为断点索引；status `5` 表示要求重传（最多 10 次）。

### 3.4 主题（MTH1，TCP/UDP 16869）

包 = `MTH1` magic + ver + op + slot + status + reqId + offset + length + crc + payload，TCP 额外加 4 B 小端长度前缀。
op：`HELLO(1)` `LIST(2)` `BEGIN(16)` `DATA(17)` `COMMIT(18)` `ABORT(19)` `SELECT(32)` `DELETE(33)`，v1.6.5 新增 `FS_STAT(48)` `FS_LIST(49)` `FS_DELETE(50)`，v1.7.1 新增 `RANGE_GET(64)` `RANGE_SET(65)`；响应 `op|0x80`。
错误码：`2` 车速未归零、`3` 槽位已满、`6` 包非法、`7` 正在 OTA、`8` /data 空间不足（`offset` 回填剩余字节）、`9` 车机内存不足 —— 均为致命错误，直接中止；`1` 请求错误（如旧固件不认 48/49/50）、`4` 读写失败、`5` CRC 失败可重试；`1` 也是「本固件不支持该 op」的信号（64/65 据此判定）。

`/data` 三件套布局（v1.6.5）：

```
FS_STAT  slot=1 表示顺手回收残留；应答 offset=回收字节、slot 字节=回收文件数，
         u32le(24)=总量 28=剩余 32=已用 36=MiOS 占用 40=残留占用，
         u16le(44)=块大小，46=MiOS 文件数，47=残留文件数（要求 length≥24 且整包≥48 B）
FS_LIST  payload=C 字符串路径（须以 /data 开头），offset=起始条目下标，length=4（页大小）；
         应答 slot 字节=hasMore、i32le(12)=本页条数、i32le(16)=本页字节；
         条目 72 B：i32 大小 + isDir + tag + name[64]（. / .. 跳过）
FS_DELETE payload=C 字符串路径；系统区需 slot=165；应答 i32le(12)=回收字节
```

智能续航 v2 布局（v1.7.1，同一 16869 通道）：

```
RANGE_GET  slot/offset/length/crc 全 0；应答 payload 32 B（整包≥56 B）：
           u16le(24)=标称容量 0.1Ah  26=state 27=flags 28=可用电量 mAh
           u16le(30)=净可用 0.1Ah   32=预计满电 34=当前表显 36=物理目标 38=原厂续航
           u16le(40)=学习成熟度 0.1km  s16le(42)=环境温度  u32le(44)=累计里程 km
           u16le(48)=实时总压 0.01V   50=截止底线 0.25%  51=低温权重%  u32le(52)=seq
           flags：1=采样源为 P/V 反推 2=温度有效 4=实时总压有效 8=实时电流有效 16=充电中
RANGE_SET  slot=resetLearning?1:0，offset=容量 0.1Ah（0 = 关闭并恢复原厂），
           length/crc=0；应答同 RANGE_GET；老固件回 status=1 时提示先刷本版固件
```


---

## 4. 自己编译

### 4.1 云端（推荐，产物即未签名 IPA）

推送到 `main` 或手动触发 `Build unsigned IPA`：

```
Actions → Build unsigned IPA → Run workflow
```

CI 会：跑 48 个协议测试 → `xcodegen generate` → `xcodebuild … CODE_SIGNING_ALLOWED=NO` → 打包 `Payload/` 为 `MiOSFlasher-unsigned.ipa` → 上传 artifact（只出 artifact，不发布 Release）。

### 4.2 本地

```bash
brew install xcodegen
xcodegen generate
open MiOSFlasher.xcodeproj    # 真机运行需自行配置签名 Team
```

只验证协议层：

```bash
cd Packages/MiOSFlasherCore
swift test
```

---

## 5. 使用步骤

1. **连接车机**：仪表上电 → App 内「扫描车辆」→ 选择九号设备 → 等状态变「已认证」。
   - 首次需点「临时配对」，**60 秒内按一下车把按键**；密钥会存进 Keychain，下次自动登录。
2. **读取 Wi-Fi 参数**：点「通过蓝牙读取车机 Wi-Fi 参数」，会拿到车机热点 SSID / 密码 / IP / 端口。
3. **加入热点**：系统设置 → 无线局域网 → 选择该 SSID（iOS 限制，无法自动加入）→ 回 App 点「测试连通」。
4. **刷固件**：选包（米系 / 原厂回滚 / 本地导入）→「校验固件包」看分区表 →「开始刷机」。
5. **管主题**：卡片 ④「刷新目录」→ 上传 `.ntm`（v1.6.5 内置 `xiaomi_os.ntm` 小米 HyperOS / `eva_system01.ntm` / `bmw_id8.ntm` / `ktm_track_big.ntm`）→ 切换 / 删除槽位。
6. **看 `/data` 容量**：卡片 ④ 会显示 `/data` 已用/总量与 MiOS/残留占比；残留不为 0 时点「回收残留」一键清理，或点「浏览 /data」只读查看目录（系统区与使用中的主题文件由车机防呆拒绝删除）。

### 未签名 IPA 怎么装

未签名 IPA 需要自行签名后才能装上真机，任选其一：

- **Sideloadly / AltStore / TrollStore** 直接导入 IPA 自签；
- `codesign -s - --force --deep MiOSFlasher.app` 伪签名后用 TrollStore 安装；
- 有开发者证书：`codesign -f -s "Apple Development: xxx" --entitlements ent.plist MiOSFlasher.app` 后 `ios-deploy` 安装。

> 未签名包不能直接双击安装，也不能上 App Store；这是 iOS 的签名机制决定的，不是构建问题。

---

## 6. 现场三个问题的修复（build 3）

上一版在实车上暴露的三个协议级问题，根因与本版改法：

| 现象 | 根因 | 本版 |
| --- | --- | --- |
| BLE「发现服务 超时」+「握手缺少 14 字节 SN 返回值异常」 | 服务/特征发现无超时也不重试；`precomm` 只认 `frame[23..<37]` 的 14 位 SN，仪表应答一旦截断或错位就整体失败 | 发现链路加 8s 看门狗 + 最多 3 次重试；握手最多 3 次，谓词放宽到 ≥23 B，SN 按 **文档偏移 → 帧内扫描 → 蓝牙广播名** 依次解析，并打印 `[0x5B]` 原始应答便于定论 |
| 目录/切换报「MTH1 包头 应答异常」，删除报 `op=0x21 status=1` | 只走 TCP 且严格单帧校验（Android 的 `tcpExchangeWithReqId` 行为），流里插入一个残留包就整体失败；`DELETE` 只发 slot，offset/length/crc 全 0 → 车机回 `badRequest` | 通道改为 **UDP 优先、TCP 兜底**（对齐 `openSession(preferTcp=false)`）；收发按 `op\|0x80` + `reqId` 匹配，不匹配包丢弃后继续读（UDP 5 次尝试 / 750ms·4000ms，TCP 排空错位帧，帧长合法区间 24..1200）；`SELECT`/`DELETE` 带上 seq + crc |
| 主题上传到 52.1%（196608/377384 B）后失败 | 无断点续传，任何一次丢包都前功尽弃 | 分片 CRC 重试 5 次、断链重连后从已确认偏移续传 6 次、重新对齐上传会话 2 次、整包 CRC 重传 2 次；COMMIT 期间断链抛「提交待确认」而**不盲发 ABORT**，提示刷新目录核对 |

核心层现有 **60 项用例全绿**（v1.6.5 新增 14 项：`/data` 三件套、`verified` 试跑位、切换应答丢失对账、status 8/9 文案与超时归类；v1.7.1 新增 12 项：智能续航 v2 报文解析、负温、关闭态、老固件容错、容量范围校验、reset 位与 64/65 超时归类）。

---

## 7. 同步上游更新（上游仓库已到 v1.7.1）

上游每发一版，按下面四步同步即可，本仓库已按此流程对齐到 **v1.7.1**：

1. **拉新包**：`gh release download <tag> --repo ampm801031-ux/ninebot-tft-miui-firmware`，拿到新 APK 与新资产。
2. **判协议是否变了**：`jadx -d src --no-res <apk>`，与上一版反编译结果比对
   —— `static final` 常量、方法集合、字符串字面量、类字段四项全一致即协议未变，只需换资源；
   任一项有差异就要把对应逻辑移植进 `MiOSFlasherCore` 并补测试。
   （jadx 偶尔会把某些方法判为"Method not decompiled"，那是反编译失败不是改动，用 `--fallback` 或比对字面量/常量确认。）
3. **换本地内置资源（可选）**：`unzip -p <apk> assets/xxx > App/Resources/xxx`，并更新 `AppModel.miosAsset` 的 `expectedSize` / `expectedSha256` 与界面版本文案。`App/Resources/*.bin|*.ntm` 已被 `.gitignore` 忽略，只留在本地，不要提交。
4. **验证 + 云编译**：`swift test`（核心层）→ 推送 main → 等 macos-15 Actions 产出 **唯一一个未签名 IPA** 的 artifact（不签名、不发 tag、不发布 Release）。

### v1.7.1 同步记录（2026-12-30）

| 项目 | v1.7.0 | v1.7.1 |
| --- | --- | --- |
| `mios-tft.bin` | 4,156,779 B / `3bf0d754…` | **4,165,157 B / `d150fbf2…`**（整包 MD5 `c551f39b…`，四分区尺寸未变） |
| `xiaomi_os.ntm` | 868,600 B / `6bfce2b6…` | **869,600 B / `d20ff38a…`**（同步「跳过开机动画」预烘焙） |
| `eva_system01.ntm` | 473,620 B / `e80ea5e6…` | **474,428 B / `e4f666bf…`**（EVA 战术蜂窝，同步开机动画适配） |
| `bmw_id8.ntm` / `ktm_track_big.ntm` / 原厂回滚包 | — | 未变 |
| iOS 侧 | 1.7.0 build18 | **1.7.1 build19**：移植智能续航 v2（`RANGE_GET/RANGE_SET`）+ 卡片 ④ 面板，内置资源换新 |

反编译比对（`jadx --no-res`，v1.7.0 ↔ v1.7.1）：`NinebotEncryption2`、`PairingKeyStore`、`VehicleBleClient`、`VehicleModelCatalog`、`WifiP2pHelper` 五个类字节一致；**`ThemeUploadClient` 有 212 行差异、`MainActivity` 949 行、`WifiTftOtaClient` 4 行**——这一版协议真的变了：

1. **新增两个 op**：`MTH_OP_RANGE_GET=64`（0x40）读智能续航状态、`MTH_OP_RANGE_SET=65`（0x41）写标称容量；`RANGE_CAP_MIN_DAH=100` / `RANGE_CAP_MAX_DAH=2500`（10.0 ~ 250.0 Ah）。
2. **`ThemeUploadClient`**：新增 `SmartRangeStatus`（16 个字段）与 `parseSmartRangePayload`；`CatalogSnapshot` 多带 `smartRange`，`queryCatalogWithFsStat` 在同一会话里再取一次 `RANGE_GET`，老固件 `status=1` 时置空；新增 `querySmartRange` / `configureSmartRange`；`rpcWithReqId` 的 flash 超时名单加入 64/65。
3. **`WifiTftOtaClient`**：16869 连接超时由常量改成 `Math.min(timeoutMs, 2500)`（Android 这里误用了 `RANGE_CAP_MAX_DAH` 作上限，数值恰好都是 2500 ms，iOS 直接写 2500 ms 常量）。
4. **`MainActivity`**：卡片 ④ 新增「智能续航 v2」面板（容量输入 + 保存/重置/关闭 + 状态诊断），保存时若容量变化且学习成熟度 ≥ 5 km 弹二次确认；另新增「跳过开机动画」开关与第 3 路「长按滚轮(1秒)」快捷键的界面（这两项属固件菜单，刷入固件即可，iOS 侧无需操作）。

> v1.7.1 说明：智能续航 v2 由车机固件实现，刷入 v1.7.1 后才会回应 `0x40/0x41`；未刷固件时卡片 ④ 会提示「暂不支持」。写入容量后，内置 UI 与全部外置 `.ntm` 主题的续航显示都会由它接管；改容量会自动重置旧学习曲线，重置按钮则把先验电耗恢复到 460.0 mAh/km 重新学习。`xiaomi_os.ntm` 与 `eva_system01.ntm` 均已更新，更新前仍要先切回内置或删除旧槽位。

### v1.7.0 同步记录（2026-12-26）

| 项目 | v1.6.5 | v1.7.0 |
| --- | --- | --- |
| `mios-tft.bin` | 4,165,222 B / `7a0cba32…` | **4,156,779 B / `3bf0d754…`**（整包 MD5 `9afe587c…`，`nuttx_ap.bin` 2,425,600 B） |
| `xiaomi_os.ntm` | 833,952 B / `73e8eac8…` | **868,600 B / `6bfce2b6…`**（包内标题仍为「小米 HyperOS」，新增 SU7 Ultra 赛道测速弹射秒表） |
| `eva_system01.ntm` | 473,620 B / `e80ea5e6…` | 未变 |
| `bmw_id8.ntm` | 961,528 B / `ba476951…` | 未变 |
| `ktm_track_big.ntm` | 495,280 B / `422d723a…` | 未变 |
| 原厂 2.5.15 回滚包 | 3,995,664 B / `5e1ad2ce…` | 未变 |
| iOS 侧 | 1.6.5 build17 | **1.7.0 build18**：内置固件与置顶主题换新；MTH1 协议无改动 |

反编译比对结论（`jadx --no-res` 逐文件 diff `v1.6.5` ↔ `v1.7.0`）：`ThemeUploadClient`、`VehicleBleClient`、`WifiTftOtaClient`、`NinebotEncryption2`、`PairingKeyStore`、`WifiP2pHelper`、`VehicleModelCatalog` **七个协议类全部字节一致**，只有 `MainActivity` 的 20 行差异，且全是常量与文案——即 **1.7.0 是纯固件/主题侧更新，刷写协议未变**，iOS 侧不需要动 `MiOSFlasherCore` 的任何逻辑，只更新内置资源、`expectedSize`/`expectedSha256`、版本号与界面文案。

`MainActivity` 的 20 行差异明细：

1. `SHA256_MIOS_TFT` `7a0cba32…` → `3bf0d754…`；`SIZE_MIOS_TFT` `4165222` → `4156779`。
2. 启动日志与标题文案 `v1.6.5` → `v1.7.0`。
3. 「安全说明」与刷写按钮文案改为 v1.7.0 更新点。
4. 刷写成功提示里的版本号同步。

> v1.7.0 说明（固件侧，不影响 iOS 刷写流程）：AP 总线桥接由原厂 `0x91` 切到 `0x94` 扩展读通道读实时动力电池总压与电流（兼容 `0x01:0xB1` 主控 ADC 兜底、8 次失联重探、`25..130 V` 过滤与 8 s 超时归零）；车把自定义快捷键短按/长按独立接管并掉电保存（长按默认一键开关 25 码限速，短按可切「切换仪表主题」或「主题自定义」），向 NTM1 开放 `EXT 292..296`；行驶平均能耗走 `EXT 290/291`；内置兜底 UI 精简释放 14.4 KB A7 代码空间。置顶的 `xiaomi_os.ntm` 新增 SU7 Ultra「赛道测速」弹射起步秒表（驻车全屏、过 1.0 km/h 自动起表、锁 0-25/0-50/0-75/0-100 四档成绩）、四栏功率/电压遥测卡片。**换主题包不会自动覆盖正在启用的旧槽位，更新 `xiaomi_os.ntm` 前请先切回内置或删除旧槽位。**

### v1.6.5 同步记录（2026-12-25）

| 项目 | v1.6.3 | v1.6.5 |
| --- | --- | --- |
| `mios-tft.bin` | 4,162,727 B / `8aaac709…` | **4,165,222 B / `7a0cba32…`**（整包 MD5 `53102c07…`，`nuttx_ap.bin` 2,425,088 B） |
| `xiaomi_os.ntm` | 886,664 B / `a2c3bc11…` | **833,952 B / `73e8eac8…`**（包内标题已改为「小米 HyperOS」） |
| `eva_system01.ntm` | 463,316 B / `9014288d…` | **473,620 B / `e80ea5e6…`**（包内标题「EVA 战术」） |
| `bmw_id8.ntm` | 950,664 B / `d0bfc31a…` | **961,528 B / `ba476951…`** |
| `ktm_track_big.ntm` | 482,000 B / `de5bf4ad…` | **495,280 B / `422d723a…`** |
| 原厂 2.5.15 回滚包 | 3,995,664 B / `5e1ad2ce…` | 未变 |
| iOS 侧 | 1.6.3 build16 | **1.6.5 build17**：移植 MTH1 的 `/data` 文件系统三件套、`verified` 试跑位、切换/提交对账，放宽 Flash 超时；四套内置主题与固件换新 |

反编译比对结论（`jadx --no-res` 逐文件 diff，仅 `ThemeUploadClient` 与 `MainActivity` 有差异，其余 6 个协议类字节一致）：

1. **新增 `/data` 文件系统 RPC**：`MTH_OP_FS_STAT=48`、`MTH_OP_FS_LIST=49`、`MTH_OP_FS_DELETE=50`；LIST 按偏移分页（每页 4 条、条目 72 B：`size/i32 + isDir + tag + name[64]`），DELETE 用 C 字符串路径、系统区需令牌 `165`；条目 `tag` 分四类（系统只读 / MiOS 使用中 / 残留可回收 / MiOS 其他）。已移植为 `MthClient.fsStat(cleanOrphans:)`、`listDirectory(_:)`、`deleteEntry(_:allowSystemDanger:)`。
2. **目录 + 容量一次取回**：`queryCatalogWithFsStat()` 在同一会话里先 LIST 再 FS_STAT，旧固件对 48 回 `badRequest` 时容量置空（`CatalogSnapshot.fsStat == nil`）。iOS 已同步，卡片 ④ 先照常出槽位、再补容量条。
3. **超时放宽**：`RPC_FLASH_TIMEOUT_MS 14000 → 20000`、`UDP_FLASH_ATTEMPT_TIMEOUT_MS 2800 → 4000`，且 `isFlashOp` 把 48/49/50 一并算作 Flash 操作。
4. **新状态码**：`MTH_ERR_NOSPC=8`（`offset` 回填剩余字节，文案给出「剩余 x KB」）、`MTH_ERR_NOMEM=9`（大主题切换的堆竞争），两者进入 fatal 集合，不再按可重试处理。
5. **试跑位**：LIST 槽位 `base+3 & 1` 为「已转正」，为 0 显示 `[试跑未转正]`。
6. **对账**：SELECT 应答丢失（Poll timed out）时重连回查目录，命中即回填 `reconciled`；COMMIT 应答丢失时按「已用 + 字节数 + 整包 CRC + slug（+ 是否激活）」对账，命中当成功、确认未写入才 ABORT、说不准仍抛「提交待确认」。

> v1.6.5 说明：固件侧新增全屏「主题管理」列表页、修复 TCS 关闭时切入 X1/X2 的显示问题，并处理了大体积主题切换的内存竞争；四套内置主题全量升级，包内标题有变（小米 →「小米 HyperOS」、EVA →「EVA 战术」），iOS 侧按钮仍沿用产品名，槽位标题以车机回读为准。旧槽位仍不会自动覆盖，上传前先切回内置或删除旧槽位；`/data` 满了先看容量条，用「回收残留」清 `stage.tmp` 一类残留。

### v1.6.3 同步记录（2026-12-22）

| 项目 | v1.6.0 | v1.6.3 |
| --- | --- | --- |
| `mios-tft.bin` | 4,158,692 B / `b8b2cee6…` | **4,162,727 B / `8aaac709…`** |
| `xiaomi_os.ntm` | — | **886,664 B / `a2c3bc11…`（小米澎湃 OS · 光域，内置置顶）** |
| `eva_system01.ntm` | 414,576 B / `fb5975c7…` | **463,316 B / `9014288d…`** |
| `bmw_id8.ntm` | 950,664 B / `d0bfc31a…` | 未变 |
| `ktm_track_big.ntm` | 482,000 B / `de5bf4ad…` | 未变 |
| 原厂 2.5.15 回滚包 | 3,995,664 B / `5e1ad2ce…` | 未变 |
| iOS 侧 | 1.6.0 build15 | **1.6.3 build16**：同步新固件与四套内置主题（小米置顶）、更新版本/说明与校验测试；BLE / Encryption2 / OTA / MTH1 / NTM1 协议层沿用既有实现 |

> v1.6.3 说明：固件内置默认界面不再继续堆叠大视觉，完整「小米澎湃 OS · 光域」以 `xiaomi_os.ntm` 外置主题提供；内置主题按钮顺序已调整为 **小米澎湃 OS · 光域 → EVA → BMW → KTM**。旧主题槽位仍不会自动覆盖，上传前先切回内置或删除旧槽位。

### v1.6.0 同步记录（2026-12-19）

| 项目 | v1.5.0 | v1.6.0 |
| --- | --- | --- |
| `mios-tft.bin` | 4,159,275 B / `a29eb79d…` | **4,158,692 B / `b8b2cee6…`** |
| `eva_system01.ntm` | 376,704 B | **414,576 B / `fb5975c7…`** |
| `bmw_id8.ntm` | — | **950,664 B / `d0bfc31a…`（BMW iDrive 8，APK 内置）** |
| `ktm_track_big.ntm` | 482,000 B（Release 附带） | 482,000 B（APK 内置） |
| 协议层（BLE / Encryption2 / OTA / MTH1 / NTM1 校验） | — | **零改动**：`NinebotEncryption2` / `VehicleBleClient` / `PairingKeyStore` / `WifiP2pHelper` / `VehicleModelCatalog` / `ThemeUploadClient` / `WifiTftOtaClient` 反编译源码逐文件一致 |
| 上游新增 | — | 顶栏全自定义、弹窗自定义、电压扩展寄存器；三套主题一键上传；iOS 侧沿用原有本地导入，保留全部既有修复 |

> 升级提醒：新版 `.ntm` 不会自动覆盖正在启用中的旧主题槽位，上传前先切回内置或删除旧槽位。

### v1.5.0 同步记录（2026-12-17）

| 项目 | v1.4.0 | v1.5.0 |
| --- | --- | --- |
| `mios-tft.bin` | 4,156,756 B / `78c58c3a…` | **4,159,275 B / `a29eb79d…`** |
| `eva_system01.ntm` | 348,004 B（flags `0x0FF`） | **376,704 B（flags `0x1FF`，EVA 10 程序原生自绘）** |
| 原厂回滚包 | 3,995,664 B / `5e1ad2ce…` | 未变 |
| 协议层（BLE / OTA / MTH1 / NTM1 校验） | — | **零改动**：常量、方法集合、字符串字面量、类字段逐项一致；`NinebotEncryption2` / `VehicleBleClient` / `PairingKeyStore` / `WifiP2pHelper` / `VehicleModelCatalog` 字节级一致 |
| 新增主题 | — | 上游 Release 附带 `ktm_track_big.ntm`（482,000 B，APK 未内置），用 App 的「导入 .ntm」加载；需先刷入 v1.5.0 固件 |

新固件与两个新主题均通过核心层 `FirmwareValidator` / `NtmPackage.validate`（旧主题仍向后兼容）。

---

## 8. 免责声明

本项目是对公开 APK 的协议级互操作实现，不含任何厂商私有密钥或后端服务。刷机、改主题可能造成仪表无法启动、车辆功能异常，风险自负；请勿在行车状态下操作（主题服务本身也有 >0.5 km/h 的行车锁）。

原 Android 项目与固件版权归其作者所有。
