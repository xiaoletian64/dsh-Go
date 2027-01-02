# 朗读、语音输入、语音通话与端上流式 ASR

职责：定义 DeepSeek 云端 TTS/ASR（直连与 Bridge 代理）、逐句朗读、全双工语音通话及 Android 端上 Sherpa-ONNX 流式识别后端的协议与状态契约。鸿蒙端对应通道契约见 [harmonyos/voice-and-speech.md](harmonyos/voice-and-speech.md)。

## 核心入口路径

| 模块 | 路径 |
|---|---|
| 朗读与通话控制器 / 音频管线 | `app/lib/speech/`（`deepseek_speech.dart`, `read_aloud.dart`, `speech_audio.dart`）、`app/lib/ui/speech/voice_call_page.dart` |
| 语音输入与端上流式 ASR | `app/lib/voice/`、`app/lib/state/{voice,streaming_asr,streaming_pcm}_state.dart`、`app/lib/ui/chat/voice/` |
| 客户端与 Bridge 代理 | `packages/dsh_client/lib/src/speech_api.dart`、`runtime/bridge/dsh-go-bridge/lib/speech.js` |
| Android 原生音声与采集 | `app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/{speech,voice}/` |

## 1. DeepSeek 语音接口与凭据优先级

- **能力特性**：TTS 边合成边返回 `24 kHz / 16-bit / mono` 裸 PCM（另支持 WebSocket 流式合成），不支持调语速与断点续传；ASR 整段返回 `{text, duration_ms}`，无中间结果。
- **凭据选择顺序**（`deepseek_speech.dart`，Bridge 能力探测按连接缓存 2 分钟）：
  1. **DeepSeek 账号登录**（token 仅驻引擎，经 Bridge `POST /dsh-go/v1/speech`，能力名 `speech`，上游拒绝时回退并报 `speech/sign-in-required`）；
  2. **App 设置中的 DeepSeek API Key**（直连 `api.deepseek.com`）；
  3. **主机配置的 Key**（经 Bridge 解析 `DEEPSEEK_API_KEY`）；
  4. 均无则提示登录或填 Key。

## 2. 朗读与语音通话不变量

- **单活朗读（`read_aloud.dart`）**：同一时刻仅朗读一条回复；发新消息、切对话或进入通话均立刻停止。送 TTS 前先经 `speakable()` 剔除代码块、表格、图片与 URL（并开启服务端 `filter_markdown`）。首片到首个句末且 ≥8 字即发（降首字延迟），后续 ~120 字一片（≤300 字），最多预取 2 片。
- **语音通话**：复用能量判停（`quick`/`normal`/`patient`）与播放电平（`playLevel`）支持打断（barge-in duck）；不凭墙钟估算已听进度。
- **Android 通话路由**在接通时优先耳机。点外放时 `callSpeaker` 随请求发送 `manual: true`，关闭外放时优先切回耳机。结束通话用 `MODE_NORMAL` 释放本进程的音频模式。
- **Android 通话音频诊断**使用本次通话的 `AudioRecord`。Android 10 及以上在开始录音前注册录音配置回调，结束或打开失败即解绑。`call_mic_silenced` 的 1 和 0 表示系统暂停或恢复拾音，用户静音独立。`call_audio_focus` 记录音频焦点请求失败的 0 或系统的焦点变化整数。诊断不写入录音、设备名称或音频会话标识。
- **挂断诊断**保留 `call_ended` 的既有原因码 1–6。页面手动挂断为 0，通知栏挂断为 10，移除最近任务为 11，切换主机为 12，通话页面销毁为 13。旧版的 0 包含上述全部来源。Android 的 `callAction` 可带 `taskRemoved` 标识系统移除任务。

## 3. 端上流式识别后端（Android Sherpa-ONNX）

- **输入框离线听写**默认关闭。开启后，`VoiceInputController` 在开麦前启动已安装模型和 PCM 旁路。每次端点结束保留一段识别结果，停止时等待已排队的音频和最后一段识别完成，合并后只回填当前草稿。取消会还原原稿，模型缺失或停用会提示检查设置。录音不进入系统识别、主机或云端接口。语音通话沿用原有识别方式。
- **Provider 契约**：
  - `streamingAsrModelProvider`：管理 `download/cancel/delete/refresh`；删除模型前必须先停 PCM 旁路与识别器并等下载写盘结束。
  - `streamingAsrManifestProvider`：支持换下载源，但强校验固定 SHA-256。
  - `streamingAsrProvider`：长期 Dart isolate 运行推理；`StreamingAsrPartial` 为当前段假设，`StreamingAsrFinal` 后自动重置 stream（端点静音 1.0s，单段最长 110s）。
  - `streamingPcmCaptureProvider`：仅开启 PCM 旁路，不独立抢占麦克风或权限。
- **原生通道（`dsh/voice` + `dsh/voice/events`）**：
  - `streamingPcm({source: 'call'|'dictation', pcmSession})` 开启 / `{pcmSession}` 停止；事件发 `{type: 'pcm', bytes: Uint8List(640), rate: 16000, source, pcmSession}`（48/44.1 kHz 设备回退时连续重采样为 16 kHz / 20 ms）。
  - `voicePlatformEvents` 共享单一原生订阅；默认关闭 PCM 推送，停用/静音/旧 session 退役后的排队帧直接丢弃。
- **模型与运行时**：`sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20`（Apache-2.0，仅安装 3 个 int8 ONNX + tokens），与 App 共用单一 ORT 库。

## 最小验证命令

```bash
(cd app && flutter test test/speech/ test/voice/)
node --test runtime/tests/*speech*.test.mjs
```
