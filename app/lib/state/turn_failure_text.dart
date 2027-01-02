import '../l10n/l10n.dart';

/// Codes DSH (0.2.1-rc.4+) answers before sending anything when the model
/// itself can't be served: the official model listing says it needs a newer
/// DSH (`CLIENT_UPGRADE_REQUIRED`), or this DSH doesn't know it
/// (`MODEL_UNSUPPORTED`), or the chosen reasoning effort is unsupported.
/// Sending unchanged can't help; choose a supported effort/model or upgrade.
const modelRefusalCodes = {
  'CLIENT_UPGRADE_REQUIRED',
  'MODEL_UNSUPPORTED',
  'UNSUPPORTED_REASONING_EFFORT',
  'session/model-unavailable',
  'session/provider-models-unavailable',
};

// Older hosts sent this refusal without a specific error code.
final _sessionModelDenied = RegExp(r'^\S+/\S+ is not allowed for this Session\.?$');

/// Older hosts omit the status for AUTH. Only then inspect the message for a 403.
final _forbidden = RegExp(r'\b403\b|permission[_ ](denied|error)', caseSensitive: false);

// Some bridges group short-term throttling with exhausted credit. A bare
// 429 in a QUOTA message also occurs for insufficient_quota.
final _throttled = RegExp(
  r'\brate[ _-]?limit(?:ed|ing|[ _-]exceeded)?\b|\btoo many requests\b|限流|请求过于频繁',
  caseSensitive: false,
);

String? turnFailureCode(String? code, String? message) {
  if (message == null) return code;
  if ((code == null || code == 'UNKNOWN') && _sessionModelDenied.hasMatch(message)) return 'session/model-unavailable';
  return code == 'QUOTA' && _throttled.hasMatch(message) ? 'RATE_LIMIT' : code;
}

// Older hosts only supplied the attachment store's fixed error message.
bool attachmentUnavailable(Object? code, {String? message}) =>
    code == 'FILE_NOT_STAGED' ||
    code == 'ATTACHMENT_NOT_FOUND' ||
    code == 'ATTACHMENT_CORRUPT' ||
    message == 'Attachment object is missing.';

// Uploads carry the store code in details.reason, later turns in error.code.
String? attachmentFailureText(Object? code, {String? message}) => switch (code) {
  _ when attachmentUnavailable(code, message: message) => appL10n.chatErrAttachmentGone,
  'ATTACHMENT_WRITE_FAILED' => appL10n.stateAttachmentWriteFailed,
  'ATTACHMENT_READ_FAILED' => appL10n.chatImageReadFailed,
  'OHOS_IMAGE_CODEC_UNAVAILABLE' => appL10n.stateAttachmentCodecUnavailable,
  'IMAGE_TOO_LARGE' || 'IMAGE_TOO_MANY_PIXELS' || 'IMAGE_DIMENSION_TOO_LARGE' => appL10n.chatImageTooLarge,
  'IMAGE_REQUEST_TOO_LARGE' || 'IMAGES_TOO_LARGE' || 'TOO_MANY_IMAGES' => appL10n.stateChatImagesTooLarge,
  'INVALID_IMAGE' || 'UNSUPPORTED_IMAGE_TYPE' || 'IMAGE_TYPE_MISMATCH' => appL10n.chatReadImageFailed,
  _ => null,
};

// Host transport errors carry only a network code, never the request URL.
final _transportCause = RegExp(r'^DeepSeek Messages transport failed \(([A-Z_]+)\)$');

String _transportText(String? message) => switch (_transportCause.firstMatch(message ?? '')?.group(1)) {
  'EAI_AGAIN' || 'ENOTFOUND' => appL10n.chatErrModelDns,
  'ECONNREFUSED' => appL10n.chatErrModelRefused,
  'EHOSTUNREACH' || 'ENETUNREACH' => appL10n.chatErrModelRoute,
  'ECONNRESET' || 'EPIPE' || 'UND_ERR_SOCKET' => appL10n.chatErrModelDisconnected,
  'ETIMEDOUT' ||
  'UND_ERR_CONNECT_TIMEOUT' ||
  'UND_ERR_HEADERS_TIMEOUT' ||
  'UND_ERR_BODY_TIMEOUT' => appL10n.chatErrModelTimeout,
  'CERT_HAS_EXPIRED' ||
  'ERR_TLS_CERT_ALTNAME_INVALID' ||
  'UNABLE_TO_VERIFY_LEAF_SIGNATURE' ||
  'UNABLE_TO_GET_ISSUER_CERT_LOCALLY' ||
  'SELF_SIGNED_CERT_IN_CHAIN' ||
  'DEPTH_ZERO_SELF_SIGNED_CERT' => appL10n.chatErrModelCertificate,
  _ => appL10n.chatErrModelConnection,
};

/// 一轮出错时说明行上的短句,按错误码给;后端原文放在点开的详情里。
String turnFailureText(String? code, {String? message, int? status}) => switch (turnFailureCode(code, message)) {
  'AUTH' when status == 403 || (status == null && message != null && _forbidden.hasMatch(message)) =>
    appL10n.chatErrForbidden,
  'AUTH' || 'INVALID_CREDENTIAL' => appL10n.chatErrApiKey,
  'QUOTA' => appL10n.chatErrBalance,
  'unauthorized' => appL10n.stateSignInExpired,
  'ACCOUNT_QUOTA' || 'usage-limit-exceeded' => appL10n.chatErrAccountQuota,
  'SIWC_SIGN_IN_REQUIRED' => appL10n.chatSubscriptionExpired('OpenAI'),
  'subscription_sharing_usage_limit_exceeded' => appL10n.chatErrRateLimit,
  'RATE_LIMIT' || 'HTTP_429' || 'rate-limit-exceeded' => appL10n.chatErrRateLimit,
  'CONTEXT_WINDOW_EXCEEDED' || 'context-window-exceeded' => appL10n.chatErrContextLength,
  'HTTP_413' => appL10n.chatErrRequestTooLarge,
  'INVALID_REQUEST' when status == 413 => appL10n.chatErrRequestTooLarge,
  'SERVER' => appL10n.chatErrModelUnavailable,
  final value? when RegExp(r'^HTTP_5\d\d$').hasMatch(value) => appL10n.chatErrModelUnavailable,
  'session/model-unavailable' || 'session/provider-models-unavailable' => appL10n.stateChatModelUnavailable,
  'TIMEOUT' => appL10n.chatErrModelTimeout,
  'TRANSPORT' => _transportText(message),
  'INVALID_REQUEST' || 'HTTP_400'
      when message?.contains('The request parameter messages is invalid or missing.') == true =>
    appL10n.chatErrInvalidMessages,
  'INVALID_REQUEST' ||
  'HTTP_400' when message?.contains("Invalid 'tools': array too long.") == true => appL10n.chatErrTooManyTools,
  'EMPTY_RESPONSE' => appL10n.chatErrModelEmpty,
  // The engine is on the phone (updated with the app) or on the remote host.
  'CLIENT_UPGRADE_REQUIRED' => appL10n.chatErrEngineOutdated,
  'MODEL_UNSUPPORTED' => appL10n.chatErrModelUnsupported,
  'UNSUPPORTED_REASONING_EFFORT' => appL10n.chatErrReasoningEffortUnsupported,
  _ => attachmentFailureText(code, message: message) ?? appL10n.chatErrTurn,
};
