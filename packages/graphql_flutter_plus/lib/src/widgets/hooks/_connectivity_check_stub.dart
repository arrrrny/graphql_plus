// Web/default stub. On platforms without `dart:io` there is no OS lookup to
// perform: the connectivity stream itself is the signal, so the network is
// treated as reachable and the transition reconnects directly.
Future<bool> hasReachableNetwork() async => true;
