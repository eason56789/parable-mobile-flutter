/// Parable HTTP + SSE transport.
///
/// Parable has no CORS layer, no cookie auth and no RPC envelope: it is a
/// plain JSON API guarded by `X-Parable-Token`. The `EventSource` cannot set
/// headers, so the SSE stream carries the token as a query parameter
/// (`?token=`); every other request uses the header.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Raised when Parable answers with a non-2xx status.
class ParableHttpException implements Exception {
  ParableHttpException(this.statusCode, this.message, {this.body});

  final int statusCode;
  final String message;
  final String? body;

  @override
  String toString() => 'ParableHttpException($statusCode): $message';
}

/// A Parable server-sent event.
class ParableEvent {
  const ParableEvent(this.type, this.data, {this.seq = 0});

  final String type;
  final Map<String, Object?> data;

  /// Global monotonic sequence; `0` for synthetic events.
  final int seq;

  String? get sessionId => data['sessionId'] is String ? data['sessionId'] as String : null;
  String? get turnId => data['turnId'] is String ? data['turnId'] as String : null;
}

/// Plain JSON client for one Parable server.
class ParableHttp {
  ParableHttp({
    required this.baseUri,
    required this.token,
    HttpClient? client,
    this.timeout = const Duration(seconds: 30),
  }) : _client = client ?? HttpClient();

  final Uri baseUri;
  final String token;
  final Duration timeout;
  final HttpClient _client;

  /// Builds the URL for an API path, adding the token when [withToken] is set.
  Uri url(String path, {bool withToken = false, Map<String, String>? query}) {
    final base = baseUri.toString().replaceFirst(RegExp(r'/+$'), '');
    final params = <String, String>{...?query};
    if (withToken) params['token'] = token;
    final uri = Uri.parse('$base$path');
    if (params.isEmpty) return uri;
    return uri.replace(queryParameters: {...uri.queryParameters, ...params});
  }

  /// `GET` a JSON document.
  Future<Map<String, Object?>> getJson(String path, {Map<String, String>? query}) async {
    final response = await _send('GET', path, query: query);
    return decodeJsonObject(response.body);
  }

  /// `POST` a JSON body and read a JSON response.
  Future<Map<String, Object?>> postJson(
    String path,
    Map<String, Object?> body, {
    Map<String, String>? query,
  }) async {
    final response = await _send('POST', path, body: body, query: query);
    return decodeJsonObject(response.body);
  }

  /// `PATCH` a JSON body and read a JSON response.
  Future<Map<String, Object?>> patchJson(
    String path,
    Map<String, Object?> body, {
    Map<String, String>? query,
  }) async {
    final response = await _send('PATCH', path, body: body, query: query);
    return decodeJsonObject(response.body);
  }

  /// `DELETE` and read a JSON response (Parable may answer `{}`).
  Future<Map<String, Object?>> deleteJson(String path, {Map<String, String>? query}) async {
    final response = await _send('DELETE', path, query: query);
    return decodeJsonObject(response.body);
  }

  Future<_BufferedResponse> _send(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
  }) async {
    final request = await _client.openUrl(method, url(path, query: query));
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    // The token always travels in the header; the query form is only for
    // endpoints that cannot set headers (the SSE stream).
    request.headers.set('X-Parable-Token', token);
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close().timeout(timeout);
    final text = await response.transform(utf8.decoder).join();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ParableHttpException(
        response.statusCode,
        _errorMessage(text) ?? 'request failed',
        body: text,
      );
    }
    return _BufferedResponse(response.statusCode, text);
  }

  static String? _errorMessage(String body) {
    if (body.isEmpty) return null;
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['error'] is String) return decoded['error'] as String;
    } on FormatException {
      // Not JSON; fall through.
    }
    return body.length > 200 ? '${body.substring(0, 200)}…' : body;
  }

  /// Opens the SSE stream and yields events until the server closes it.
  ///
  /// [since] resumes from a sequence number; the server replays what it
  /// still has and then continues live. The stream is expected to be
  /// long-lived, so it is not bounded by [timeout].
  Stream<ParableEvent> events({int? since, String? session}) async* {
    // A dedicated client: tearing down the event stream must not break the
    // REST calls that share [client].
    final client = HttpClient();
    try {
      yield* _eventsFrom(client, since: since, session: session);
    } finally {
      client.close(force: true);
    }
  }

  /// The event stream over a caller-owned [client].
  ///
  /// The carrier uses this so it can close the event socket without touching
  /// the REST client it shares with the rest of the transport.
  Stream<ParableEvent> eventsOn(
    HttpClient client, {
    int? since,
    String? session,
  }) {
    return _eventsFrom(client, since: since, session: session);
  }

  /// The event stream over a dedicated [client].
  Stream<ParableEvent> _eventsFrom(
    HttpClient client, {
    int? since,
    String? session,
  }) async* {
    final request = await client.openUrl(
      'GET',
      url(
        '/api/events',
        withToken: true,
        query: {
          if (since != null && since > 0) 'since': '$since',
          if (session != null && session.isNotEmpty) 'session': session,
        },
      ),
    );
    request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    final response = await request.close();
    if (response.statusCode != 200) {
      final text = await response.transform(utf8.decoder).join();
      throw ParableHttpException(response.statusCode, _errorMessage(text) ?? 'events failed', body: text);
    }
    // Parable sends bare `data:` lines with no `event:` name and no `id:`,
    // so the type is inside the JSON payload.
    final buffer = StringBuffer();
    await for (final chunk in response.transform(utf8.decoder)) {
      buffer.write(chunk);
      var text = buffer.toString();
      var index = text.indexOf('\n\n');
      while (index >= 0) {
        final block = text.substring(0, index);
        text = text.substring(index + 2);
        final event = _parseBlock(block);
        if (event != null) yield event;
        index = text.indexOf('\n\n');
      }
      buffer
        ..clear()
        ..write(text);
    }
  }

  /// Parses one SSE block (the lines between two blank lines).
  static ParableEvent? _parseBlock(String block) {
    final data = StringBuffer();
    for (final line in block.split('\n')) {
      if (line.isEmpty) continue;
      // `:` starts a comment (the server's keepalive).
      if (line.startsWith(':')) continue;
      if (line.startsWith('data:')) {
        if (data.isNotEmpty) data.write('\n');
        data.write(line.substring(5).trimLeft());
      }
    }
    if (data.isEmpty) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(data.toString());
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final type = decoded['type'];
    if (type is! String) return null;
    final seq = decoded['seq'];
    return ParableEvent(
      type,
      Map<String, Object?>.from(decoded),
      seq: seq is num ? seq.toInt() : 0,
    );
  }

  void close() => _client.close(force: true);
}

/// A response whose body was already read.
class _BufferedResponse {
  _BufferedResponse(this.statusCode, this.body);

  final int statusCode;
  final String body;
}

/// Decodes a JSON object; an empty body yields an empty map.
Map<String, Object?> decodeJsonObject(String body) {
  if (body.trim().isEmpty) return const {};
  final decoded = jsonDecode(body);
  if (decoded is Map) return Map<String, Object?>.from(decoded);
  return const {};
}
