import 'dart:io';

/// Android's connectivity state cannot be trusted, so an offline->online
/// transition is validated with a real DNS lookup before reconnecting.
/// Returns false when the lookup fails (no real connection); the caller then
/// keeps the offline state instead of resubscribing.
Future<bool> hasReachableNetwork() async {
  if (!Platform.isAndroid) return true;
  try {
    final result = await InternetAddress.lookup('google.com');
    return result.isNotEmpty && result.first.rawAddress.isNotEmpty;
  } on SocketException {
    return false;
  }
}
