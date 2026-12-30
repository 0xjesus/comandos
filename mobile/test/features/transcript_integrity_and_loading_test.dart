import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_item.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/outbox/send_result.dart';
import 'package:comandos_mobile/features/chat/outbox_bubble.dart';
import 'package:comandos_mobile/features/chat/transcript_merge.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemOutboxStore implements OutboxStore {
  List<OutboxItem> saved = <OutboxItem>[];
  @override
  Future<List<OutboxItem>> load() async => saved;
  @override
  Future<void> save(List<OutboxItem> items) async => saved = List<OutboxItem>.from(items);
}

class _AlwaysOkTransport implements MessageTransport {
  @override
  Future<SendResult> send(OutboxItem item) async => const Delivered();
  @override
  Future<SendResult> lookup(OutboxItem item) async => const UnknownReceipt();
  @override
  Future<SendResult> legacySend(OutboxItem item) async => const Delivered();
  @override
  Future<int?> countUserMessages(String session, String? pane, String text) async => 0;
}

ChatMessage _msg(String id, ChatRole role, String text) =>
    ChatMessage(role, text, id: id);

void main() {
  test('ChatHistory.applyLive never produces duplicate ids when an older id re-enters live', () {
    final ChatHistory h = ChatHistory();
    h.applyLive(<ChatMessage>[
      _msg('m1', ChatRole.user, 'uno'),
      _msg('m2', ChatRole.assistant, 'dos'),
      _msg('m3', ChatRole.user, 'tres'),
    ]);
    // Window shifts forward: m1 moves into _older.
    h.applyLive(<ChatMessage>[
      _msg('m2', ChatRole.assistant, 'dos'),
      _msg('m3', ChatRole.user, 'tres'),
      _msg('m4', ChatRole.assistant, 'cuatro'),
    ]);
    expect(h.messages.map((ChatMessage m) => m.id).toList(), <String>['m1', 'm2', 'm3', 'm4']);

    // Server reloads slightly wider window containing m1 again: must NOT duplicate m1.
    h.applyLive(<ChatMessage>[
      _msg('m1', ChatRole.user, 'uno'),
      _msg('m2', ChatRole.assistant, 'dos'),
      _msg('m3', ChatRole.user, 'tres'),
      _msg('m4', ChatRole.assistant, 'cuatro'),
    ]);
    final List<String> ids = h.messages.map((ChatMessage m) => m.id).toList();
    expect(ids, <String>['m1', 'm2', 'm3', 'm4']);
    expect(ids.toSet().length, ids.length);
  });

  test('Outbox scopes baseline per pane and settles merged multi-line follow-ups', () async {
    int clock = 1000;
    int seq = 0;
    final Outbox box = Outbox(
      store: _MemOutboxStore(),
      transport: _AlwaysOkTransport(),
      now: () => clock,
      newId: () => 'id-${++seq}',
    );
    await box.load();
    box.setHost('127.0.0.1:4777');

    // Pane 1 sends "si" (baseline 0).
    await box.enqueue(session: 'split', pane: '%1', text: 'si', transcriptBaseline: 0);
    // Pane 2 sends "si" (baseline 0): must NOT be inflated by Pane 1's copy.
    final OutboxItem pane2 = await box.enqueue(session: 'split', pane: '%2', text: 'si', transcriptBaseline: 0);
    expect(pane2.transcriptBaseline, 0);

    // Rapid follow-ups merged by agent input buffer into one multi-line user turn.
    await box.enqueue(session: 's1', pane: '%9', text: 'sin limite de lugares', transcriptBaseline: 0);
    await box.enqueue(session: 's1', pane: '%9', text: 'quita los 30 lugares', transcriptBaseline: 0);
    await Future<void>.delayed(Duration.zero);

    box.observeTranscript('s1', <String>['sin limite de lugares\nquita los 30 lugares'], pane: '%9');
    expect(box.itemsFor('s1'), isEmpty);
  });

  testWidgets('OutboxBubble renders clear loading indicators for sending and delivered states',
      (WidgetTester tester) async {
    OutboxItem item(OutboxState st) => OutboxItem(
          id: 'o1',
          host: '127.0.0.1:4777',
          session: 's1',
          pane: '%1',
          text: 'hola',
          createdAtMs: 1798600000000,
          nextAttemptAtMs: 1798600000000,
          state: st,
        );

    Widget wrap(OutboxItem it, {bool agentWorking = false}) => MaterialApp(
          home: Scaffold(
            body: OutboxBubble(
              item: it,
              blocked: false,
              palette: DesktopPalette.noche,
              agentWorking: agentWorking,
              onRetry: () {},
              onEdit: () {},
              onDiscard: () {},
              onArrived: () {},
            ),
          ),
        );

    await tester.pumpWidget(wrap(item(OutboxState.sending)));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Enviando…'), findsOneWidget);

    await tester.pumpWidget(wrap(item(OutboxState.delivered), agentWorking: false));
    expect(find.text('Recibido · esperando respuesta…'), findsOneWidget);

    await tester.pumpWidget(wrap(item(OutboxState.delivered), agentWorking: true));
    expect(find.text('Recibido · en cola del agente'), findsOneWidget);
  });
}
