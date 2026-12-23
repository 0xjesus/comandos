import 'ask_prompt.dart';
import 'json_read.dart';

enum ChatRole {
  user,
  assistant,
  tool;

  static ChatRole? parse(String r) {
    switch (r) {
      case 'u':
        return ChatRole.user;
      case 'a':
        return ChatRole.assistant;
      case 't':
        return ChatRole.tool;
    }
    return null;
  }
}

/// One transcript entry. Only `r` and `t` are used; the server's HTML (`h`)
/// is ignored on purpose.
class ChatMessage {
  ChatMessage(this.role, this.text) : hash = Object.hash(role, text);

  final ChatRole role;

  /// Raw markdown, ≤ 6000 chars (server clips with "…").
  final String text;
  final int hash;

  /// Parsed markdown, filled lazily by the renderer and reused while this
  /// object lives (objects are reused across polls when content is equal).
  Object? renderCache;

  bool sameAs(ChatMessage o) => hash == o.hash && role == o.role && text == o.text;

  static ChatMessage? tryParse(Map<String, Object?> m) {
    final ChatRole? role = ChatRole.parse(readString(m, 'r'));
    if (role == null) return null;
    return ChatMessage(role, readString(m, 't'));
  }
}

/// Pending MCP hub 1-use approval rendered inline inside the chat feed
/// (`POST /api/hub/approval-decide`).
class HubApproval {
  const HubApproval({
    required this.id,
    required this.server,
    required this.tool,
    required this.preview,
    required this.actionLabel,
    this.remainingSecs,
  });

  final String id;
  final String server;
  final String tool;
  final String preview;
  final String actionLabel;
  final int? remainingSecs;

  static HubApproval? tryParse(Object? json) {
    final Map<String, Object?>? m = asMap(json);
    if (m == null) return null;
    final String id = readString(m, 'id');
    if (id.isEmpty) return null;
    final Object? rem = m['remainingSecs'];
    final String label = readString(m, 'actionLabel');
    return HubApproval(
      id: id,
      server: readString(m, 'server'),
      tool: readString(m, 'tool'),
      preview: readString(m, 'preview'),
      actionLabel: label.isEmpty ? 'Aprobar 1 vez' : label,
      remainingSecs: rem is num ? rem.toInt() : null,
    );
  }
}

/// `POST /chat/transcript` answer.
class TranscriptResponse {
  const TranscriptResponse({
    required this.unchanged,
    required this.token,
    required this.messages,
    this.pane,
    this.agent,
    this.age,
    this.ask,
    this.hubApproval,
  });

  /// True when `since` equalled the current token: nothing moved.
  final bool unchanged;
  final String token;
  final List<ChatMessage> messages;
  final String? pane;
  final String? agent;

  /// Seconds since the transcript file changed.
  final int? age;
  final AskPrompt? ask;
  final HubApproval? hubApproval;

  static TranscriptResponse? tryParse(Object? json) {
    final Map<String, Object?>? m = asMap(json);
    if (m == null) return null;
    if (m['ok'] == false) return null;
    final Object? age = m['age'];
    return TranscriptResponse(
      unchanged: readBool(m, 'unchanged'),
      token: readString(m, 'token'),
      pane: readStringOrNull(m, 'pane'),
      agent: readStringOrNull(m, 'agent'),
      age: age is num ? age.toInt() : null,
      ask: AskPrompt.tryParse(m['ask']),
      hubApproval: HubApproval.tryParse(m['hubApproval']),
      messages: <ChatMessage>[
        for (final Map<String, Object?> e in readMapList(m, 'messages'))
          if (ChatMessage.tryParse(e) case final ChatMessage msg) msg,
      ],
    );
  }
}
