part of 'drawer_controller.dart';

/// A dropped file that has not become a drawer item yet.
class PendingDrop {
  final String id;
  final String name;

  PendingDrop({required this.id, required this.name});
}

/// User-facing text for an error from [ApiClient] or the controller: drops the
/// `HttpException:` / `HTTP 4xx:` / `Bad state:` prefixes and keeps the server's message.
String describeError(Object error) {
  final message = _serverMessage(error);
  if (message != null) return message;
  return error
      .toString()
      .replaceFirst('HttpException: ', '')
      .replaceFirst('Bad state: ', '');
}

/// Body of an `HttpException('HTTP <code>: <body>')` from [ApiClient], if any.
String? _serverMessage(Object error) {
  final text = error.toString();
  final idx = text.indexOf(RegExp(r'HTTP \d{3}: '));
  if (idx < 0) return null;
  final body = text
      .substring(idx)
      .replaceFirst(RegExp(r'HTTP \d{3}: '), '')
      .trim();
  return body.isEmpty ? null : body;
}
