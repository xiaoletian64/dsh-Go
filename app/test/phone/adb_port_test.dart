import 'package:dsh_app/phone/adb_port.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('bare ports, Android IPv4 and bracketed IPv6 yield only a decimal local port', () {
    expect(parseLocalAdbPort('  1 '), 1);
    expect(parseLocalAdbPort('65535'), 65535);
    expect(parseLocalAdbPort(' 192.0.2.11:34721 '), 34721);
    expect(parseLocalAdbPort('[2001:db8::1]:41800'), 41800);
    expect(parseLocalAdbPort('[::1]:43214'), 43214);
  });

  test('partial edits, invalid addresses and overlong inputs never turn into a different port', () {
    for (final value in [
      '',
      '0',
      '65536',
      '123456',
      '012345',
      '+120',
      '192.0.2.11:',
      '2001:db8::1:20',
      '192.0.2.256:3',
      '[::1]:65536',
      '[2001:db8::1',
      'example.invalid:33001',
      '192.0.2.11:33001/path',
    ]) {
      expect(parseLocalAdbPort(value), isNull, reason: value);
    }
  });
}
