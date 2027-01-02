# iOS 原生通道核对

Flutter 的 `MethodChannel` 即使 iOS 未注册同名通道也能编译通过。`tooling/ios/test-channel-contract.py` 对照 `app/lib` 直接声明的 `dsh/*` 通道和 iOS 注册代码，并核对语音与附件播放方法。新增共享通道须在 iOS 注册，或在下表及脚本例外集中明确登记。

下表按源码调用路径记录没有同名 iOS 通道的情况：

| 通道 | 当前 iOS 路径 | 后续工作 |
| --- | --- | --- |
| `dsh/companion_maps` | 本期地图交接只接了 Android；iOS 缺少通道时如实显示不可用，已有记录仍可查看和复制地址，不声称已经打开地图 | iOS 地图交接需单独实现 |
| `dsh/companion_reminders` | 伙伴小屋本机提醒只接了 Android 精确闹钟；iOS 上调用失败时提醒如实显示「还没设上」 | iOS 本机提醒需用 UNUserNotificationCenter 单独实现 |
| `dsh/companion_embeddings` | 伙伴小屋的本地语义检索只接了 Android（ONNX 小模型按需下载）；iOS 上调用失败时退回关键词检索 | iOS 本地向量需用 Core ML 单独实现 |
| `dsh/companion/always_on` | 伙伴常驻（前台服务保活）只接了 Android；iOS 上调用报缺少通道时按未开启处理 | iOS 没有对应的常驻机制，暂不移植 |
| `dsh/companion` | 伙伴「她会留意你的通知」只接了 Android（NotificationListenerService）；iOS 上入口不显示，调用缺少通道时按未开启处理 | iOS 不允许读取别的 App 的通知，不移植 |
| `dsh/companion_screen/state` | 伙伴看屏的屏幕状态事件只接了 Android（沿用手机操控）；iOS 上常驻不会开启，观察器从不订阅这条事件流 | iOS 不提供同类能力，暂不移植 |
| `dsh/attachment-files` | OHOS 专用附件接口 | 无需移植；iOS 走自己的文件入口 |
| `dsh/authorized-workspaces` | OHOS 手机文件夹授权（系统目录选择与持久授权）；Dart 侧尚未接入界面 | 无需移植；iOS 的工作目录授权走自己的路径 |
| `dsh/dynamic_color` | 缺失时退回预设配色 | 壁纸取色未实现 |
| `dsh/paste` | 仅 OHOS（`PasteReader.ohos`）：系统粘贴按钮；其他平台用 Flutter 剪贴板 | 无需移植 |
| `dsh/phone/preview` | Android 后台预览流 | iOS 后台预览能力未对齐 |
| `dsh/phone/trace` | 手机操控按步计时的导出，只在 Android 开发者选项里 | iOS 没有同一套原生手机操控，暂不移植 |
| `dsh/phone/operator` | 手机快档仅接 Android；`app.dart` 只在 `Platform.isAndroid` 时挂载桥，iOS 目录不发布 `task` | 本轮不移植，无需注册占位通道 |
| `dsh/phone/settings_observing` | Android 手机设置页状态轮询租约（`operatingSystemProvider == 'android'` 门控）；离开设置页时暂停 2s 轮询 | iOS 没有同一套原生手机操控，无需移植 |
| `dsh/phone/skydive` | Android Skydive 实时视觉控屏实验通道（`operatingSystemProvider == 'android'` 门控）；iOS 不展示入口且不调用 | iOS 暂无同类原生控屏采集/注入链路，暂不移植 |
| `dsh/phone/skydive/events` | Android Skydive 实时遥测、动作与安全熔断事件流；iOS 不订阅 | 随 `dsh/phone/skydive` 一并暂不移植 |
| `dsh/picture_shortcut` | 缺失时返回“不支持” | iOS 快捷方式用另一入口 |
| `dsh/root` | 仅 Android：插件门控 Root（门控状态、审批策略、UID 0 PTY）；`localRootSyncProvider` 只在 `Platform.isAndroid` 时挂载，其余入口均判 `operatingSystemProvider == 'android'` | iOS 无 Root 模型，不移植 |
| `dsh/root/events` | 仅 Android：`dsh/root` 的门控快照与 PTY 输出事件；iOS 从不订阅 | 同上，不移植 |
| `dsh/secrets` | iOS 使用 Keychain 的 FlutterSecureStorage | 无需移植 OHOS 密钥接口 |
| `dsh/streaming_asr` | 仅 OHOS（`operatingSystemProvider == 'ohos'`）：系统流式识别做实时字幕；iOS 走 `dsh/voice` 与模型 | 无需移植 |
| `dsh/update` | Android 应用内安装器 | iOS 更新入口需单独设计，不能复用 APK 安装 |
| `dsh/web-files` | Android 和鸿蒙的 WebView 通过 `WebFileChooser.attach` 连接文件选择器，iOS 不调用此通道 | 核对 iOS WebKit 文件上传实际行为 |
| `dsh/desktop` | 仅 Windows 与 macOS 桌面端的原生宿主（托盘或菜单栏、剪贴板附件、拖拽、开机自启、防火墙提权）；`hasRunnerChannel` 与 `Platform.isWindows` 门控 | 无需移植 |

同名通道的**方法**也需核对：`dsh/media` 的 `saveVideoFile` 已补成 iOS 相册写入（编译和静态契约已验证，实际相册写入尚未做）；`dsh/voice` 的 `streamingPcm` 仍缺少 iOS 原生实时 PCM 帧（调用方捕获失败后回退到原来的识别方式）；`dsh/pet_overlay` 的 `configureCompanion` 和 `reloadPack` 在 iOS 宠物画中画中尚无对应处理，因此 iOS 设置不再提供网页伙伴悬浮渲染选择，控制器也不会启动该路线。App 内伙伴页面不受此限制。`dsh/notify/actions` 通过 `NotifyActions` 投递通知和实时活动中的审批操作，冷启动时先缓存，等 Flutter 订阅后再送达。`dsh/phone` 的 `androidShellStatus` / `configureAndroidShell` 新增 Android 专属的 `root` 后端与状态字段、`dsh/update` 的安装路线新增 `root`；两者在 iOS 都走不到（Android Shell 页与 APK 安装器只在 Android 展示，Root 选项还需本机 Root 插件解锁），Swift 不改。

`dsh/diagnostics` 的 `appStorage` 只在 Android 诊断页请求，返回当前应用的 `appBytes`、`dataBytes` 和 `cacheBytes`。缓存已计入数据；此卡片的 `dsh/phone.openAppDetails` 只按用户点击打开系统应用信息。iOS 不显示卡片，也不请求这两个方法。

这个清单只证明通道注册与静态调用关系，不证明真实设备上的麦克风、播放、后台或 WebKit 行为。新增共享 UI 功能若调用原生通道，应核对 iOS 注册、每个方法的返回类型和真机路径。

`dsh/app` 的 `recentsPreviewHidden` 仅用于 Android 最近任务预览。iOS 不调用此方法，设置与搜索均不展示该项。

`dsh/files` 的 `pasteImage` 仅用于 iOS 聊天输入框。点按「粘贴图片」后才读取系统剪贴板的首张图片，按分享入口的规则缩放并返回字节，未读取到图片时返回空值。Flutter 侧核对草稿归属后加入附件。系统粘贴授权和照片应用的实际交接须用真机核验。

## 附件音视频

`dsh/media_video` 使用与 Android、鸿蒙相同的八个方法。Flutter 定时调用 `state` 获取进度，视频帧通过纹理提交，无独立事件通道。iOS 仅向 AVPlayer 提供已落地的本地文件，禁止媒体引用外部资源。有声播放通过 `IOSAudioSessionCoordinator` 与录音、通话协调。编解码失败后仍可另存或外部打开。

## 本机网页

特化 iOS 产物时，`web-specialization.mjs` 从本机网页的 `index.html` 定位入口，复用已锁定的 esbuild 按 Safari 15 编译，并对四个客户端模块的字面量后行断言作定点替换。旧版 WebKit 缺少的数组、异步和取消接口按需补齐。远程主机网页、用户文件和其他平台的产物保持原样。

`node --test tooling/ios/tests/web-specialization.test.mjs` 核对命令、文件引用与邮箱的匹配结果及光标偏移。设置 `DSH_PREFIX` 和 `ESBUILD_PREFIX` 后还会检查真实依赖的入口及四个客户端文件。旧版 iOS 真机仍需验证本机网页首屏、切换会话和消息发送。

## 内核特化与 guest 的验证范围

共享内核升级时，`specialize-runtime.py` 对图片、HOME、诊断文案、活动时钟和 guest 输入的每处精确替换都须重新匹配。`guest-runtime-fixture.py` 从组合配置读取版本，并要求独立前缀的 `target-report.json` 来自实际补丁流程。`guest-tests/runtime.test.mjs` 使用当前内核的工具注册表、SessionData 和 SessionStore，执行原有审批、单次票据、暂停恢复、Node Worker 与文件系统行为断言；Linux 通道由记录边界替代，因此通过并不证明 iSH 已执行命令。

`guest-tests/attachment-home.test.mjs` 使用真实特化后的附件存储和真实磁盘 I/O，覆盖新建与已有默认 HOME、同步失败重试，以及自定义、失配和非规范 HOME 的既有边界。它不执行 ImageIO 或原生发布 owner。图片编解码、iSH、容器授权和进程恢复仍需 `ios-guest.yml` 中的 Apple 构建与模拟器路径，并在真机核实。
