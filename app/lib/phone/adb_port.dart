/// Android shows a local address next to both wireless debugging ports.
/// Only the decimal port ever reaches the local connection or pairing method.
int? parseLocalAdbPort(String input) {
  final text = input.trim();
  final separator = text.lastIndexOf(':');
  if (separator >= 0) {
    final host = text.substring(0, separator);
    try {
      if (host.startsWith('[') && host.endsWith(']')) {
        Uri.parseIPv6Address(host.substring(1, host.length - 1));
      } else {
        Uri.parseIPv4Address(host);
      }
    } on FormatException {
      return null;
    }
  }
  final digits = text.substring(separator + 1);
  if (!RegExp(r'^[0-9]{1,5}$').hasMatch(digits)) return null;
  final port = int.parse(digits);
  return port > 0 && port <= 65535 ? port : null;
}
