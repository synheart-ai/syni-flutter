import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:syni/agent.dart';
import 'package:syni/runtime.dart';

// State answers (syni-runtime 0.8.0, C ABI 2.0): the plan call, the `state`
// on a chat request, and the response's `answer` object.
void main() {
  const persona = SyniPersona(
    id: 'companion.v1',
    displayName: 'Syni',
    systemPrompt: 'Be warm, grounded, and concise.',
    responseSchemaId: 'chat',
  );

  group('state on a turn', () {
    test('leaves the persona to the runtime, keeping the host policy', () {
      const request = SyniTurnRequest(
        requestId: 'turn-2',
        systemPolicy: 'Never diagnose.',
        task: SyniTaskContract(instruction: 'Answer the latest message.'),
        userMessage: 'How was my week?',
        state: {'today': '2026-12-02'},
      );
      final system = request.toRuntimeRequest(persona).toJson()['system'];
      expect(system, isNot(contains(persona.systemPrompt)));
      expect(system, contains('Never diagnose.'));
      expect(system, contains('Answer the latest message.'));

      const plain = SyniTurnRequest(
        requestId: 'turn-3',
        task: SyniTaskContract(instruction: 'Answer the latest message.'),
        userMessage: 'hi',
      );
      expect(plain.toRuntimeRequest(persona).toJson()['system'],
          contains(persona.systemPrompt));
    });

    test('is sent to the runtime as given', () {
      const state = {
        'today': '2026-12-01',
        'tone': 'neutral',
        'first_turn': true,
        'period': {'facts': <Object>[]},
      };
      const request = SyniTurnRequest(
        requestId: 'turn-1',
        task: SyniTaskContract(instruction: 'Answer the latest message.'),
        userMessage: 'How was my week?',
        state: state,
      );

      final json = request.toRuntimeRequest(persona).toJson();

      expect(json['state'], state);
      expect(jsonDecode(jsonEncode(json))['state']['today'], '2026-12-01');
    });

    test('is left out when not given', () {
      const request = SyniTurnRequest(
        requestId: 'turn-2',
        task: SyniTaskContract(instruction: 'Answer the latest message.'),
        userMessage: 'Hello',
      );
      expect(
          request.toRuntimeRequest(persona).toJson(), isNot(contains('state')));
    });
  });

  group('answer object', () {
    test('a checked reply that was replaced', () {
      final response = SyniRuntimeResponse.fromJson(jsonEncode({
        'type': 'chat_response',
        'data': {'message': 'Your stress was above your usual this week.'},
        'answer': {
          'checked': true,
          'replaced': 'level_moved',
          'mentioned': 'w2026-11-27:streak:stress:you',
        },
      }));
      expect(response.answer, isNotNull);
      expect(response.answer!.checked, isTrue);
      expect(response.answer!.replaced, 'level_moved');
      expect(response.answer!.mentioned, 'w2026-11-27:streak:stress:you');
    });

    test('a stopped turn comes back unchecked', () {
      final response = SyniRuntimeResponse.fromJson(jsonEncode({
        'type': 'chat_response',
        'data': {'message': 'Partial'},
        'answer': {'checked': false},
      }));
      expect(response.answer!.checked, isFalse);
      expect(response.answer!.replaced, isNull);
    });

    test('is null on a turn without state', () {
      final response = SyniRuntimeResponse.fromJson(jsonEncode({
        'type': 'chat_response',
        'data': {'message': 'Hi'},
      }));
      expect(response.answer, isNull);
    });
  });

  group('answers plan', () {
    test('a period and now', () {
      final plan = SyniRuntime.parseAnswersPlan('{"period":"week","now":true}');
      expect(plan.period, 'week');
      expect(plan.now, isTrue);
      expect(plan.isEmpty, isFalse);
    });

    test('neither', () {
      final plan = SyniRuntime.parseAnswersPlan('{"period":null,"now":false}');
      expect(plan.period, isNull);
      expect(plan.now, isFalse);
      expect(plan.isEmpty, isTrue);
    });

    test('a refused request is a typed error', () {
      expect(
        () => SyniRuntime.parseAnswersPlan(
          '{"ok":false,"error":{"code":"INVALID_ARGUMENT",'
          '"message":"message is required","retryable":false}}',
        ),
        throwsA(isA<SyniRuntimeError>()
            .having((e) => e.code, 'code', 'INVALID_ARGUMENT')),
      );
    });

    test('malformed output is a protocol error', () {
      expect(() => SyniRuntime.parseAnswersPlan('not json'),
          throwsA(isA<SyniRuntimeError>()));
    });
  });

  test('capabilities report state answers', () {
    final caps = SyniRuntimeCapabilities.fromJson(jsonEncode({
      'api_versions': ['1.0', '2.0'],
      'answers': {'plan': true, 'state': true},
    }));
    expect(caps.supportsAnswers, isTrue);

    final older = SyniRuntimeCapabilities.fromJson(jsonEncode({
      'api_versions': ['1.0', '2.0'],
    }));
    expect(older.supportsAnswers, isFalse);
    expect(SyniRuntimeCapabilities.legacy.supportsAnswers, isFalse);
  });
}
