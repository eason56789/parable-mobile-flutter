/// Parable → DSH wire translation.
///
/// Parable's server speaks plain REST + SSE. The DSH event model (which
/// dsh-Go's chat renderer consumes) expects a Typert-style RPC plus a mux
/// carrying `session/follow` frames. This file is the seam between the two:
/// it turns Parable's REST payloads and SSE events into the DSH-shaped
/// objects the renderer already knows.
///
/// Two rules keep this honest:
///
/// 1. `DshEvent` is `sealed` — we cannot invent new event classes. Every
///    Parable signal is mapped onto an existing DSH subclass, and anything
///    with no DSH equivalent becomes `UnknownFrameEvent`.
/// 2. Sequence numbers must be contiguous. The renderer treats a gap as a
///    resync trigger, so the synthesised log events carry the Parable `seq`
///    and the snapshot's `cursor` is the high-water mark already delivered.
library;

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';

/// Parable's `GET /api/sessions` entry.
class ParableSessionSummary {
  const ParableSessionSummary({
    required this.id,
    required this.title,
    required this.workspace,
    required this.createdAt,
    required this.updatedAt,
    required this.pinned,
    required this.archived,
    required this.group,
    required this.model,
    required this.permissionMode,
    required this.thinkingLevel,
    required this.outcome,
    required this.state,
  });

  factory ParableSessionSummary.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    String? str(String key) => map[key] is String ? map[key] as String : null;
    int? num_(String key) => map[key] is num ? (map[key] as num).toInt() : null;
    DateTime? epoch(String key) {
      final value = num_(key);
      return value == null ? null : DateTime.fromMillisecondsSinceEpoch(value);
    }
    return ParableSessionSummary(
      id: str('id') ?? '',
      title: str('title') ?? '',
      workspace: str('workspace') ?? '',
      createdAt: epoch('created_at') ?? DateTime.fromMillisecondsSinceEpoch(0),
      updatedAt: epoch('updated_at') ?? DateTime.fromMillisecondsSinceEpoch(0),
      pinned: map['pinned'] == true,
      archived: map['archived'] == true,
      group: str('group') ?? '',
      model: str('model') ?? '',
      permissionMode: str('permission_mode') ?? '',
      thinkingLevel: num_('thinking_level') ?? 0,
      outcome: str('outcome') ?? '',
      // Parable's sidebar state ball: waiting > running > failed > ok.
      state: str('state') ?? 'ok',
    );
  }

  final String id;
  final String title;
  final String workspace;
  final DateTime createdAt;
  final DateTime updatedAt;
  final bool pinned;
  final bool archived;
  final String group;
  final String model;
  final String permissionMode;
  final int thinkingLevel;
  final String outcome;
  final String state;

  bool get running => state == 'running';
  bool get waiting => state == 'waiting';
}

/// DSH's `SessionSummary` for the same session.
///
/// The DSH renderer reads the title from `projections.title` and treats a
/// session with no turns as "blank", so both are filled from Parable.
SessionSummary toDshSummary(ParableSessionSummary s) {
  return SessionSummary(
    sessionId: s.id,
    updatedAt: s.updatedAt,
    running: s.running,
    blank: s.title.isEmpty || s.title == 'New chat',
    agentAvailable: true,
    cwd: s.workspace.isEmpty ? null : s.workspace,
    projections: SessionProjections(-1, {'title': s.title}),
  );
}

/// The DSH `SessionHeader` for a session.
SessionHeader toDshHeader(ParableSessionSummary s) {
  return SessionHeader(
    id: s.id,
    version: 1,
    createdAt: s.createdAt,
    isSeeded: false,
    cwd: s.workspace.isEmpty ? null : s.workspace,
  );
}

/// The part list for one role, tolerating both the object-keyed form and a
/// bare array.
///
/// Parable stores parts as an object keyed by role — `{"User": [...],
/// "Assistant": [...]}` — where each part is an externally tagged enum
/// (`{"Text": "..."}`, `{"ToolUse": {...}}`, `{"Thinking": {...}}`).
List<Object?> parablePartList(Object? parts, String role) {
  if (parts is List) return parts;
  if (parts is! Map) return const [];
  final own = parts[role];
  if (own is List) return own;
  for (final value in parts.values) {
    if (value is List) return value;
  }
  return const [];
}

/// One Parable part → zero or more DSH parts.
List<Part> parablePartToDsh(Object? raw) {
  if (raw is! Map) return const [];
  for (final entry in raw.entries) {
    final value = entry.value;
    switch (entry.key) {
      case 'Text':
        return [TextPart(value is String ? value : '')];
      case 'Thinking':
        final thinking = value is Map<String, Object?> ? value : const <String, Object?>{};
        return [ReasoningPart(thinking['text'] is String ? thinking['text'] as String : '')];
      case 'ToolUse':
        final use = value is Map<String, Object?> ? value : const <String, Object?>{};
        return [
          ToolCallPart(
            id: use['id'] is String ? use['id'] as String : '',
            name: use['name'] is String ? use['name'] as String : '',
            // DSH wants the raw JSON string the model produced; Parable
            // stores a decoded object.
            arguments: jsonEncode(use['args'] ?? const <String, Object?>{}),
          ),
        ];
      case 'ToolResult':
        // DSH models a tool result as a tool-role *message* (with the call it
        // answers), not as a part of a user message. The carrier turns the
        // whole message into a `tool/result` event; the text is the output
        // the model saw.
        final result = value is Map<String, Object?> ? value : const <String, Object?>{};
        final text = result['content'] is String ? result['content'] as String : '';
        return [TextPart(text)];
      case 'Image':
        final image = value is Map<String, Object?> ? value : const <String, Object?>{};
        return [
          ImagePart(
            ImageAttachment(
              attachmentId: image['path'] is String ? image['path'] as String : '',
              mediaType: image['media_type'] is String ? image['media_type'] as String : 'image/png',
              bytes: image['size'] is num ? (image['size'] as num).toInt() : null,
              raw: image,
            ),
          ),
        ];
      case 'File':
        final file = value is Map<String, Object?> ? value : const <String, Object?>{};
        return [
          FilePart(
            FileAttachment(
              attachmentId: file['path'] is String ? file['path'] as String : null,
              bytes: file['size'] is num ? (file['size'] as num).toInt() : null,
              name: file['name'] is String ? file['name'] as String : null,
              raw: file,
            ),
          ),
        ];
      default:
        return const [];
    }
  }
  return const [];
}

/// Convert Parable's stored message parts into DSH `Part`s.
List<Part> parablePartsToDsh(Object? parts, String role) {
  final out = <Part>[];
  for (final raw in parablePartList(parts, role)) {
    out.addAll(parablePartToDsh(raw));
  }
  return out;
}

/// Build the DSH `Message` for one stored Parable message.
Message parableMessageToDsh(Object? json, {required int index}) {
  final map = json is Map ? json : const {};
  final role = map['role'] is String ? map['role'] as String : 'assistant';
  final parts = parablePartsToDsh(map['parts'], role);
  return Message(
    id: 'm$index',
    role: role == 'user'
        ? MessageRole.user
        : role == 'tool'
        ? MessageRole.tool
        : MessageRole.assistant,
    parts: parts,
    // The source kind decides whether the renderer shows the message: DSH
    // only draws a user message whose source is 'user' (the others are
    // injected context). Parable's user messages are what the person typed.
    source: MessageSource.fromJson({
      'kind': role == 'user' ? 'user' : 'model',
      'provider': 'parable',
      // Parable stores the client's prompt id as `rpc_id`; DSH matches a
      // stored user message to the optimistic bubble by `source.rpcId`.
      // Without this the phone keeps drawing 「发送中」 forever next to a
      // second copy of the same message.
      if (role == 'user' && map['rpc_id'] is String && (map['rpc_id'] as String).isNotEmpty)
        'rpcId': map['rpc_id'],
    }),
    toolCallId: _toolCallId(map),
    isError: map['is_error'] == true,
    raw: Map<String, Object?>.from(map),
  );
}

/// The tool call a stored message answers, if it is a tool result.
///
/// Parable keeps the tool result in the message's parts (`ToolResult` with
/// the call's id), not in a separate field.
String? _toolCallId(Map<Object?, Object?> raw) {
  final direct = raw['tool_call_id'];
  if (direct is String && direct.isNotEmpty) return direct;
  final parts = raw['parts'];
  if (parts is! Map) return null;
  final user = parts['User'];
  if (user is! List) return null;
  for (final part in user) {
    if (part is Map) {
      final result = part['ToolResult'];
      if (result is Map && result['id'] is String) return result['id'] as String;
    }
  }
  return null;
}

/// One synthesised DSH log event: the wire shape `SessionLogEvent.fromJson`
/// parses. Parable's REST/SSE data is mapped into this shape so the existing
/// DSH parser (and therefore the existing renderer) does the rest.
Map<String, Object?> logEventJson({
  required int seq,
  required String type,
  required Map<String, Object?> data,
  DateTime? time,
}) {
  return {
    'seq': seq,
    'time': (time ?? DateTime.now()).millisecondsSinceEpoch,
    'type': type,
    'data': data,
  };
}

/// A DSH `Message` payload as `SessionLogEvent.fromJson` expects it.
///
/// `user/message` puts the message object directly in `data`, while
/// `assistant/message` and `tool/result` nest it under `data['message']`.
Map<String, Object?> dshMessageJson(Message message) {
  return {
    'id': message.id,
    'role': message.role.name,
    'content': [
      for (final part in message.parts)
        if (part is TextPart)
          {'type': 'text', 'text': part.text}
        else if (part is ReasoningPart)
          {'type': 'reasoning', 'text': part.text}
        else if (part is ToolCallPart)
          {'type': 'tool-call', 'id': part.id, 'name': part.name, 'arguments': part.arguments}
        else if (part is ImagePart)
          {
            'type': 'image',
            'attachment': {
              'attachmentId': part.attachment.attachmentId,
              'mediaType': part.attachment.mediaType,
              'bytes': part.attachment.bytes,
            },
          }
        else if (part is FilePart)
          {
            'type': 'file',
            'attachment': {
              'attachmentId': part.attachment.attachmentId,
              'bytes': part.attachment.bytes,
              'name': part.attachment.name,
            },
          },
    ],
    'source': message.source.raw,
    if (message.toolCallId != null) 'toolCallId': message.toolCallId,
    if (message.isError) 'isError': true,
  };
}
