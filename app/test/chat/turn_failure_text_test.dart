import 'package:dsh_app/ui/chat/widgets/turn_failure_text.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final cases = <String?, String>{
    'AUTH': 'API Key 无效或已过期',
    'INVALID_CREDENTIAL': 'API Key 无效或已过期',
    'QUOTA': '余额不足',
    'ACCOUNT_QUOTA': '账号额度已用完',
    'RATE_LIMIT': '请求太频繁，稍后再试',
    'CONTEXT_WINDOW_EXCEEDED': '对话太长。若 /compact 也失败，请新建对话或换模型',
    'SERVER': '模型服务暂时不可用',
    'HTTP_413': '请求太大，请缩短内容或减少附件后重试',
    'HTTP_503': '模型服务暂时不可用',
    'TIMEOUT': '模型响应超时',
    'TRANSPORT': '没能连上模型服务',
    'EMPTY_RESPONSE': '模型没有返回内容',
    'OHOS_IMAGE_CODEC_UNAVAILABLE': '引擎的图片编解码器不可用',
    'ATTACHMENT_NOT_FOUND': '原附件已失效，请重新添加',
    // DSH 0.2.1-rc.4's listed-catalog refusals (llm-deepseek refuseListedModel).
    'CLIENT_UPGRADE_REQUIRED': '这个模型需要新版引擎',
    'MODEL_UNSUPPORTED': '当前模型不可用',
    'UNSUPPORTED_REASONING_EFFORT': '当前模型不支持这个思考深度，请换一档或换模型',
    null: '本轮出错了',
    'unknown: raw exception': '本轮出错了',
  };
  for (final entry in cases.entries) {
    test('${entry.key}', () => expect(turnFailureText(entry.key), entry.value));
  }

  test('specific network causes do not turn other failures into connection errors', () {
    const causes = {
      'ENOTFOUND': '域名',
      'EAI_AGAIN': '域名',
      'ECONNREFUSED': '拒绝连接',
      'ENETUNREACH': '网络',
      'UND_ERR_SOCKET': '中断',
      'ECONNRESET': '中断',
      'UND_ERR_CONNECT_TIMEOUT': '超时',
      'CERT_HAS_EXPIRED': '证书',
    };
    for (final MapEntry(:key, :value) in causes.entries) {
      final message = 'DeepSeek Messages transport failed ($key)';
      expect(turnFailureText('TRANSPORT', message: message), contains(value));
      expect(turnFailureText('AUTH', message: message), turnFailureText('AUTH'));
    }
    for (final message in ['unknown network (ENOTFOUND)', 'DeepSeek Messages transport failed (INTERNAL)']) {
      expect(turnFailureText('TRANSPORT', message: message), turnFailureText('TRANSPORT'));
    }
  });

  test('a provider can report throttling as QUOTA without exhausting the balance', () {
    for (final message in ['rate_limit_exceeded', '429 Too Many Requests', 'Rate limit reached', '接口被限流']) {
      expect(turnFailureText('QUOTA', message: message), turnFailureText('RATE_LIMIT'));
    }
    for (final message in ['429 insufficient_quota', '用户余额不足', 'HTTP 402']) {
      expect(turnFailureText('QUOTA', message: message), '余额不足');
    }
    expect(turnFailureText('HTTP_429'), turnFailureText('RATE_LIMIT'));
    expect(turnFailureText('ACCOUNT_QUOTA', message: 'rate limit reached'), '账号额度已用完');
  });

  test('typed status distinguishes otherwise generic request and permission failures', () {
    expect(turnFailureText('INVALID_REQUEST', status: 413), turnFailureText('HTTP_413'));
    expect(turnFailureText('INVALID_REQUEST', status: 400), turnFailureText(null));
    expect(turnFailureText('AUTH', status: 403), '凭据不可用或权限不足');
    expect(turnFailureText('AUTH', status: 401, message: 'trace 403'), 'API Key 无效或已过期');
  });

  test('only a tools-array rejection points to on-demand loading', () {
    const reason = "Invalid 'tools': array too long. Expected an array with maximum length 128";
    for (final code in ['INVALID_REQUEST', 'HTTP_400']) {
      expect(turnFailureText(code, message: reason), contains('用到时再加载'));
      expect(turnFailureText(code, message: reason.replaceFirst('tools', 'messages')), turnFailureText(code));
    }
    expect(turnFailureText('AUTH', message: reason), turnFailureText('AUTH'));
  });

  test('only a model refusal from this session offers a different model', () {
    const message = 'custom-route/example is not allowed for this Session';
    for (final code in ['UNKNOWN', null, 'session/model-unavailable']) {
      expect(turnFailureText(code, message: message), '这个模型现在用不了');
      expect(modelRefusalCodes, contains(turnFailureCode(code, message)));
    }
    expect(turnFailureText('AUTH', message: message), turnFailureText('AUTH'));
    expect(turnFailureText('UNKNOWN', message: 'tool is not allowed for this Session'), turnFailureText('UNKNOWN'));
  });

  test('a rejected messages parameter is actionable without guessing the rejected turn', () {
    const message = '400: {"code":20015,"message":"The request parameter messages is invalid or missing."}';
    for (final code in ['HTTP_400', 'INVALID_REQUEST']) {
      expect(turnFailureText(code, message: message), contains('消息格式'));
      expect(turnFailureText(code, message: message.replaceFirst('messages', 'other')), turnFailureText(code));
    }
    expect(turnFailureText('AUTH', message: message), turnFailureText('AUTH'));
  });

  group('AUTH says which kind', () {
    for (final message in const [
      '403 {"error":{"type":"permission_denied"}}',
      'OpenAI API error: 403 forbidden',
      'permission_error: this key cannot use this model',
    ]) {
      test(message, () => expect(turnFailureText('AUTH', message: message), '凭据不可用或权限不足'));
    }
    for (final message in const [null, '', '401 invalid api key', 'authentication_error: expired']) {
      test('$message', () => expect(turnFailureText('AUTH', message: message), 'API Key 无效或已过期'));
    }
    test('the message only matters for AUTH', () {
      expect(turnFailureText('INVALID_CREDENTIAL', message: '403'), 'API Key 无效或已过期');
      expect(turnFailureText('SERVER', message: '403'), turnFailureText('SERVER'));
    });
  });
}
