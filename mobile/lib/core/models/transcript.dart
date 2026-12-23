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

/// One transcript entry. Only `r`, `t` and `id` are used; the server's HTML
/// (`h`) is ignored on purpose.
class ChatMessage {
  ChatMessage(this.role, this.text, {this.id = ''}) : hash = Object.hash(role, text);

  final ChatRole role;

  /// Raw markdown (the server clips a huge one with "…").
  final String text;

  /// The server's name of this message: the same in every poll and in every
  /// page of older messages, and what `before` takes to read what is above
  /// it. Empty from a desktop that sends none (then nothing can be paged).
  final String id;
  final int hash;

  /// Parsed markdown, filled lazily by the renderer and reused while this
  /// object lives (objects are reused across polls when content is equal).
  Object? renderCache;

  bool sameAs(ChatMessage o) => hash == o.hash && role == o.role && text == o.text;

  static ChatMessage? tryParse(Map<String, Object?> m) {
    final ChatRole? role = ChatRole.parse(readString(m, 'r'));
    if (role == null) return null;
    return ChatMessage(role, readString(m, 't'), id: readString(m, 'id'));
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
    this.hasMore = false,
    this.oldestCursor,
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

  /// Older messages exist above this window, and [oldestCursor] reads them
  /// (`before`). False and null from a desktop that cannot page.
  final bool hasMore;
  final String? oldestCursor;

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
      hasMore: readBool(m, 'hasMore'),
      oldestCursor: readStringOrNull(m, 'oldestCursor'),
      messages: <ChatMessage>[
        for (final Map<String, Object?> e in readMapList(m, 'messages'))
          if (ChatMessage.tryParse(e) case final ChatMessage msg) msg,
      ],
    );
  }
}

/// `POST /chat/transcript` with `before`: the messages right above a cursor,
/// oldest first. Nothing of the live state comes with it.
class TranscriptPage {
  const TranscriptPage({required this.messages, required this.hasMore, this.oldestCursor});

  final List<ChatMessage> messages;

  /// Something is still above this page, and [oldestCursor] reads it.
  final bool hasMore;
  final String? oldestCursor;

  static TranscriptPage? tryParse(Object? json) {
    final Map<String, Object?>? m = asMap(json);
    if (m == null || m['ok'] == false) return null;
    final String? cursor = readStringOrNull(m, 'oldestCursor');
    return TranscriptPage(
      // A desktop that knows no pages answers its live window: without ids
      // it is not a page, and it must not be pasted above the chat.
      messages: <ChatMessage>[
        for (final Map<String, Object?> e in readMapList(m, 'messages'))
          if (ChatMessage.tryParse(e) case final ChatMessage msg when msg.id.isNotEmpty) msg,
      ],
      hasMore: readBool(m, 'hasMore') && cursor != null && cursor.isNotEmpty,
      oldestCursor: cursor,
    );
  }
}
