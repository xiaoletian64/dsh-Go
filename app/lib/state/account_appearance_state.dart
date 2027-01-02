import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

/// Presentation only. The Host profile and the identity used for billing stay unchanged.
class AccountAppearance {
  const AccountAppearance({this.nickname, this.avatar});

  final String? nickname;
  final Uint8List? avatar;
}

final accountAppearanceDirectoryProvider = Provider<Future<Directory>>(
  (ref) async => Directory('${(await getApplicationSupportDirectory()).path}/account_appearance'),
);

final accountAppearanceProvider = AsyncNotifierProvider.autoDispose
    .family<AccountAppearanceController, AccountAppearance, String>(
      AccountAppearanceController.new,
      retry: (_, _) => null,
    );

class AccountAppearanceController extends AsyncNotifier<AccountAppearance> {
  AccountAppearanceController(this.id);
  final String id;
  late File _file;

  @override
  Future<AccountAppearance> build() async {
    final directory = await ref.watch(accountAppearanceDirectoryProvider);
    _file = File('${directory.path}/${sha256.convert(utf8.encode(id))}.json');
    if (!await _file.exists()) return const AccountAppearance();
    final data = jsonDecode(await _file.readAsString()) as Map;
    final avatar = data['avatar'] as String?;
    return AccountAppearance(
      nickname: data['nickname'] as String?,
      avatar: avatar == null ? null : base64Decode(avatar),
    );
  }

  Future<void> save(AccountAppearance appearance) async {
    await future;
    // Publish the nickname and the small, metadata-free thumbnail together.
    if (appearance.nickname == null && appearance.avatar == null) {
      if (await _file.exists()) await _file.delete();
    } else {
      await _file.parent.create(recursive: true);
      final temp = File('${_file.path}.part');
      try {
        await temp.writeAsString(
          jsonEncode({
            'nickname': appearance.nickname,
            if (appearance.avatar case final bytes?) 'avatar': base64Encode(bytes),
          }),
          flush: true,
        );
        await temp.rename(_file.path);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    }
    if (ref.mounted) state = AsyncData(appearance);
  }
}
