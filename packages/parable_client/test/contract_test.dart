/// Contract tests for the Parable adapter against a **live** Parable server.
///
/// These are not unit tests with a mocked transport: they talk to a real
/// `parable.exe` over HTTP, so they catch wire-format drift that a mock
/// would happily paper over.
///
/// Run with a server on `PARABLE_TEST_URL` (default `http://127.0.0.1:18070`)
/// and the token in `PARABLE_TEST_TOKEN` (default `testtoken`).
library;

import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

import 'package:parable_client/parable_client.dart';

final String baseUrl =
    Platform.environment['PARABLE_TEST_URL'] ?? 'http://127.0.0.1:18070';
final String token = Platform.environment['PARABLE_TEST_TOKEN'] ?? 'testtoken';

ParableHttp newHttp() => ParableHttp(baseUri: Uri.parse(baseUrl), token: token);

void main() {
  group('ParableHttp', () {
    test('health answers with ok', () async {
      final health = await newHttp().getJson('/api/health');
      expect(health['ok'], isTrue);
    });

    test('a bad token is rejected with 401', () async {
      final http = ParableHttp(baseUri: Uri.parse(baseUrl), token: 'not-the-token');
      await expectLater(
        http.getJson('/api/sessions'),
        throwsA(
          isA<ParableHttpException>().having((e) => e.statusCode, 'statusCode', 401),
        ),
      );
    });

    test('the SSE stream opens with a hello handshake', () async {
      final http = newHttp();
      final first = await http.events().first.timeout(const Duration(seconds: 10));
      expect(first.type, 'hello');
      expect(first.seq, 0);
      http.close();
    });
  });

  group('parts translation', () {
    test('Parable stores parts keyed by role, not as a flat array', () {
      final parts = {
        'User': [
          {'Text': 'hello'},
        ],
        'Assistant': [
          {
            'Thinking': {'text': 'hmm', 'signature': 'sig', 'ms': 4200},
          },
          {'Text': 'answer'},
          {
            'ToolUse': {'id': 'call_1', 'name': 'bash', 'args': {'cmd': 'ls'}},
          },
        ],
      };
      final user = parablePartsToDsh(parts, 'User');
      expect(user.whereType<TextPart>().map((p) => p.text), ['hello']);

      final assistant = parablePartsToDsh(parts, 'Assistant');
      expect(assistant.whereType<ReasoningPart>().map((p) => p.text), ['hmm']);
      expect(assistant.whereType<TextPart>().map((p) => p.text), ['answer']);
      final call = assistant.whereType<ToolCallPart>().single;
      expect(call.id, 'call_1');
      expect(call.name, 'bash');
      expect(jsonDecode(call.arguments), {'cmd': 'ls'});
    });

    test('a bare array of parts still parses', () {
      final parts = [
        {'Text': 'legacy'},
      ];
      expect(parablePartsToDsh(parts, 'User').whereType<TextPart>().single.text, 'legacy');
    });

    test('the tool result part carries its content', () {
      final parts = {
        'User': [
          {
            'ToolResult': {'id': 'call_1', 'content': 'file contents', 'is_error': false},
          },
        ],
      };
      final result = parablePartsToDsh(parts, 'User').whereType<TextPart>().single;
      expect(result.text, 'file contents');
    });
  });

  group('the carrier', () {
    test('session/list maps Parable sessions onto DSH summaries', () async {
      final carrier = ParableCarrier(newHttp());
      final result = await carrier.call('session/list', const {});
      expect(result, isA<RpcOk>());
      final items = (result as RpcOk).value;
      expect(items, isA<Map<String, Object?>>());
      final list = (items as Map<String, Object?>)['items'];
      expect(list, isA<List<Object?>>());
      // The live server has sessions; the contract is that each row carries
      // the fields the DSH renderer reads.
      for (final raw in list as List<Object?>) {
        final row = raw as Map<String, Object?>;
        expect(row['sessionId'], isA<String>());
        expect(row['updatedAt'], isA<int>());
        expect(row.containsKey('running'), isTrue);
        expect(row['projections'], isA<Map<String, Object?>>());
      }
      await carrier.close();
    });

    test('session/page rebuilds history from the stored messages', () async {
      final http = newHttp();
      final carrier = ParableCarrier(http);
      // Find a session that has messages.
      final listed = await carrier.call('session/list', const {}) as RpcOk;
      final items = ((listed.value as Map<String, Object?>)['items']) as List<Object?>;
      if (items.isEmpty) {
        await carrier.close();
        return;
      }
      final sessionId = (items.first as Map<String, Object?>)['sessionId'] as String;
      final page = await carrier.call('session/page', {
        'request': {'sessionId': sessionId, 'throughSeq': 1000},
      }) as RpcOk;
      final value = page.value as Map<String, Object?>;
      expect(value['records'], isA<List<Object?>>());
      expect(value['hasMore'], isFalse);
      await carrier.close();
    });

    test('an unknown endpoint answers empty instead of failing', () async {
      final carrier = ParableCarrier(newHttp());
      final result = await carrier.call('some/unmapped/endpoint', const {});
      expect(result, isA<RpcOk>());
      await carrier.close();
    });

    test('a bad token surfaces as a 401 DshHttpException', () async {
      final carrier = ParableCarrier(
        ParableHttp(baseUri: Uri.parse(baseUrl), token: 'nope'),
      );
      await expectLater(
        carrier.call('session/list', const {}),
        throwsA(isA<DshHttpException>().having((e) => e.statusCode, 'statusCode', 401)),
      );
      await carrier.close();
    });
  });

  group('the session address', () {
    test('the follow request carries the id under address', () {
      expect(
        sessionIdOfRequest({
          'address': {'kind': 'session', 'sessionId': 's_abc'},
        }),
        's_abc',
      );
    });

    test('a plain sessionId also works', () {
      expect(sessionIdOfRequest({'sessionId': 's_abc'}), 's_abc');
    });

    test('nothing in, nothing out', () {
      expect(sessionIdOfRequest(null), '');
      expect(sessionIdOfRequest(const {}), '');
    });
  });

  group('the stored messages', () {
    test('a user message is shown (its source is the person)', () {
      final message = parableMessageToDsh({
        'role': 'user',
        'parts': {
          'User': [
            {'Text': '你好'},
          ],
        },
      }, index: 0);
      expect(message.role, MessageRole.user);
      expect(message.source.isHuman, isTrue, reason: 'the renderer only draws user messages whose source is the person');
      expect(message.text, '你好');
    });

    test('an assistant message is the model', () {
      final message = parableMessageToDsh({
        'role': 'assistant',
        'parts': {
          'Assistant': [
            {'Text': '你好！'},
          ],
        },
      }, index: 0);
      expect(message.source.isHuman, isFalse);
      expect(message.text, '你好！');
    });

    test('a tool result carries the call it answers', () {
      final message = parableMessageToDsh({
        'role': 'user',
        'parts': {
          'User': [
            {
              'ToolResult': {'id': 'call_1', 'content': 'output', 'is_error': false},
            },
          ],
        },
      }, index: 0);
      expect(message.toolCallId, 'call_1');
    });

    test('a thinking block becomes reasoning', () {
      final message = parableMessageToDsh({
        'role': 'assistant',
        'parts': {
          'Assistant': [
            {
              'Thinking': {'text': 'hmm', 'signature': '', 'ms': 42},
            },
          ],
        },
      }, index: 0);
      expect(message.reasoning, 'hmm');
    });
  });

  group('the DSH client on top of the carrier', () {
    test('the client reaches the connected state', () async {
      final carrier = ParableCarrier(newHttp());
      final client = await DshClient.connectCarrier(carrier);
      expect(client.mux.state, DshConnectionState.connected);
      await client.close();
    });

    test('listSessions returns the live sessions', () async {
      final carrier = ParableCarrier(newHttp());
      final client = await DshClient.connectCarrier(carrier);
      final sessions = await client.listSessions();
      expect(sessions, isA<List<SessionSummary>>());
      for (final session in sessions) {
        expect(session.sessionId, isNotEmpty);
      }
      await client.close();
    });
  });
}
