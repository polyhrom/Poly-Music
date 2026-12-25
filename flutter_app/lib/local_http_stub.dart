import 'package:http/http.dart' as http;

/// Web stub: browsers do not connect to an embedded loopback proxy.
http.Client createLocalDirectHttpClient() => http.Client();
