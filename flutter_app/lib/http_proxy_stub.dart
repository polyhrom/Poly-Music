/// Web stub: browsers natively use the OS/browser proxy & VPN stack.
Future<void> initSystemHttpProxy() async {}

Future<void> refreshSystemHttpProxy({bool force = false}) async {}

String describeActiveSystemProxy() => 'browser';
