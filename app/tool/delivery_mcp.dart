// The desktop helper's Model Context Protocol server (stdio): AI tools start
// `dropdrawer-push mcp` and send JSON-RPC, one message per line. stdout
// carries protocol messages only. Like the helper's command line it can only
// read the desktop app's status and upload one file; the account stays in the
// app. Same tool names and shapes as the CLI's `dropdrawer mcp`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

const protocolVersions = ['2025-06-18', '2025-03-26', '2024-11-05'];
const serverVersion = '1';

const tools = [
  {
    'name': 'push_file',
    'description':
        "Upload one local file the user asked for to their DropDrawer, through the DropDrawer desktop app, so their other devices can download it.",
    'inputSchema': {
      'type': 'object',
      'properties': {
        'path': {'type': 'string', 'description': 'Path of a regular local file'},
      },
      'required': ['path'],
      'additionalProperties': false,
    },
  },
  {
    'name': 'desktop_status',
    'description':
        'Check that the DropDrawer desktop app is running and signed in, and whether it may upload files.',
    'inputSchema': {
      'type': 'object',
      'properties': {},
      'additionalProperties': false,
    },
  },
];

/// A tool call the arguments don't fit.
class BadArguments implements Exception {
  final String message;
  const BadArguments(this.message);
}

/// Runs one tool; throws [BadArguments] or any error carrying a `code`.
typedef ToolRunner = Future<Object?> Function(String name, Map<String, dynamic> args);

/// Turns a tool failure into what the AI tool sees.
typedef ErrorReport = Map<String, Object?> Function(Object error);

Map<String, Object?> _result(Object? payload, {bool error = false}) => {
  'content': [
    {'type': 'text', 'text': jsonEncode(payload)},
  ],
  'isError': error,
};

/// Checks [args] against the tool's schema: no unknown keys, a non-empty
/// `path` for `push_file`.
Map<String, dynamic> checkArguments(String name, Object? args) {
  if (args is! Map<String, dynamic>) throw const BadArguments('arguments must be an object');
  final tool = tools.firstWhere((t) => t['name'] == name);
  final allowed = ((tool['inputSchema'] as Map)['properties'] as Map).keys.toSet();
  final extra = args.keys.where((k) => !allowed.contains(k)).toList()..sort();
  if (extra.isNotEmpty) throw BadArguments('unknown arguments: ${extra.join(', ')}');
  if (name == 'push_file') {
    final path = args['path'];
    if (path is! String || path.trim().isEmpty) throw const BadArguments('path must be a non-empty string');
  }
  return args;
}

/// The reply to one JSON-RPC message, or null for a notification.
Future<Map<String, Object?>?> handle(Object? message, ToolRunner run, ErrorReport report) async {
  if (message is! Map<String, dynamic> || message['jsonrpc'] != '2.0' || message['method'] is! String) {
    return {
      'jsonrpc': '2.0',
      'id': null,
      'error': {'code': -32600, 'message': 'Invalid Request'},
    };
  }
  if (!message.containsKey('id')) return null;
  final id = message['id'], method = message['method'] as String;
  final params = message['params'] is Map<String, dynamic> ? message['params'] as Map<String, dynamic> : const {};
  Map<String, Object?> ok(Object? result) => {'jsonrpc': '2.0', 'id': id, 'result': result};
  Map<String, Object?> fail(int code, String text) => {
    'jsonrpc': '2.0',
    'id': id,
    'error': {'code': code, 'message': text},
  };

  switch (method) {
    case 'initialize':
      final asked = params['protocolVersion'];
      return ok({
        'protocolVersion': protocolVersions.contains(asked) ? asked : protocolVersions.first,
        'capabilities': {
          'tools': {'listChanged': false},
        },
        'serverInfo': {'name': 'dropdrawer', 'version': serverVersion},
        'instructions': 'Use these tools only for files the user asked to send.',
      });
    case 'ping':
      return ok(<String, Object?>{});
    case 'tools/list':
      return ok({'tools': tools});
    case 'tools/call':
      final name = params['name'];
      if (name is! String || !tools.any((t) => t['name'] == name)) return fail(-32602, 'Unknown tool: $name');
      try {
        return ok(_result(await run(name, checkArguments(name, params['arguments'] ?? <String, dynamic>{}))));
      } on BadArguments catch (e) {
        return ok(
          _result({
            'error': {'code': 'invalid_arguments', 'message': e.message},
          }, error: true),
        );
      } catch (e) {
        return ok(_result({'error': report(e)}, error: true));
      }
  }
  return fail(-32601, 'Method not found: $method');
}

/// Serves until stdin closes. Messages are handled one at a time, in order.
Future<void> serve(ToolRunner run, ErrorReport report, {Stream<List<int>>? input, IOSink? output}) async {
  final out = output ?? stdout;
  final lines = (input ?? stdin).transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    if (line.trim().isEmpty) continue;
    Object? message;
    Map<String, Object?>? reply;
    try {
      message = jsonDecode(line);
    } on FormatException {
      reply = {
        'jsonrpc': '2.0',
        'id': null,
        'error': {'code': -32700, 'message': 'Parse error'},
      };
    }
    reply ??= await handle(message, run, report);
    if (reply != null) {
      out.writeln(jsonEncode(reply));
      await out.flush();
    }
  }
}
