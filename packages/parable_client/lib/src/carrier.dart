/// Parable → DSH carrier.
///
/// `dsh_client` talks to its Host through a [DshCarrier]: a pluggable
/// transport that moves two kinds of traffic — unary RPC calls and
/// multiplexed logical streams. Parable speaks neither: it has plain REST
/// endpoints and one SSE stream.
///
/// This carrier bridges the two so the whole DSH stack above it (the
/// `DshClient`, the session watchers, `ChatTranscript`, and dsh-Go's chat
/// UI) keeps working against a Parable server.
///
/// ## How the follow stream is emulated
///
/// DSH expects `session/follow` to open a logical stream that first yields a
/// `snapshot` frame and then a sequence of `event` frames. Parable's SSE
/// stream delivers the same information in a different order and shape:
///
/// - Parable keeps no durable per-session event log, so the snapshot is
///   built from `GET /api/sessions/{id}/messages` (the stored messages) and
///   the live stream supplies the deltas.
/// - Parable's `text.delta` / `reasoning.delta` are streaming fragments, not
///   durable log records. DSH models a streaming attempt with the
///   `AssistantStream*` family, so those become assistant-stream frames
///   rather than log events.
/// - Everything else (`tool.call`, `tool.result`, `turn.end`, …) maps onto
///   the DSH log-event wire shape.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';

import 'http.dart';
import 'translate.dart';

/// The session id out of a request's session address.
///
/// DSH addresses a session as `{'kind': 'session', 'sessionId': ...}`; a
/// routed subagent child carries its parent instead. Most calls pass the id
/// directly (`request.sessionId`); `session/follow` and `session/page` pass
/// the address.
String sessionIdOfRequest(Object? request) {
  if (request is! Map) return '';
  final address = request['address'];
  if (address is Map && address['sessionId'] is String) {
    return address['sessionId'] as String;
  }
  if (request['sessionId'] is String) return request['sessionId'] as String;
  return '';
}

/// A Parable-backed transport for the DSH client.
class ParableCarrier extends DshCarrier {
  ParableCarrier(this.http);

  final ParableHttp http;

  @override
  String get kind => 'parable';

  @override
  DshTracer? get tracer => null;

  /// The turn Parable started for a prompt, by the shell's request id.
  ///
  /// `POST /api/chat` answers `{sessionId, turnId}` while every later SSE
  /// event carries the same `turnId`; the follow stream needs it to tag the
  /// frames it synthesises with a stable `turn`.
  final Map<String, String> _turnsByRequest = {};

  /// The session each prompt went to, by request id.
  final Map<String, String> _sessionsByRequest = {};

  /// The Parable host serves the in-app directory browser through the REST
  /// `/api/fs/browse*` endpoints, so `dsh_client` must report the picker as
  /// available (it gates the whole UI on `canBrowseDirectories`). Creation
  /// stays unavailable: choosing a workspace only walks existing folders.
  @override
  bool allowsEndpoint(String endpoint) => switch (endpoint) {
    'directoryPicker/list' => true,
    'directoryPicker/createDirectory' => false,
    _ => super.allowsEndpoint(endpoint),
  };

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = args['request'];
    // `directoryPicker/list` sends its path at the top level (not wrapped in
    // `request` like the other commands), so keep the whole arg map for it.
    final body = request is Map
        ? Map<String, Object?>.from(request)
        : Map<String, Object?>.from(args);
    try {
      final value = await _dispatch(endpoint, body);
      return RpcOk(value);
    } on ParableHttpException catch (e) {
      if (e.statusCode == 401 || e.statusCode == 403) {
        // The mux treats a 401/403 as "needs user action" and stops retrying.
        throw DshHttpException(e.statusCode, e.message, body: e.body ?? '');
      }
      throw DshTransportException('parable: ${e.message}', e);
    } on Object catch (e) {
      throw DshTransportException('parable: $e', e);
    }
  }

  /// Maps one DSH endpoint onto Parable's REST surface.
  Future<Object?> _dispatch(String endpoint, Map<String, Object?> body) async {
    switch (endpoint) {
      case 'session/list':
        final list = await http.getJson('/api/sessions');
        final sessions = list['sessions'];
        return {
          'items': [
            if (sessions is List)
              for (final raw in sessions)
                if (raw is Map) _summaryJson(raw),
          ],
        };
      case 'session/create':
        // Parable 用 config.workspace（一个绝对路径）作为新会话目录。
        // DSH 那边既可传 cwd（纯目录），也可传 workspaceId——手机端把
        // Parable 的工作区 id 直接记成路径，所以两者都映射成 workspace。
        final workspace = body['cwd'] ?? body['workspaceId'];
        final created = await http.postJson('/api/session/new', {
          if (workspace != null) 'workspace': workspace,
        });
        // 服务端返回 {"session": {id, title, ...}}。读 created['id'] 会拿到
        // 空串，app 就会拿一个空 sessionId 去开 follow 流：SSE 上用户消息
        // 落库的事件被过滤掉，"发送中"气泡永远不消。
        final session = created['session'];
        final id = session is Map ? _str(session['id']) : _str(created['id']);
        return {'sessionId': id, 'agentPreset': _str(session is Map ? session['agentPreset'] : null)};
      case 'session/rename':
        final id = _str(body['sessionId']);
        final title = _str(body['title']);
        await http.patchJson('/api/sessions/$id', {'title': title});
        return {'title': title};
      case 'session/projections':
        final id = _str(body['sessionId']);
        final sessions = await http.getJson('/api/sessions');
        final list = sessions['sessions'];
        if (list is List) {
          for (final raw in list) {
            if (raw is Map && raw['id'] == id) {
              return {'asOfSeq': -1, 'values': {'title': raw['title']}};
            }
          }
        }
        return null;
      case 'session/prompt':
        final id = _str(body['sessionId']);
        final content = body['content'];
        final text = _contentText(content);
        // The shell tells a running turn how a new message relates to it:
        // 'steer' interrupts and redirects, 'queue' arrives after it. Parable's
        // REST field for the same choice is `delivery`.
        final delivery = switch (_mode(body['mode'])) {
          'queue' => 'queue',
          'steer' => 'steer',
          _ => '',
        };
        // The shell's request id has to reach the store as `rpcId`: the
        // optimistic bubble is only dropped when a stored user message with
        // the same id comes back through session/follow. Forgetting it here
        // leaves the phone showing the message twice.
        final requestId = _str(body['requestId']);
        final sent = await http.postJson('/api/chat', {
          'session_id': id,
          'text': text,
          if (delivery.isNotEmpty) 'delivery': delivery,
          if (requestId.isNotEmpty) 'rpc_id': requestId,
        });
        // Parable names the turn it started; remember it against the shell's
        // request id so the follow stream can tag its frames with the same
        // `turn`.
        if (requestId.isNotEmpty) {
          _turnsByRequest[requestId] = _str(sent['turnId']);
          _sessionsByRequest[requestId] = _str(sent['sessionId']).isEmpty ? id : _str(sent['sessionId']);
        }
        return {};
      case 'session/cancel':
        await http.postJson('/api/interrupt', {'session_id': _str(body['sessionId'])});
        return {};
      // The answer to an approval card. DSH asks with the event id it minted;
      // Parable knows only its own call id, which is ours.
      case r'$events/result':
        final eventId = _str(body['eventId']);
        final outcome = body['outcome'];
        final kind = outcome is Map ? _str(outcome['kind']) : '';
        if (eventId.isEmpty) return {};
        await http.postJson('/api/permission', {
          'call_id': eventId,
          // Parable's vocabulary: once | always | deny.
          'decision': switch (kind) {
            'result' when outcome is Map && _str(outcome['value']) == 'allowed-once' => 'once',
            // DSH has no "always" in its approval vocabulary: 本对话都允许 is
            // handled in-app (the card auto-answers later requests), so this
            // side only ever grants the one call.
            _ => 'deny',
          },
        });
        return {};
      case 'session/fork':
        final forked = await http.postJson('/api/session/fork', {
          'session_id': _str(body['sessionId']),
        });
        return {'sessionId': forked['id'] ?? forked['sessionId'] ?? ''};
      case 'session/page':
        // History: Parable stores messages, not a durable event log, so the
        // page is rebuilt from the stored messages.
        final id = sessionIdOfRequest(body);
        final messages = await http.getJson(
          '/api/sessions/$id/messages',
          query: {'limit': '20'},
        );
        return {
          'records': [
            for (final raw in _messageList(messages)) {'event': _messageLogEvent(raw)},
          ],
          'hasMore': false,
        };
      case 'session/modelCatalog':
        final models = await http.getJson('/api/models');
        return models;
      case 'session/selectModel':
        return {};
      case 'session/search':
        final query = _str(body['query']);
        final found = await http.getJson('/api/search/messages', query: {'q': query});
        return {
          'items': [
            if (found['sessions'] is List)
              for (final raw in found['sessions'] as List)
                if (raw is Map)
                  {
                    'sessionId': raw['id'] ?? '',
                    'snippet': raw['title'] ?? '',
                  },
          ],
          'hasMore': false,
        };
      case 'session/updateQueue':
        return {};
      case 'session/attachment':
        return {};
      // 目录选择器（设置 → 工作区、抽屉切换工作区）：DSH 的
      // `directoryPicker/list` ↔ Parable 的 `/api/fs/browse*`。响应严格按
      // dsh_client 的 DirectoryLevel.fromJson 结构翻译：path/home/crumbs/
      // entries/truncated，条目只要 {name, path, hidden}。
      case 'directoryPicker/list':
        return await _browseDirectory(_str(body['path']));
      case 'directoryPicker/createDirectory':
        // 选工作区只需浏览已有目录，不需要新建文件夹；保持为空操作，
        // 让 canCreateDirectories 判定为 false（UI 不显示「新建文件夹」）。
        return '';
      // 选择工作区（设置 / 门禁对话框）：Parable 没有工作区注册表，
      // 只有一个持久化的 config.workspace。把路径直接当工作区 id 返回，
      // 这样 session/create 收到 workspaceId 后仍映射成 config 的 workspace。
      case 'workspace/create':
        final path = _str(body['path']);
        await http.patchJson('/api/config', {'workspace': path});
        return {
          'workspace': {
            'workspaceId': path,
            'path': path,
            'title': path.split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty).lastOrNull ?? path,
            'sessionIds': <String>[],
          },
          'created': true,
        };
      case 'workspace/archiveSession':
        final id = _str(body['sessionId']);
        await http.postJson('/api/sessions/$id/archive', const {});
        return {'archivedSessionIds': [id]};
      case 'workspace/unarchiveSession':
        final id = _str(body['sessionId']);
        await http.postJson('/api/sessions/$id/unarchive', const {});
        return {'archivedSessionIds': <String>[]};
      case 'workspace/rename':
        return {};
      case 'workspace/pinSession':
        final id = _str(body['sessionId']);
        await http.patchJson('/api/sessions/$id', {'pinned': true});
        return {};
      case 'workspace/unpinSession':
        final id = _str(body['sessionId']);
        await http.patchJson('/api/sessions/$id', {'pinned': false});
        return {};
      case 'commands/execute':
        return {};
      case 'permissionPresets/catalog':
        return {'presets': const []};
      case 'credentials/describe':
        return {};
      case 'credentials/set':
      case 'credentials/unset':
        return {};
      case 'settings/describe':
        return {};
      case 'llm/listProviders':
        final providers = await http.getJson('/api/providers');
        return providers;
      // 使用统计（设置 → 数据与统计）：Parable 的用量日志按 all / 7d / 30d
      // 聚合，手机端原样展示，字段见 usage::build_snapshot。
      case 'usage/get':
        return await http.getJson('/api/usage', query: {'range': _str(body['range']).isEmpty ? 'all' : _str(body['range'])});
      case 'llm/listConfigurableProviders':
        return {'providers': const []};
      case 'agentPresets/list':
        return {'presets': const []};
      case 'agentPresets/read':
      case 'agentPresets/select':
        return {};
      case 'skills/list':
        return {'skills': const []};
      case 'goals/get':
        return {};
      case 'goals/create':
      case 'goals/edit':
      case 'goals/clear':
      case 'goals/pause':
      case 'goals/resume':
      case 'goals/complete':
        return {};
      case 'pluginInventory/list':
        return {'plugins': const []};
      case 'pluginManager/listPlugins':
        return {'plugins': const []};
      case 'cotTranslation/limits':
        return {};
      case 'cotTranslation/translate':
        return {};
      case 'schedule/catalog':
        return {'tasks': const []};
      case 'schedule/history':
        return {'runs': const []};
      default:
        // Unmapped endpoints answer with an empty result rather than failing
        // the whole call: the DSH UI treats most of them as optional.
        return const {};
    }
  }

  static String _str(Object? value) => value is String ? value : '';

  /// 一次目录浏览：`path` 为空/「~」用 roots 接口拿到 home 与盘符快捷入口，
  /// 其余走 `/api/fs/browse`。把 Parable 的 {current, entries} 翻成 dsh_client
  /// 的 DirectoryLevel（{path, home, crumbs, entries, truncated}）。
  Future<Map<String, Object?>> _browseDirectory(String path) async {
    if (path.isEmpty || path == '~') {
      final rootsData = await http.getJson('/api/fs/browse/roots');
      final roots = rootsData['roots'] is Map ? rootsData['roots'] as Map : const <Object?, Object?>{};
      final home = _str(roots['home']);
      // 首页（path 空）：dsh_client 的 DirectoryLevel 没有独立的
      // locations/shortcuts 概念，所以把 roots 的盘符/根目录作为普通目录条目返回；
      // 同时用 browse 拿到 home 下的真实子目录，方便直接进入主目录。
      final shortcuts = roots['roots'];
      final homeListing = await http.getJson('/api/fs/browse', query: {'path': '~'});
      return directoryLevelFromBrowse(homeListing, home: home, shortcuts: shortcuts);
    }

    final browsed = await http.getJson('/api/fs/browse', query: {'path': path});
    // 服务端只给当前层和子目录，没有祖先链；DirectoryLevel 的 home 用当前
    // 目录占位，crumbs 只放自己（「返回」靠 picker 自己的历史栈）。
    return directoryLevelFromBrowse(browsed, home: null);
  }

  /// 把 Parable 的 `{"current","entries":[{"path","name","is_dir","size"}]}`
  /// 翻成 dsh_client `DirectoryLevel.fromJson` 认识的字段。只收录目录条目
  /// （is_dir），隐藏文件一律可见（Parable 不返回 hidden 标记）。[home] 为空
  /// 时退回当前目录。[shortcuts] 是 roots 接口给的额外快捷入口（盘符/根）。
  static Map<String, Object?> directoryLevelFromBrowse(
    Map<String, Object?> browsed, {
    String? home,
    Object? shortcuts,
  }) {
    final current = _str(browsed['current']);
    final entries = <Map<String, Object?>>[];
    final seen = <String>{};
    void add(Map raw) {
      final childPath = _str(raw['path']);
      // 当前目录自己（home 快捷入口）不必再当成子目录显示。
      if (childPath.isEmpty || childPath == current || !seen.add(childPath)) return;
      entries.add({
        'name': _str(raw['name']).isEmpty ? childPath : _str(raw['name']),
        'path': childPath,
        'hidden': false,
      });
    }

    if (shortcuts is List) for (final raw in shortcuts) if (raw is Map) add(raw);
    final children = browsed['entries'];
    if (children is List) for (final raw in children) if (raw is Map && raw['is_dir'] == true) add(raw);
    return {
      'path': current,
      'home': _str(home).isEmpty ? current : home,
      'crumbs': [
        {'name': current, 'path': current, 'hidden': false},
      ],
      'entries': entries,
      'truncated': false,
    };
  }

  static String _mode(Object? value) {
    final mode = _str(value);
    if (mode == 'steer' || mode == 'queue') return mode;
    return 'queue';
  }

  /// Extracts the plain text of a DSH prompt content list.
  static String _contentText(Object? content) {
    if (content is! List) return '';
    final buffer = StringBuffer();
    for (final item in content) {
      if (item is Map && item['type'] == 'text' && item['text'] is String) {
        buffer.write(item['text'] as String);
      }
    }
    return buffer.toString();
  }

  /// One Parable session row as a DSH `SessionSummary` payload.
  static Map<String, Object?> _summaryJson(Map<Object?, Object?> raw) {
    final summary = ParableSessionSummary.fromJson(raw);
    return {
      'sessionId': summary.id,
      'updatedAt': summary.updatedAt.millisecondsSinceEpoch,
      'running': summary.running,
      'blank': summary.title.isEmpty || summary.title == 'New chat',
      'agentAvailable': true,
      'cwd': summary.workspace.isEmpty ? null : summary.workspace,
      'projections': {'asOfSeq': -1, 'values': {'title': summary.title}},
    };
  }

  static List<Object?> _messageList(Map<String, Object?> payload) {
    final messages = payload['messages'];
    return messages is List ? messages : const [];
  }

  /// One stored Parable message as a DSH log event.
  static Map<String, Object?> _messageLogEvent(Object? raw) {
    final message = parableMessageToDsh(raw, index: 0);
    final role = message.role;
    final data = <String, Object?>{
      // History is replayed before a turn of this stream's own view has
      // started, so its messages belong to the turn the log opens with.
      'turn': 1,
      'step': 1,
      'message': dshMessageJson(message),
      // `user/message` puts the message directly in `data`; the other
      // families nest it under `data['message']`.
      if (role == MessageRole.user) ...dshMessageJson(message),
    };
    return logEventJson(
      seq: 0,
      type: role == MessageRole.user ? 'user/message' : 'assistant/message',
      data: data,
    );
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    return _ParableMuxLink(http, options);
  }

  @override
  Future<void> close() async => http.close();
}

/// The physical link: one SSE stream standing in for the mux WebSocket.
class _ParableMuxLink implements DshMuxLink {
  _ParableMuxLink(this.http, this.options);

  final ParableHttp http;
  final MuxOptions options;

  DshMuxFrameHandler? _onFrame;
  DshMuxLossHandler? _onLost;
  StreamSubscription<ParableEvent>? _subscription;

  /// The `HttpClient` backing the event stream, so the link can close just
  /// the event socket.
  HttpClient? _eventsClient;

  bool _lost = false;

  /// Logical streams opened on this link, keyed by stream id.
  final Map<String, _FollowStream> _streams = {};

  /// The `$events` stream id, set by the mux before the first frame arrives.
  String? _eventsStreamId;

  /// The ready handshake, buffered until the mux registers the `$events`
  /// stream.
  ///
  /// The link starts (and the SSE stream connects) before the mux calls
  /// `open` for `$events`, so `hello` can arrive first. Dropping it would
  /// leave the mux waiting for `ready` until its timeout, which looked like
  /// a hanging `listSessions`.
  Map<String, Object?>? _pendingReady;

  /// Host events that arrived before the `$events` stream was registered.
  final List<Map<String, Object?>> _pendingEvents = [];

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    _onFrame = onFrame;
    _onLost = onLost;
    _eventsClient = HttpClient();
    _subscription = http
        .eventsOn(_eventsClient!)
        .listen(_onEvent, onError: _onError, onDone: _onDone, cancelOnError: true);
  }

  void _onEvent(ParableEvent event) {
    // The handshake: DSH expects a `ready` item on the `$events` stream.
    if (event.type == 'hello') {
      final ready = <String, Object?>{
        'type': 'ready',
        'clientId': 'parable',
        'host': {'home': ''},
      };
      if (_eventsStreamId == null) {
        _pendingReady = ready;
      } else {
        _emit(_eventsStreamId, ready);
      }
      return;
    }
    if (event.type == 'events.lost') {
      // The server dropped events; the client must re-read the store.
      for (final stream in _streams.values) {
        stream.invalidate();
        unawaited(stream.resync());
      }
      return;
    }
    // An approval is addressed to whoever is looking, not to one session's
    // transcript: it travels on the `$events` host-event stream, which is how
    // DSH models a request that outlives neither a turn nor a tab.
    switch (event.type) {
      case 'permission.request':
        _emitHostEvent(_approvalFrame(event));
        return;
      case 'permission.resolved':
        // The card leaves when the request is answered — here or on another
        // client, and also when the broker's own timeout denies it.
        _emitHostEvent({'type': 'cancel', 'eventId': _str(event.data['id'])});
        return;
    }
    for (final stream in _streams.values) {
      stream.accept(event);
    }
  }

  static String _str(Object? value) => value is String ? value : '';

  /// Sends a host event on `$events`, holding it until the mux opens the
  /// stream if it has not yet.
  void _emitHostEvent(Map<String, Object?> frame) {
    if (_eventsStreamId == null) {
      _pendingEvents.add(frame);
      return;
    }
    _emit(_eventsStreamId, frame);
  }

  /// Parable's `permission.request` as DSH's `$events` waterfall frame.
  ///
  /// `eventId` is Parable's `callId`: DSH treats it as opaque and hands it
  /// back on the answer, and that call id is what `POST /api/permission`
  /// takes.
  Map<String, Object?> _approvalFrame(ParableEvent event) {
    final callId = _str(event.data['callId']);
    final tool = _str(event.data['tool']);
    final reason = _str(event.data['reason']);
    final path = _str(event.data['path']);
    // The card shows one line of why; the command and the path are the part
    // a person can actually judge.
    final detail = reason.isNotEmpty ? reason : path;
    return {
      'type': 'waterfall',
      'event': 'approval/request',
      'eventId': callId,
      'agentId': event.sessionId ?? '',
      'request': {
        'toolName': tool,
        'callId': callId,
        'reason': detail,
        'displayReason': {'en': detail, 'zh-CN': detail},
      },
    };
  }

  void _onError(Object error) {
    if (_lost) return;
    _lost = true;
    _onLost?.call(DshCarrierLostException('parable SSE error: $error'), error);
  }

  void _onDone() {
    if (_lost) return;
    _lost = true;
    _onLost?.call(const DshCarrierLostException('parable SSE stream closed'), null);
  }

  void _emit(String? streamId, Map<String, Object?> value) {
    if (streamId == null) return;
    _onFrame?.call({'type': 'item', 'streamId': streamId, 'value': value});
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (endpoint == r'$events') {
      _eventsStreamId = streamId;
      final ready = _pendingReady;
      if (ready != null) {
        _pendingReady = null;
        _emit(streamId, ready);
      }
      // `ready` goes first: the mux will not deliver items before it.
      for (final frame in _pendingEvents) {
        _emit(streamId, frame);
      }
      _pendingEvents.clear();
      return;
    }
    if (endpoint != 'session/follow') {
      _emit(streamId, {
        'type': 'error',
        'streamId': streamId,
        'error': {'code': 'method_not_allowed', 'message': 'unsupported endpoint $endpoint'},
      });
      return;
    }
    final args = payload['args'];
    final request = args is Map ? args['request'] : null;
    // The follow request carries a session *address*:
    // `{'kind': 'session', 'sessionId': ...}`.
    final sessionId = sessionIdOfRequest(request);
    final stream = _FollowStream(http, streamId, sessionId, _emit);
    _streams[streamId] = stream;
    stream.start();
  }

  @override
  void sendItem(String streamId, Object? value) {
    // Uplink items are answers to host requests (approvals, questions).
    final stream = _streams[streamId];
    stream?.acceptUplink(value);
  }

  @override
  void endUplink(String streamId) {}

  @override
  void cancel(String streamId) {
    _streams.remove(streamId);
  }

  @override
  @override
  Future<void> close(int code, String reason) async {
    // `cancel()` on an SSE subscription waits for the HTTP response stream to
    // end, and a live event stream never ends on its own — so the socket is
    // closed first. Only the event stream's own client is closed here; the
    // REST client belongs to the carrier and stays usable.
    _eventsClient?.close(force: true);
    _eventsClient = null;
    await _subscription?.cancel();
    _subscription = null;
    _streams.clear();
  }
}

/// One `session/follow` logical stream.
class _FollowStream {
  _FollowStream(this.http, this.streamId, this.sessionId, this.emit);

  final ParableHttp http;
  final String streamId;
  String sessionId;
  final void Function(String?, Map<String, Object?>) emit;

  /// The `turn` tag DSH frames carry.
  ///
  /// Parable names each turn (`turnId`); DSH only ever needs the tag to stay
  /// stable so a stream's frames group, and the renderer folds a durable
  /// `assistant/message` by turn/step. It starts at 1 and steps once per
  /// `turn.start`, because a session that was opened before this prompt has
  /// no turn in this stream's view.
  int _turn = 1;

  /// Whether a `turn.start` has been seen on this stream.
  bool _turnStarted = false;

  /// The DSH sequence high-water mark already delivered.
  int _seq = 0;

  /// Assistant-stream revision, which DSH requires to be dense.
  int _revision = 0;

  /// Whether the assistant attempt is currently open.
  bool _streaming = false;

  /// The attempt id of the open assistant stream.
  String _attemptId = '';

  /// Buffer for a streaming text attempt, flushed as `text.done`.
  final StringBuffer _text = StringBuffer();

  /// Tool calls seen in the current step, keyed by call id.
  final Map<String, Map<String, Object?>> _toolCalls = {};

  /// Set when the server dropped events: the client must re-read the store,
  /// so the next snapshot is rebuilt from scratch.
  bool _invalidated = false;

  /// Marks the stream stale. [resync] consumes the flag.
  void invalidate() => _invalidated = true;

  /// Whether a resync is pending.
  bool get needsResync => _invalidated;

  /// Starts the stream: an empty snapshot at once, then the history.
  ///
  /// The mux requires the *first* frame of every follow to be a `snapshot` and
  /// treats an `event` before it as a broken stream. The stored history takes
  /// a request round-trip to read, and live events can land in that window, so
  /// the snapshot goes out synchronously and the history follows as ordinary
  /// log events — same durable vocabulary, same contiguous seqs, no frame can
  /// outrun it.
  void start() {
    emit(streamId, {'type': 'snapshot', ..._emptySnapshot(), 'cursor': -1});
    unawaited(_loadHistory());
  }

  /// The snapshot frame's fixed half.
  Map<String, Object?> _emptySnapshot() => {
    'header': {
      'id': sessionId,
      'version': 1,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
      'isSeeded': false,
    },
    'records': const <Object?>[],
    'hasMore': false,
    'projections': {'asOfSeq': -1, 'values': const <String, Object?>{}},
  };

  /// Emits the stored history as log events, oldest first.
  Future<void> _loadHistory() async {
    try {
      final page = await http.getJson(
        '/api/sessions/$sessionId/messages',
        query: {'limit': '$historyLimit'},
      );
      final messages = page['messages'];
      if (messages is! List) return;
      // The opening snapshot starts at seq 0 and announces cursor -1 until
      // this lands; the first replayed event is seq 0, so the transcript sees
      // no gap between the snapshot and the history.
      for (final raw in messages) {
        _emitStored(raw);
      }
    } on Object catch (_) {
      // History is best effort: a failed read leaves a live-only transcript
      // rather than a broken stream.
    }
  }

  /// How many stored messages the opening snapshot replays.
  ///
  /// A conversation can hold tens of MB of tool output and inlined images;
  /// the phone only needs the tail to paint its first screen.
  static const historyLimit = 20;

  /// Re-sends the snapshot after the server reported dropped events.
  ///
  /// A resync is the one place the store must be trusted over the stream: the
  /// seqs restart so the transcript re-reads the history it lost.
  Future<void> resync() async {
    if (!needsResync) return;
    _invalidated = false;
    _seq = 0;
    _revision = 0;
    _streaming = false;
    _replayed = 0;
    _turnStarted = false;
    emit(streamId, {'type': 'snapshot', ..._emptySnapshot(), 'cursor': -1, 'isResync': true});
    unawaited(_loadHistory());
  }


  /// Whether this stored message carries a tool result rather than text the
  /// person typed.
  static bool _isToolResult(Object? raw) {
    if (raw is! Map) return false;
    final parts = raw['parts'];
    if (parts is! Map) return false;
    final user = parts['User'];
    if (user is! List || user.isEmpty) return false;
    for (final part in user) {
      if (part is Map && part.containsKey('ToolResult')) return true;
    }
    return false;
  }

  /// Emits one stored Parable message as the matching DSH log event.
  void _emitStored(Object? raw) {
    if (raw is! Map) return;
    if (raw['hidden'] == true) return;
    final message = parableMessageToDsh(raw, index: _replayed++);
    final isUser = message.role == MessageRole.user;
    final data = <String, Object?>{'turn': 1, 'step': 1, 'message': dshMessageJson(message)};
    // A message whose only part is a tool result is the *answer* to a tool
    // call, not something the person typed: DSH wants it as a `tool/result`
    // event so it attaches to the call's card. Parable stores it under role
    // "user" (the model surface).
    if (!isUser && _isToolResult(raw)) {
      _emitLog('tool/result', data);
      return;
    }
    if (!isUser) {
      // A replayed assistant message closes its turn: the log must not leave
      // a turn open, or the composer stays in "工作中".
      _emitLog('assistant/message', data);
      return;
    }
    // `user/message` frames are parsed with `Message.fromJson(data)`: the
    // message must be spread at the top level, not nested under `message`.
    // Nesting it loses `source.rpcId`, which is how the shell drops the
    // optimistic 「发送中」 bubble — hence a duplicate that never settles.
    _emitLog('user/message', {
      ...dshMessageJson(message),
      'turn': 1,
      'step': 1,
    });
  }

  /// Routes one Parable SSE event into the DSH frame vocabulary.
  void accept(ParableEvent event) {
    // A fresh chat opens its follow stream before the host has minted the
    // session id, so `sessionId` is still ''. The server's `session.start`
    // carries the real id: adopt it, otherwise every later event for that
    // session is dropped by the filter below and the optimistic bubble never
    // sees the stored user message that settles it.
    if (sessionId.isEmpty && event.type == 'session.start' && event.sessionId is String) {
      sessionId = event.sessionId!;
    }
    if (event.sessionId != null && event.sessionId != sessionId) return;
    switch (event.type) {
      case 'turn.start':
        // A new turn starts here; the first one keeps the opening tag so a
        // transcript opened before this prompt does not renumber.
        if (_turnStarted) _turn++;
        _turnStarted = true;
        _emitLog('turn/start', {'turn': _turn});
      case 'text.delta':
        _beginStream();
        _text.write(event.data['text'] ?? '');
        _emitChunk({
          'type': 'text-delta',
          'index': 0,
          'text': event.data['text'] ?? '',
        });
      case 'reasoning.delta':
        _beginStream();
        _emitChunk({
          'type': 'reasoning-delta',
          'index': 0,
          'text': event.data['text'] ?? '',
        });
      case 'text.done':
        _closeStream(committed: true, committedEventType: 'assistant/message');
      case 'tool.call':
        final callId = _str(event.data['callId']);
        final name = _str(event.data['tool']);
        final args = event.data['args'];
        _toolCalls[callId] = {
          'callId': callId,
          'name': name,
          'arguments': args is Map ? _encode(args) : '{}',
        };
        _emitLog('tool/call', {
          'turn': _turn,
          'step': 1,
          'callId': callId,
          'name': name,
          'arguments': args is Map ? _encode(args) : '{}',
        });
      case 'tool.result':
        final callId = _str(event.data['callId']);
        final output = event.data['output'];
        _emitLog('tool/result', {
          'turn': _turn,
          'step': 1,
          'message': {
            'id': 'm_tool_$callId',
            'role': 'tool',
            'content': [
              {'type': 'text', 'text': output is String ? output : ''},
            ],
            'source': {'kind': 'tool'},
            'toolCallId': callId,
            if (event.data['ok'] == false) 'isError': true,
          },
          'error': event.data['ok'] == false
              ? {'name': 'Error', 'code': 'TOOL_FAILED', 'reason': _str(event.data['title'])}
              : null,
        });
      case 'turn.end':
        _closeStream(committed: false);
        _emitLog('turn/end', {
          'turn': _turn,
          'reason': _turnReason(event.data['stopReason']),
        });
      case 'error':
        _emitLog('turn/end', {
          'turn': _turn,
          'reason': 'error',
          'message': _str(event.data['message']),
        });
      case 'step.persisted':
        // Parable persists a step and then says so; DSH wants the message
        // itself as a log event, or the reply only exists as a streaming
        // draft that dies with the connection. The stored list holds every
        // message up to now, and this stream replays whatever it has not
        // passed on yet.
        unawaited(_replayNewMessages());
      default:
        // Unknown Parable events have no DSH equivalent.
        break;
    }
  }

  /// How many stored messages this stream has already turned into events.
  int _replayed = 0;

  /// Whether a replay is in flight, so a burst of persists appends once.
  bool _replaying = false;

  /// Emits the stored messages this stream has not seen yet.
  ///
  /// The store is the only durable record Parable keeps, so it is also the
  /// only way a durable `assistant/message` can reach the transcript. Reading
  /// it back after each persisted step costs one request and makes the reply
  /// survive a reconnect, which a stream-only translation does not.
  Future<void> _replayNewMessages() async {
    if (_replaying) return;
    _replaying = true;
    try {
      for (var attempt = 0; attempt < 20; attempt++) {
        final page = await http.getJson(
          '/api/sessions/$sessionId/messages',
          query: {'limit': '${_replayed + 50}'},
        );
        final messages = page['messages'];
        if (messages is! List) return;
        final fresh = messages.skip(_replayed).toList();
        if (fresh.isEmpty) return;
        for (final raw in fresh) {
          final message = parableMessageToDsh(raw, index: _replayed);
          final isUser = message.role == MessageRole.user;
          if (!isUser && _isToolResult(raw)) {
            _emitLog('tool/result', {
              'turn': _turn,
              'step': 1,
              'message': dshMessageJson(message),
            });
          } else if (isUser) {
            _emitLog('user/message', dshMessageJson(message));
          } else {
            _emitLog('assistant/message', {
              'turn': _turn,
              'step': 1,
              'message': dshMessageJson(message),
            });
          }
          _replayed++;
        }
        // A step can persist more than the page's growth covered only when
        // the store is still being written to; go again while it grows.
        if (messages.length < _replayed + 50) return;
      }
    } on Object catch (_) {
      // The next persist asks again; a failed read is not a stream error.
    } finally {
      _replaying = false;
    }
  }

  /// Answers an approval or question raised by the host.
  void acceptUplink(Object? value) {
    if (value is! Map) return;
    final callId = _str(value['call_id']);
    final decision = _str(value['decision']);
    if (callId.isEmpty) return;
    http
        .postJson('/api/permission', {'call_id': callId, 'decision': decision})
        .then((_) {})
        .catchError((Object _) {});
  }

  void _beginStream() {
    if (_streaming) return;
    _streaming = true;
    _attemptId = 'attempt_${_seq}';
    _text.clear();
    _revision++;
    emit(streamId, {
      'type': 'assistant-stream',
      'frame': {
        'type': 'start',
        'attemptId': _attemptId,
        'revision': _revision,
        'turn': _turn,
        'step': 1,
        'startedAfterSeq': _seq - 1,
      },
    });
  }

  void _emitChunk(Map<String, Object?> chunk) {
    emit(streamId, {
      'type': 'assistant-stream',
      'frame': {
        'type': 'chunk',
        'attemptId': _attemptId,
        'revision': _revision,
        'index': chunk['index'] ?? 0,
        'time': DateTime.now().millisecondsSinceEpoch,
        'chunk': chunk,
      },
    });
  }

  void _closeStream({required bool committed, String? committedEventType}) {
    if (!_streaming) return;
    _streaming = false;
    emit(streamId, {
      'type': 'assistant-stream',
      'frame': {
        'type': 'end',
        'attemptId': _attemptId,
        'revision': _revision,
        'index': 0,
        'outcome': committed
            ? {'kind': 'committed', 'eventType': committedEventType, 'seq': _seq}
            : {'kind': 'abandoned'},
      },
    });
  }

  void _emitLog(String type, Map<String, Object?> data) {
    emit(streamId, {
      'type': 'event',
      'event': logEventJson(seq: _seq++, type: type, data: data),
    });
  }

  static String _str(Object? value) => value is String ? value : '';

  static String _encode(Object? value) {
    try {
      return const JsonEncoder().convert(value);
    } on JsonUnsupportedObjectError {
      return '{}';
    }
  }

  /// Parable's stop reasons mapped onto DSH's `TurnEndReason` vocabulary.
  static String _turnReason(Object? value) {
    final reason = _str(value);
    switch (reason) {
      case 'tool_use':
        return 'tool_use';
      case 'cancelled':
        return 'cancelled';
      case 'max_steps':
        return 'max_steps';
      case 'error':
        return 'error';
      default:
        return 'end_turn';
    }
  }

}
