import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

class _Request extends PlatformWebViewPermissionRequest {
  _Request(WebViewPermissionResourceType type) : super(types: {type});

  final answers = <bool>[];

  @override
  Future<void> grant() async => answers.add(true);

  @override
  Future<void> deny() async => answers.add(false);
}

mixin WebPermissionFake on PlatformWebViewController {
  void Function(PlatformWebViewPermissionRequest request)? _permission;

  @override
  Future<void> setOnPlatformPermissionRequest(void Function(PlatformWebViewPermissionRequest) callback) async {
    _permission = callback;
  }

  List<bool> requestMedia(WebViewPermissionResourceType type) {
    final request = _Request(type);
    _permission?.call(request);
    return request.answers;
  }
}
