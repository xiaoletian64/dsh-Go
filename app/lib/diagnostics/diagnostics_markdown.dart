// The diagnostics snapshot as one compact Markdown file. The app writes it
// inside the engine's rootfs (`$DSH_HOME/dsh-app/diagnostics.md`) so the
// agent there can read it by itself when the person reports a problem.

import 'dart:convert';

import '../state/app_info.dart';
import 'diagnostics_bundle.dart';
import 'diagnostics_channel.dart';
import 'redact.dart';

/// Most lines kept from each log tail (the model reads this file, not a zip).
const diagnosticsEngineLines = 80;
const diagnosticsFailureLines = 60;
const diagnosticsErrorLines = 10;
const diagnosticsSystemImeEvents = 12;

/// Hard cap: a diagnostics file that costs more context than this is no
/// longer worth reading. The zip export stays available for everything else.
const diagnosticsMarkdownBytes = 16 * 1024;

/// Renders [s]. Pure: tests build a snapshot and compare, secrets go through
/// [redactDiagnostics] on the way out. The UTF-8 budget includes the notice.
String diagnosticsMarkdown(DiagnosticsSnapshot s, {int maxBytes = diagnosticsMarkdownBytes}) {
  final b = StringBuffer()
    ..writeln('# DSH Go 本机诊断')
    ..writeln()
    ..writeln('> App 写在引擎里的环境快照，给排查问题用；已脱敏。生成时间：${_time(s.at)}。')
    ..writeln();
  _systemIme(b, s);
  _environment(b, s);
  _evidence(b, s);
  _connection(b, s);
  _phone(b, s);
  _performance(b, s);
  _errors(b, s);
  _log(b, '引擎日志（尾部）', s.engineLog, diagnosticsEngineLines);
  _log(b, '失败前后的日志（尾部）', s.failureLog, diagnosticsFailureLines);
  final text = redactDiagnostics(b.toString());
  final bytes = utf8.encode(text);
  if (bytes.length <= maxBytes) return text;
  const notice = '\n…（诊断文件过长，已截断；完整内容用 设置 → 诊断 的导出包）\n';
  final noticeBytes = utf8.encode(notice);
  final contentBudget = maxBytes - noticeBytes.length;
  if (contentBudget < 0) return _utf8Prefix(noticeBytes, maxBytes);
  return '${_utf8Prefix(bytes, contentBudget)}$notice';
}

String _utf8Prefix(List<int> bytes, int budget) {
  var end = budget;
  // Both callers pass a budget below the encoded length. Back up to the
  // start of a scalar when the cut would keep only some of its bytes.
  while (end > 0 && (bytes[end] & 0xc0) == 0x80) {
    end--;
  }
  return utf8.decode(bytes.sublist(0, end));
}

void _systemIme(StringBuffer b, DiagnosticsSnapshot s) {
  final evidence = s.systemIme;
  if (evidence == null) return;
  final at = DateTime.fromMillisecondsSinceEpoch(evidence.capturedAt, isUtc: true);
  if (evidence.source == 'ohosWindowGeometry') {
    b
      ..writeln('## 本应用键盘几何（手动导出，ohosWindowGeometry）')
      ..writeln('- capturedAt: ${at.toIso8601String()} · code: ${evidence.code} · events: ${evidence.events.length}')
      ..writeln('- 仅本应用主窗口回调；最近120秒、最多64条；坐标与尺寸单位px。时间戳是回调收到时间，不是系统动作发生时间。')
      ..writeln('- 不含输入内容或系统日志；不能据此推断其他窗口、完整浮动键盘轨迹或系统输入法内部状态。');
    if (evidence.events.isEmpty) {
      b.writeln('- 没有可用记录；空记录或失败不能证明键盘行为正常。');
    } else {
      final recent = evidence.events.reversed.take(diagnosticsSystemImeEvents).toList().reversed;
      b.writeln('- 最近${recent.length}条，ZIP保留完整有界记录；同毫秒条目按回调收到顺序排列：');
      for (final event in recent) {
        b.writeln('  - ${event.timestamp} ${event.event} geometry=${jsonEncode(event.geometry)}');
      }
    }
    b.writeln();
    return;
  }

  b
    ..writeln('## System IME evidence (manual, privilegedIme)')
    ..writeln('- capturedAt: ${at.toIso8601String()} · code: ${evidence.code} · events: ${evidence.events.length}')
    ..writeln('- Fixed events only; preceding 120 seconds, maximum 64. Retained capture, not live monitoring.')
    ..writeln('- Requests do not prove keyboard visibility. fromUser=null means unknown, not false.');
  if (evidence.events.isEmpty) {
    b.writeln('- No usable events: empty/failed capture is NOT evidence that the system behaved normally.');
  } else {
    final recent = evidence.events.reversed.take(diagnosticsSystemImeEvents).toList().reversed;
    b.writeln('- Most recent ${recent.length} events (ZIP contains the full bounded capture):');
    for (final event in recent) {
      b.writeln(
        '  - ${event.timestamp} ${event.event} fromUser=${event.fromUser} reason=${event.reason} origin=${event.origin}',
      );
    }
  }
  b.writeln();
}

void _environment(StringBuffer b, DiagnosticsSnapshot s) {
  final st = s.status;
  final preferred = st.tawcEngineEnabled
      ? 'tawcroot'
      : st.directEngineEnabled
      ? 'direct'
      : st.directEngineAvailable || st.tawcEngineAvailable
      ? 'proot'
      : null;
  final last = st.launchSelectedMode;
  final launch =
      st.currentExecutionMode ??
      (last == null ? '${preferred ?? '未知'}（未观测）' : '上次选择 $last${preferred == null ? '' : ' · 下次普通启动 $preferred'}');
  final app = s.native.app;
  final device = s.native.device;
  final manifest = s.native.manifest;
  b
    ..writeln('## 环境')
    ..writeln('- App：${_join([AppInfo.version, app['versionName'], app['versionCode']?.toString()])}')
    ..writeln('- 设备：${_join([device['manufacturer'], device['brand'], device['model'], _android(device)], mono: true)}')
    ..writeln('- 设备资源：${_join([_mb(device['memoryMb'], '内存'), _mb(device['freeStorageMb'], '剩余存储')])}')
    ..writeln('- ABI：${st.abi ?? '—'}');
  final display = device['display'];
  if (display is Map) {
    final d = {for (final e in display.entries) '${e.key}': e.value};
    b.writeln(
      '- 显示：${_join([if (d['widthPx'] != null && d['heightPx'] != null) '${d['widthPx']}×${d['heightPx']}', if (d['densityDpi'] != null) '${d['densityDpi']}dpi', if (d['density'] != null) '${d['density']}×', if (d['fontScale'] != null) '字号 ${d['fontScale']}'])}',
    );
    if (d['refreshMode'] case final String mode) {
      final rates = _join([
        mode,
        for (final (key, label) in const [
          ('reportedHz', '系统报告'),
          ('maxHz', '同分辨率最高'),
          ('requestedHz', '最近请求'),
          ('beforeReleaseHz', '释放前报告'),
        ])
          if (d[key] case final num hz) '$label ${hz.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '')} Hz',
      ]);
      b.writeln('- 刷新率：$rates');
    }
  }
  if (manifest.isNotEmpty) {
    b.writeln(
      '- 内置运行时：${_join([manifest['runtimeVersion'], manifest['dshVersion'], manifest['nodeVersion']], mono: true)}',
    );
  }
  b
    ..writeln(
      '- 运行时状态：${st.phase.name} · 模式 ${st.mode.name}'
      '${st.safeState.name != 'off' ? ' · 安全模式 ${st.safeState.name}${st.safeReason == null ? '' : '（${st.safeReason}）'}' : ''}'
      '${st.strikes > 0 ? ' · 连续失败 ${st.strikes}' : ''}',
    )
    ..writeln(
      '- 版本：内置 ${_short(st.bundledVersion)} · 已装 ${_short(st.installedVersion)} · DSH ${st.dshVersion ?? '—'} · Node ${st.nodeVersion ?? '—'}',
    )
    ..writeln(
      '- 启动方式：$launch'
      '${st.launchFailureReason == null ? '' : ' · 最近失败 ${st.launchFailureReason}'}'
      '${st.directEngineFallbackReason == null ? '' : ' · 回退 ${st.directEngineFallbackReason}'}',
    )
    ..writeln('- 引擎地址：${st.baseUrl ?? '—'}（token 不回传）');
  if (st.tawcFallbackExitCode case final code?) b.writeln('- 兼容启动前的 tawcroot 退出码 $code');
  if (st.lastAutoRestart case final restart?) {
    final at = DateTime.fromMillisecondsSinceEpoch(restart['at']!);
    b.writeln(
      '- 最近一次自动重启安排（本进程） ${_time(at)} · 退出码 ${restart['exitCode']}'
      '${restart['upSeconds'] == null ? '' : ' · 已运行 ${restart['upSeconds']} 秒'}'
      ' · 10 分钟内第 ${restart['attempt']} 次 · 等待 ${restart['delaySeconds']} 秒',
    );
  }
  if (st.error case final error? when error.isNotEmpty) b.writeln('- 最近错误：$error');
  if (st.networkBlocked) b.writeln('- 系统限制联网：${_time(st.networkBlockedAt ?? s.at)} 起');
  b
    ..writeln()
    ..writeln('## 设置')
    ..writeln(
      '- API Key：${s.settings.hasApiKey ? '已设置' : '未设置'} · 自定义服务商 ${s.settings.customProviderIds.length}'
      ' · 主题 ${s.settings.themeMode.name} · 对话字号 ${s.settings.chatTextScale}',
    )
    ..writeln(
      '- 自动起本机引擎 ${s.settings.autoStartLocal} · 自动批准命令 ${s.settings.autoApproveCommands}'
      ' · 手机存储 ${s.settings.phoneStorage} · 完成后收起过程 ${s.settings.foldCompletedTurns}'
      ' · 可视化回复 ${s.settings.visualReplies}'
      '${s.stopOnTaskRemoval == null ? '' : ' · 划掉任务时停止本机引擎 ${s.stopOnTaskRemoval}'}',
    )
    ..writeln();
}

void _connection(StringBuffer b, DiagnosticsSnapshot s) {
  b.writeln('## 连接');
  final entries = s.connection.entries
      .where((e) => e.key != 'history' && e.value != null && '${e.value}'.isNotEmpty)
      .toList();
  if (entries.isEmpty) {
    b.writeln('- 没有正在观察的连接');
  } else {
    for (final e in entries) {
      b.writeln('- ${e.key}：${e.value}');
    }
  }
  final history = s.connection['history'];
  if (history is Map && history['events'] is List) {
    b.writeln('- 已观察的连接历史（已丢弃 ${history['dropped']} 条；不代表观察间隙的完整时序）：');
    for (final event in (history['events'] as List).whereType<Map>()) {
      final fields = [
        '#${event['sequence']}',
        'at=${event['observedAtEpochMs']}',
        '+${event['elapsedMs']}ms',
        '${event['phase']}',
        if (event['step'] != null) '${event['step']}',
        'attempt=${event['attempt']}',
        if (event['transport'] != null) 'transport=${event['transport']}',
        if (event['fallbackReason'] != null) 'fallback=${event['fallbackReason']}',
        if (event['directTiming'] case final Map direct)
          for (final stage in const [
            'requestAtEpochMs',
            'acceptedAtEpochMs',
            'iceLookupMs',
            'budgetMs',
            'offerAtEpochMs',
            'answerAtEpochMs',
            'localHostCandidateAtEpochMs',
            'remoteHostCandidateAtEpochMs',
          ])
            if (direct[stage] case final int ms) 'direct.$stage=$ms',
        if (event['errorKind'] != null) 'error=${event['errorKind']}',
        if (event['retryable'] != null) 'retryable=${event['retryable']}',
        if (event['reasonCode'] != null) 'reason=${event['reasonCode']}',
        if (event['closeCode'] case final int code) 'ws=$code',
      ];
      b.writeln('- ${fields.join(' · ')}');
    }
  }
  b.writeln();
}

void _phone(StringBuffer b, DiagnosticsSnapshot s) {
  b.writeln('## 手机操控（本机）');
  final phone = s.phone;
  if (!phone.ready) {
    b.writeln('- 手机状态不可用');
  } else {
    b.writeln('- 手机操控开关：${phone.enabled} · 桥接监听：${phone.bridgeListening}');
    if (s.iosLink == null) {
      if (phone.confirmMode case final mode?) b.writeln('- 屏幕确认方式（设置值）：${mode.name}');
      b.writeln('- 无障碍开关：${phone.a11y.enabled} · 服务已连接：${phone.a11y.serviceConnected}');
      if (phone.taskCounts case final tasks?) {
        b.writeln('- 活跃任务：${tasks.active} · 其中本轮免确认：${tasks.waived} · 等待资源：${tasks.waiting} · 已停止：${tasks.stopped}');
      }
      if (phone.parkedDisplayCounts case final parked?) {
        final bg = phone.background;
        b.writeln('- 后台屏通道：${bg.effectiveMode.name} · 就绪：${bg.effectiveReady}（不代表本轮已授权）');
        if (bg.parallelism case final slots?) {
          b.write('- 已占用：${slots.heldSlots} · 当前容量：${slots.effectiveLimit}');
          if (slots.reason case final reason?) b.write(' · $reason');
          b.writeln();
        }
        b.writeln('- 暂存：${parked.total} · 回收中：${parked.releasing} · 清理失败：${phone.cleanupTasks.length}');
      }
    }
  }
  if (s.iosLink case final link?) {
    b.writeln(link['observed'] == true ? '- iOS 开发者连接（设置页最近状态，未测试实际操作）：${jsonEncode(link)}' : '- iOS 开发者连接：尚未观察到状态');
  }
  b.writeln();
}

void _performance(StringBuffer b, DiagnosticsSnapshot s) {
  b.writeln('## 性能');
  final p = s.performance;
  if (p.isEmpty) {
    b.writeln('- 没有采样');
  } else {
    for (final e in p.entries) {
      final value = e.value;
      if (value is Map) {
        b.writeln('- ${e.key}：${value.entries.map((x) => '${x.key}=${x.value}').join(' ')}');
      } else {
        b.writeln('- ${e.key}：$value');
      }
    }
  }
  b.writeln();
}

void _evidence(StringBuffer b, DiagnosticsSnapshot s) {
  if (s.native.evidence.isEmpty) return;
  final evidence = diagnosticEvidenceFacts(s.native.evidence);
  b.writeln('## App 故障证据（跨重启保留）');
  b.writeln('- 可用性：${jsonEncode(evidence['availability'])}');
  for (final key in ['processExits', 'appErrors', 'voiceStages']) {
    final rows = evidence[key];
    if (rows is! List) continue;
    final tail = rows.reversed.take(key == 'voiceStages' ? 8 : 3).toList().reversed;
    for (final row in tail) {
      b.writeln('- $key：${jsonEncode(row)}');
    }
  }
  b.writeln('- 无记录或系统不提供记录，不代表没有发生故障；退出原因不等于完整崩溃堆栈。');
  b.writeln();
}

void _errors(StringBuffer b, DiagnosticsSnapshot s) {
  if (s.appErrors.isEmpty) return;
  b.writeln('## 最近错误（App 内捕获）');
  for (final e in s.appErrors.reversed.take(diagnosticsErrorLines).toList().reversed) {
    final frame = e.sourceLocations.where((s) => s.startsWith('package:dsh_app/') || s.startsWith('aot:')).firstOrNull;
    b.write('- ${_time(e.at)} · ${e.source.name}：${_firstLine(e.message)}');
    if (e.count > 1) b.write(' × ${e.count}');
    b.writeln(frame == null ? '' : ' · `$frame`');
  }
  b.writeln();
}

void _log(StringBuffer b, String title, List<String> lines, int maxLines) {
  if (lines.isEmpty) return;
  final tail = lines.length <= maxLines ? lines : lines.sublist(lines.length - maxLines);
  b
    ..writeln('## $title（${lines.length} 行，取最后 ${tail.length} 行）')
    ..writeln('```log')
    ..writeln(tail.join('\n'))
    ..writeln('```')
    ..writeln();
}

String _join(List<Object?> parts, {bool mono = false}) {
  final text = parts.where((p) => p != null && '$p'.trim().isNotEmpty).map((p) => '$p'.trim()).join(' · ');
  return mono && text.isNotEmpty ? '`$text`' : text;
}

String _android(Map<String, Object?> device) {
  final version = device['android'];
  final sdk = device['sdkInt'];
  if (version == null && sdk == null) {
    // HarmonyOS names them itself (OhosDeviceFacts.ets).
    final os = device['osVersion'];
    final api = device['apiVersion'];
    if (os == null && api == null) return '';
    return os == null ? 'API $api' : '$os${api == null ? '' : ' (API $api)'}';
  }
  return version == null ? 'SDK $sdk' : 'Android $version${sdk == null ? '' : ' (SDK $sdk)'}';
}

String _mb(Object? value, String label) {
  if (value is! num) return '';
  return '$label ${value.round()} MB';
}

String _short(String? version) => version == null ? '—' : (version.length > 22 ? version.substring(0, 22) : version);

String _time(DateTime at) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${at.year}-${two(at.month)}-${two(at.day)} ${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
}

String _firstLine(String text) {
  final line = text.split('\n').first.trim();
  return line.length <= 240 ? line : '${line.substring(0, 240)}…';
}
