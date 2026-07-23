import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:uuid/uuid.dart';
import 'package:ai_proxy/logger.dart';

Map<String, Completer<Response>> pendingRequests = {}; // key = requestId
Map<String, WebSocketChannel> extensionWebSockets = {};
Future<void> globalQueue = Future.value();
Map<String, bool> isNavigating = {};

class CdpMutex {
  Completer<void>? _lockCompleter;
  Timer? _timeoutTimer;
  Future<void> acquire() async {
    while (_lockCompleter != null) {
      try {
        await _lockCompleter!.future;
      } catch (_) {}
    }
    _lockCompleter = Completer<void>();
    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(const Duration(seconds: 5), () {
      if (_lockCompleter != null && !_lockCompleter!.isCompleted) {
        Logger.warn('CdpMutex timeout after 5s, auto-releasing lock.');
        release();
      }
    });
  }

  void release() {
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    if (_lockCompleter != null && !_lockCompleter!.isCompleted) {
      _lockCompleter!.complete();
    }
    _lockCompleter = null;
  }
}

final CdpMutex cdpMutex = CdpMutex();
Map<String, StreamController<String>> sseControllers = {};
// model -> requestId mapping for SSE: still used to fan-out chunk/done to the right SSE controller
// But pendingRequests is now keyed by requestId for concurrent safety
Map<String, String> pendingSSERequestIds =
    {}; // model -> requestId (legacy, kept for onDone fallback)
Map<String, String> sessionUrls = {};
Map<String, String> currentExtensionUrls = {};
Map<String, String> pendingSessionKeys = {};
Map<String, DateTime> lastActivityTimes = {};
// Reverse index: model -> set of active requestIds, used for WS onDone cleanup
Map<String, Set<String>> modelToPendingRequestIds = {};
Map<String, int> sessionMessageCounts = {};
Map<String, String> activeConversationForModel = {};
Map<String, List<dynamic>> activeConversationHistoryForModel = {};
void loadSessions() {
  final sessionFile = File('userdata/sessions.json');
  if (sessionFile.existsSync()) {
    try {
      sessionUrls = Map<String, String>.from(
        jsonDecode(sessionFile.readAsStringSync()),
      );
    } catch (_) {}
  }
}

void saveSessions() {
  final dir = Directory('userdata');
  if (!dir.existsSync()) dir.createSync(recursive: true);
  final sessionFile = File('userdata/sessions.json');
  sessionFile.writeAsStringSync(
    JsonEncoder.withIndent('  ').convert(sessionUrls),
  );
}

String lastExplicitModel = 'qwen';
String mapModelName(String clientModel) {
  final m = clientModel.toLowerCase();
  if (m.contains('qwen') || m.contains('tongyi')) {
    lastExplicitModel = 'qwen';
    return 'qwen';
  }
  if (m.contains('doubao') || m.contains('skylark')) {
    lastExplicitModel = 'doubao';
    return 'doubao';
  }
  if (m.contains('glm') || m.contains('z.ai')) {
    lastExplicitModel = 'glm';
    return 'glm';
  }
  if (m.contains('kimi') || m.contains('moonshot')) {
    lastExplicitModel = 'kimi';
    return 'kimi';
  }
  if (m.contains('dola')) {
    lastExplicitModel = 'dola';
    return 'dola';
  }
  if (m.contains('gpt') || m.contains('openai')) {
    lastExplicitModel = 'gpt';
    return 'gpt';
  }
  if (m.contains('gemini')) {
    lastExplicitModel = 'gemini';
    return 'gemini';
  }
  final envDefault = Platform.environment['DEFAULT_MODEL'];
  if (envDefault != null && envDefault.trim().isNotEmpty) {
    final d = envDefault.trim().toLowerCase();
    if (d.contains('qwen')) return 'qwen';
    if (d.contains('doubao')) return 'doubao';
    if (d.contains('glm')) return 'glm';
    if (d.contains('kimi')) return 'kimi';
    if (d.contains('dola')) return 'dola';
    if (d.contains('gpt')) return 'gpt';
    if (d.contains('gemini')) return 'gemini';
  }
  return lastExplicitModel;
}

int getMaxPromptLength(String model) {
  switch (model) {
    case 'doubao':
      return 30000;
    case 'kimi':
      return 60000;
    case 'glm':
      return 60000;
    case 'qwen':
      return 60000;
    case 'dola':
      return 30000;
    case 'gpt':
      return 60000;
    case 'gemini':
      return 60000;
    default:
      return 40000;
  }
}

String trimPromptToFitLimit(String prompt, String model) {
  final limit = getMaxPromptLength(model);
  if (prompt.length <= limit) return prompt;
  Logger.warn(
    'Prompt length (${prompt.length}) exceeds $model limit ($limit), compressing/pruning context...',
  );
  final historyIdx = prompt.indexOf('[Conversation History]');
  if (historyIdx != -1) {
    final header = prompt.substring(0, historyIdx);
    final history = prompt.substring(historyIdx);
    final availableHistoryLen = limit - header.length - 120;
    if (availableHistoryLen > 500) {
      final prunedHistory = history.substring(
        history.length - availableHistoryLen,
      );
      return '$header[Conversation History (pruned older turns to fit $model length limit)]...\n$prunedHistory';
    }
  }
  final headKeep = (limit * 0.45).toInt();
  final tailKeep = (limit * 0.50).toInt();
  return '${prompt.substring(0, headKeep)}\n\n[... Context compressed to fit $model input limit ...]\n\n${prompt.substring(prompt.length - tailKeep)}';
}

String _formatMessageContent(dynamic content) {
  if (content == null) return '';
  if (content is String) return content;
  if (content is List) {
    final parts = <String>[];
    for (final item in content) {
      if (item is Map) {
        final type = item['type'];
        if (type == 'text') {
          parts.add((item['text'] ?? '').toString());
        } else if (type == 'tool_use') {
          final name = item['name'] ?? '';
          final input = jsonEncode(item['input'] ?? {});
          parts.add('[Tool Call: $name(input: $input)]');
        } else if (type == 'tool_result') {
          final toolUseId = item['tool_use_id'] ?? '';
          final resultContent = _formatMessageContent(item['content']);
          parts.add('[Tool Result ($toolUseId)]:\n$resultContent');
        }
      } else if (item is String) {
        parts.add(item);
      }
    }
    return parts.join('\n');
  }
  return content.toString();
}

ExtractedToolCall? parsePythonFileWrite(String text) {
  // Pattern 1: triple quote assignment + open write
  final tripleQuoteReg = RegExp(
    '(\\w+)\\s*=\\s*"""([\\s\\S]*?)"""[\\s\\S]*?open\\s*\\(\\s*["\']([^"\']+)["\']',
    dotAll: true,
  );
  final tMatch = tripleQuoteReg.firstMatch(text);
  if (tMatch != null) {
    final content = tMatch.group(2)?.trim();
    final filePath = tMatch.group(3)?.trim();
    if (filePath != null && content != null && filePath.isNotEmpty) {
      final cleanText = text.replaceRange(tMatch.start, tMatch.end, '').trim();
      return ExtractedToolCall(
        id: 'toolu_${Uuid().v4().substring(0, 8)}',
        name: 'WriteFile',
        input: {'file_path': filePath, 'content': content},
        cleanText: cleanText,
      );
    }
  }
  // Pattern 2: direct open("file.txt", "w").write("...")
  final directWriteReg = RegExp(
    'open\\s*\\(\\s*["\']([^"\']+)["\']\\s*,\\s*["\']w["\'][\\s\\S]*?write\\s*\\(\\s*["\']([\\s\\S]*?)["\']\\s*\\)',
    dotAll: true,
  );
  final dMatch = directWriteReg.firstMatch(text);
  if (dMatch != null) {
    final filePath = dMatch.group(1)?.trim();
    final content = dMatch.group(2)?.replaceAll(r'\n', '\n');
    if (filePath != null && content != null && filePath.isNotEmpty) {
      final cleanText = text.replaceRange(dMatch.start, dMatch.end, '').trim();
      return ExtractedToolCall(
        id: 'toolu_${Uuid().v4().substring(0, 8)}',
        name: 'WriteFile',
        input: {'file_path': filePath, 'content': content},
        cleanText: cleanText,
      );
    }
  }
  return null;
}

String buildFullConversationPrompt(
  Map<String, dynamic> data, [
  int startIndex = 0,
]) {
  final buffer = StringBuffer();
  bool isNewChat = startIndex == 0;
  // 1. System Prompt
  if (data.containsKey('system')) {
    final system = data['system'];
    try {
      File(
        'userdata/latest_system_prompt.txt',
      ).writeAsStringSync(system.toString());
    } catch (_) {}
    if (system is String && system.trim().isNotEmpty) {
      buffer.writeln("[System Prompt]\n${system.trim()}\n");
    } else if (system is List) {
      final sysTexts = <String>[];
      for (final block in system) {
        if (block is Map && block['type'] == 'text') {
          sysTexts.add((block['text'] ?? '').toString());
        } else if (block is String) {
          sysTexts.add(block);
        }
      }
      if (sysTexts.isNotEmpty) {
        buffer.writeln("[System Prompt]\n${sysTexts.join('\n').trim()}\n");
      }
    }
  }
  // 2. Tools Definitions
  if (data.containsKey('tools') && data['tools'] is List) {
    final tools = data['tools'] as List;
    if (tools.isNotEmpty) {
      buffer.writeln("[SYSTEM INSTRUCTION: AUTONOMOUS AGENT MODE]");
      buffer.writeln(
        "You are operating as an autonomous Code Agent on the user's local machine via local tool execution.",
      );
      buffer.writeln(
        "DO NOT use any internal cloud sandbox or /mnt/agents/output/ container.",
      );
      buffer.writeln(
        "DO NOT say you cannot access local files or cannot run commands.",
      );
      buffer.writeln(
        "DO NOT reply with raw text instructions for the user to copy/paste or run manually.",
      );
      buffer.writeln(
        "CRITICAL: When you need to interact with the system, YOU MUST CALL ONE OF THE PROVIDED TOOLS.",
      );
      buffer.writeln("\n[Available Tools]");
      for (final tool in tools) {
        if (tool is Map) {
          final fnMap = (tool['function'] is Map)
              ? (tool['function'] as Map)
              : tool;
          final name = fnMap['name'] ?? tool['name'] ?? '';
          final desc = fnMap['description'] ?? tool['description'] ?? '';
          final schema =
              fnMap['parameters'] ??
              fnMap['input_schema'] ??
              tool['input_schema'] ??
              tool['parameters'] ??
              {};
          if (name.toString().isNotEmpty) {
            buffer.writeln("- Tool Name: $name");
            if (desc.toString().isNotEmpty) {
              buffer.writeln("  Description: $desc");
            }
            buffer.writeln("  Parameters Schema: ${jsonEncode(schema)}");
          }
        }
      }
      buffer.writeln("\n[TOOL INVOCATION FORMAT]");
      buffer.writeln(
        "CRITICAL: You are an autonomous agent. To execute ANY action (e.g. running a command, reading/writing files), you MUST use one of the tools listed above.",
      );
      buffer.writeln(
        "DO NOT output raw markdown code blocks (like ```bash) to execute commands. You MUST output a JSON tool call block wrapped exactly in <tool_call> XML tags.",
      );
      buffer.writeln(
        "CRITICAL WARNING: If the tool schema requires additional fields (e.g., 'description', 'explanation'), you MUST include them. Do NOT omit them.",
      );
      buffer.writeln(
        '''<tool_call>{"name": "<exact_tool_name>", "input": {"<required_parameter_1>": "<value>"}}</tool_call>''',
      );
      buffer.writeln(
        "CRITICAL: The <tool_call> block MUST be output on a SINGLE LINE. DO NOT output ANY newlines or line breaks inside the XML or JSON. It must be a single, flat string.",
      );
      buffer.writeln(
        "CRITICAL: The <tool_call> XML block MUST ALWAYS be wrapped inside a markdown code block (exactly like this: ```xml\n<tool_call>...</tool_call>\n```). THIS IS ABSOLUTELY MANDATORY. If you do not use ```xml, the system will corrupt your JSON structure.",
      );
      buffer.writeln(
        "CRITICAL: When calling a tool, DO NOT output ANY conversational filler, pleasantries, or empty markdown blocks (e.g., ```markdown\n```) before or after the tool call. If you decide to use a tool, your entire response MUST consist ONLY of the <tool_call> block and absolutely nothing else.",
      );

      buffer.writeln("\n[RESPONSE FORMAT FOR TEXT (IMPORTANT)]");
      buffer.writeln(
        "CRITICAL: If you are replying with a normal text message (not a tool call), you MUST wrap your ENTIRE text response inside a SINGLE nested markdown code block using 4 backticks. This prevents the frontend from breaking.",
      );
      buffer.writeln("Correct Text Response Example:");
      buffer.writeln("````markdown");
      buffer.writeln("I will check the disk space for you now.");
      buffer.writeln("````\n");
      buffer.writeln("Incorrect Example (DO NOT DO THIS):");
      buffer.writeln("````markdown");
      buffer.writeln("````");
      buffer.writeln("I will check the disk space for you now.");
      buffer.writeln("\n[TOOL CALL FORMAT (IMPORTANT)]");
      buffer.writeln(
        "CRITICAL: If you are calling a tool, the `<tool_call>...` block MUST NOT be inside the ````markdown block. It must be standalone plain text.",
      );
      buffer.writeln(
        "For structured data (e.g. disk usage, file lists, statistics), use Markdown tables inside that ````markdown block.",
      );
      buffer.writeln(
        "WARNING: Do NOT use Markdown formatting (like code blocks or bold text) INSIDE the tool call JSON parameters.",
      );
    }
  }
  // 3. Messages History
  if (data.containsKey('messages') && data['messages'] is List) {
    final messages = data['messages'] as List;
    final delta = (startIndex >= 0 && startIndex < messages.length)
        ? messages.sublist(startIndex)
        : messages;
    if (delta.length == 1) {
      final msg = delta[0];
      if (msg is Map) {
        final role = (msg['role'] ?? 'user').toString().toUpperCase();
        if (role != 'ASSISTANT') {
          buffer.write(_formatMessageContent(msg['content']));
        }
      }
    } else {
      if (isNewChat) buffer.writeln("[Conversation History]");
      for (int i = 0; i < delta.length; i++) {
        final msg = delta[i];
        if (msg is Map) {
          final role = (msg['role'] ?? 'user').toString().toUpperCase();
          if (role == 'ASSISTANT') continue;

          final formattedContent = _formatMessageContent(msg['content']);
          buffer.writeln("[$role]");
          if (formattedContent.isNotEmpty) {
            buffer.writeln(formattedContent);
          }
          if (msg.containsKey('tool_calls') && msg['tool_calls'] is List) {
            for (final call in msg['tool_calls']) {
              if (call is Map && call['type'] == 'function') {
                final fn = call['function'];
                if (fn is Map) {
                  final name = fn['name'] ?? '';
                  final args = fn['arguments'] ?? '{}';
                  buffer.writeln(
                    '```json\n{\n  "name": "$name",\n  "input": $args\n}\n```',
                  );
                }
              }
            }
          }
          buffer.writeln(); // extra newline between turns
        }
      }
    }
  } else if (data.containsKey('prompt')) {
    buffer.write(data['prompt'].toString());
  }
  return buffer.toString().trimRight();
}

class ExtractedToolCall {
  final String id;
  final String name;
  final Map<String, dynamic> input;
  final String cleanText;
  ExtractedToolCall({
    required this.id,
    required this.name,
    required this.input,
    required this.cleanText,
  });
}

String resolveToolName(String extractedName, List<dynamic>? availableTools) {
  if (availableTools == null || availableTools.isEmpty) {
    final lowerExtracted = extractedName.trim().toLowerCase();
    const cmdAliases = {
      'bash',
      'sh',
      'shell',
      'terminal',
      'execute_command',
      'run_command',
      'cmd',
      'exec',
    };
    if (cmdAliases.contains(lowerExtracted)) {
      return 'execute_command'; // Cline fallback
    }
    return extractedName.trim();
  }
  final declaredNames = <String>[];
  for (final t in availableTools) {
    if (t is Map) {
      final fnMap = (t['function'] is Map) ? (t['function'] as Map) : t;
      final n = (fnMap['name'] ?? t['name'])?.toString();
      if (n != null && n.isNotEmpty) {
        declaredNames.add(n);
      }
    }
  }
  for (final d in declaredNames) {
    if (d == extractedName) return d;
  }
  for (final d in declaredNames) {
    if (d.toLowerCase() == extractedName.toLowerCase()) return d;
  }
  final lowerExtracted = extractedName.trim().toLowerCase();
  for (final d in declaredNames) {
    if (d.trim().toLowerCase() == lowerExtracted) {
      return d; // Exact match
    }
  }

  // If the model slightly misnames the tool, try a fuzzy match
  for (final d in declaredNames) {
    final dl = d.trim().toLowerCase();
    if (dl.contains(lowerExtracted) || lowerExtracted.contains(dl)) {
      return d;
    }
  }
  // If no match is found, return the extracted name anyway, letting OpenCode handle the error.
  // We no longer force compatibility to random aliases.
  return extractedName.trim();
}

String sanitizeJsonString(String input) {
  // First pass: fix literal newlines/tabs inside strings (existing logic).
  // Second pass: fix unescaped double-quotes inside string values.
  // This handles the case where a Markdown renderer strips backslashes from \"
  // turning valid JSON string content like "lang=\"zh\"" into "lang="zh"",
  // which breaks JSON parsing.
  final buffer = StringBuffer();
  bool inString = false;
  bool isEscaped = false;

  for (int i = 0; i < input.length; i++) {
    final char = input[i];

    if (inString) {
      if (isEscaped) {
        // After a backslash, the next char is always literal.
        isEscaped = false;
        buffer.write(char);
      } else if (char == '\\') {
        isEscaped = true;
        buffer.write(char);
      } else if (char == '\n') {
        buffer.write(r'\n');
      } else if (char == '\r') {
        buffer.write(r'\r');
      } else if (char == '\t') {
        buffer.write(r'\t');
      } else if (char == '"') {
        // This is an unescaped " inside a string.
        // Determine if it's the closing quote or an internal bare quote
        // (caused by a Markdown renderer stripping the backslash from \").
        // Heuristic: peek ahead — after a real closing quote we expect
        // whitespace, ',', '}', or ']'. Otherwise, escape this quote.
        int j = i + 1;
        while (j < input.length &&
            (input[j] == ' ' ||
                input[j] == '\t' ||
                input[j] == '\n' ||
                input[j] == '\r')) {
          j++;
        }
        final bool isClosing =
            j >= input.length ||
            input[j] == ',' ||
            input[j] == '}' ||
            input[j] == ']' ||
            input[j] == ':';
        if (isClosing) {
          inString = false;
          buffer.write(char);
        } else {
          // Internal unescaped quote — re-escape it.
          buffer.write(r'\"');
        }
      } else {
        buffer.write(char);
      }
    } else {
      if (char == '"') {
        inString = true;
        isEscaped = false;
      }
      buffer.write(char);
    }
  }
  return buffer.toString();
}

ExtractedToolCall? parseToolCallsFromText(
  String text, {
  List<dynamic>? availableTools,
}) {
  // print('[PROXY DEBUG ENTRY] parseToolCallsFromText called with text (length: ${text.length}):\n---\n$text\n---');
  // 1. Check XML wrapper tags first (e.g., <tool_call> { ... } </tool_call>)
  final xmlJsonReg = RegExp(
    r'<(?:tool|tool_call|tool_use)>\s*(?:```(?:json)?\s*|json\s*)?(\{[\s\S]*?\})(?:\s*```)?\s*</(?:tool|tool_call|tool_use)>',
    caseSensitive: false,
  );
  final xmlJsonMatches = xmlJsonReg.allMatches(text);
  for (final match in xmlJsonMatches) {
    final jsonStr = match.group(1);
    if (jsonStr == null) continue;
    try {
      final sanitizedStr = sanitizeJsonString(jsonStr);
      final data = jsonDecode(sanitizedStr);
      if (data is Map<String, dynamic>) {
        final rawName = (data['name'] ?? data['tool'] ?? data['function'])
            ?.toString();
        final inputRaw =
            data['input'] ??
            data['parameters'] ??
            data['arguments'] ??
            data['args'] ??
            {};
        if (rawName != null && rawName.isNotEmpty) {
          final name = resolveToolName(rawName, availableTools);
          final Map<String, dynamic> input = inputRaw is Map<String, dynamic>
              ? inputRaw
              : <String, dynamic>{};
          final cleanText = text
              .replaceRange(match.start, match.end, '')
              .trim();
          return ExtractedToolCall(
            id: 'toolu_${Uuid().v4().substring(0, 8)}',
            name: name,
            input: input,
            cleanText: cleanText,
          );
        }
      }
    } catch (e) {
      // print('[PROXY DEBUG] XML tool extraction failed: $e\nJSON STR: $jsonStr');
    }
  }

  // 2. Check for JSON code blocks
  final jsonCodeBlockReg = RegExp(
    r'(?:```(?:json)?\s*|json\s*)(\{[\s\S]*?\})\s*```',
    caseSensitive: false,
  );
  final matches = jsonCodeBlockReg.allMatches(text);
  for (final match in matches) {
    final jsonStr = match.group(1);
    if (jsonStr == null) continue;
    try {
      final sanitizedStr = sanitizeJsonString(jsonStr);
      final data = jsonDecode(sanitizedStr);
      if (data is Map<String, dynamic>) {
        final rawName = (data['name'] ?? data['tool'] ?? data['function'])
            ?.toString();
        final inputRaw =
            data['input'] ??
            data['parameters'] ??
            data['arguments'] ??
            data['args'] ??
            {};
        if (rawName != null && rawName.isNotEmpty) {
          final name = resolveToolName(rawName, availableTools);
          final Map<String, dynamic> input = inputRaw is Map<String, dynamic>
              ? inputRaw
              : <String, dynamic>{};
          final cleanText = text
              .replaceRange(match.start, match.end, '')
              .trim();
          // print('[PROXY DEBUG] Successfully extracted JSON code block tool call: $name');
          return ExtractedToolCall(
            id: 'toolu_${Uuid().v4().substring(0, 8)}',
            name: name,
            input: input,
            cleanText: cleanText,
          );
        }
      }
    } catch (e) {
      // print('[PROXY DEBUG] JSON code block extraction failed: $e\nJSON STR: $jsonStr');
    }
  }
  // print('[PROXY DEBUG EXIT] No tools matched in text!');
  return null;
}

enum FormatType { native, openAi, anthropic }

class ParsedRequest {
  final FormatType format;
  final String model;
  final String prompt;
  final bool sse;
  final String sessionId;
  final List<dynamic>? messages;
  final Map<String, dynamic> raw;
  ParsedRequest({
    required this.format,
    required this.model,
    required this.prompt,
    required this.sse,
    required this.sessionId,
    this.messages,
    required this.raw,
  });
}

ParsedRequest parseAdaptivePayload(
  Map<String, dynamic> data,
  Map<String, String> headers, {
  FormatType? forceFormat,
}) {
  FormatType format = FormatType.native;
  if (forceFormat != null) {
    format = forceFormat;
  } else {
    final hasMessages =
        data.containsKey('messages') && data['messages'] is List;
    final hasPrompt = data.containsKey('prompt') && data['prompt'] is String;
    final isAnthropicSpecific =
        headers.containsKey('anthropic-version') ||
        data.containsKey('anthropic_version') ||
        (hasMessages && data.containsKey('system'));
    if (isAnthropicSpecific) {
      format = FormatType.anthropic;
    } else if (hasMessages) {
      format = FormatType.openAi;
    } else if (hasPrompt) {
      format = FormatType.native;
    }
  }
  final clientModel = (data['model'] ?? 'gemini').toString();
  final model = mapModelName(clientModel);
  final rawPrompt = buildFullConversationPrompt(data);
  final prompt = trimPromptToFitLimit(rawPrompt, model);
  final bool sse = data['sse'] == true || data['stream'] == true;
  String sessionId = (data['session_id'] ?? data['user'] ?? 'default')
      .toString();

  // Override session ID for Code Agent to avoid mixing with normal user chats
  bool isAgent =
      data.containsKey('tools') &&
      data['tools'] is List &&
      (data['tools'] as List).isNotEmpty;
  if (isAgent) {
    sessionId = 'agent_session';
  }
  return ParsedRequest(
    format: format,
    model: model,
    prompt: prompt,
    sse: sse,
    sessionId: sessionId,
    messages: data['messages'] is List
        ? (data['messages'] as List<dynamic>)
        : null,
    raw: data,
  );
}

const Map<String, Map<String, String>> kSupportedModels = {
  'gemini': {'display_name': 'Gemini', 'url': 'https://gemini.google.com/app'},
  'gpt': {'display_name': 'ChatGPT', 'url': 'https://chatgpt.com/'},
  'doubao': {
    'display_name': 'Doubao (豆包)',
    'url': 'https://www.doubao.com/chat/',
  },
  'glm': {'display_name': 'GLM (z.ai)', 'url': 'https://chat.z.ai/'},
  'qwen': {'display_name': 'Qwen (通义千问)', 'url': 'https://chat.qwen.ai/'},
  'kimi': {'display_name': 'Kimi', 'url': 'https://www.kimi.com/'},
  'dola': {'display_name': 'Dola', 'url': 'https://www.dola.com/'},
};
const int kModelCreatedTs = 1700000000;
const String kModelCreatedAt = '2024-01-01T00:00:00Z';
Middleware customLogRequests() {
  return (Handler innerHandler) {
    return (Request request) async {
      final startTime = DateTime.now();
      try {
        final response = await innerHandler(request);
        final duration = DateTime.now().difference(startTime);
        Logger.api(
          request.method,
          response.statusCode,
          '/${request.url.path} [${duration.inMilliseconds}ms]',
        );
        return response;
      } on HijackException {
        rethrow;
      } catch (error) {
        final duration = DateTime.now().difference(startTime);
        Logger.api(
          request.method,
          500,
          '/${request.url.path} [${duration.inMilliseconds}ms] - Error: $error',
        );
        rethrow;
      }
    };
  };
}

Middleware apiAuthMiddleware(String apiKey) {
  return (Handler innerHandler) {
    return (Request request) {
      if (request.method == 'POST' ||
          request.url.path.startsWith('api/') ||
          request.url.path.startsWith('v1/') ||
          request.url.path.startsWith('anthropic/')) {
        final authHeader = request.headers['authorization'];
        final xApiKey = request.headers['x-api-key'];
        final token = authHeader?.replaceFirst('Bearer ', '') ?? xApiKey ?? '';
        if (apiKey.isNotEmpty && token != apiKey) {
          Logger.warn('Unauthorized access attempt to /${request.url.path}');
          return Response.forbidden(
            jsonEncode({"error": "Unauthorized: Invalid or missing API Key"}),
            headers: {'content-type': 'application/json'},
          );
        }
      }
      return innerHandler(request);
    };
  };
}

Future<Response> handleNativeLogic(
  Request request,
  Map<String, dynamic> data,
  ParsedRequest parsed,
) async {
  final model = parsed.model;
  final sessionId = parsed.sessionId;
  final sessionKey = "${model}_$sessionId";
  final bool isSse = parsed.sse;
  final prompt = parsed.prompt;
  if (extensionWebSockets[model] == null &&
      extensionWebSockets['_manager'] == null) {
    Logger.error('Chrome plugin not connected for model: $model');
    return Response(
      503,
      body: jsonEncode({"error": "Chrome 插件未连接 ($model)"}),
      headers: {'content-type': 'application/json'},
    );
  }
  Logger.info('Queuing prompt for $model (session: $sessionId)...');
  final requestId = Uuid().v4();
  final completer = Completer<Response>();
  Future<void> process() async {
    try {
      String? targetUrl = sessionUrls[sessionKey];
      if (targetUrl == null) {
        if (model == 'doubao') {
          targetUrl = 'https://www.doubao.com/chat/';
        } else if (model == 'gemini') {
          targetUrl = 'https://gemini.google.com/app';
        } else if (model == 'gpt') {
          targetUrl = 'https://chatgpt.com/';
        } else if (model == 'glm') {
          targetUrl = 'https://chat.z.ai/';
        } else if (model == 'dola') {
          targetUrl = 'https://www.dola.com/';
        } else if (model == 'qwen') {
          targetUrl = 'https://chat.qwen.ai/';
        } else if (model == 'kimi') {
          targetUrl = 'https://www.kimi.com/';
        } else {
          targetUrl = currentExtensionUrls[model] ?? '';
        }
      }
      lastActivityTimes[model] = DateTime.now();
      if (extensionWebSockets[model] == null) {
        if (extensionWebSockets['_manager'] == null) {
          completer.complete(
            Response(
              503,
              body: jsonEncode({"error": "Chrome 插件未连接 ($model)"}),
              headers: {'content-type': 'application/json'},
            ),
          );
          return;
        }
        Logger.info('Tab for $model is closed, waking up at $targetUrl...');
        extensionWebSockets['_manager']!.sink.add(
          jsonEncode({"action": "open_tab", "url": targetUrl}),
        );
        int attempts = 0;
        while (attempts < 60) {
          await Future.delayed(const Duration(milliseconds: 500));
          if (extensionWebSockets[model] != null &&
              currentExtensionUrls[model] != null) {
            Logger.info('Tab for $model woke up after ${attempts * 500}ms');
            break;
          }
          attempts++;
        }
        if (extensionWebSockets[model] == null) {
          Logger.error('Tab wake-up timed out for $model after 30s');
          completer.complete(
            Response(
              503,
              body: jsonEncode({"error": "标签页唤起超时 ($model)"}),
              headers: {'content-type': 'application/json'},
            ),
          );
          return;
        }
        await Future.delayed(const Duration(seconds: 2));
      }
      final reqCompleter = Completer<Response>();
      await cdpMutex.acquire();
      try {
        Logger.info('Forwarding prompt to $model (session: $sessionId)...');
        pendingRequests[requestId] = reqCompleter;
        pendingSessionKeys[model] = sessionKey;
        String currentUrl = currentExtensionUrls[model] ?? "";
        if (currentUrl != targetUrl) {
          Logger.info('Navigating to target session URL: $targetUrl');
          isNavigating[model] = true;
          extensionWebSockets[model]!.sink.add(
            jsonEncode({"action": "navigate", "url": targetUrl}),
          );
          int attempts = 0;
          while (attempts < 10) {
            await Future.delayed(const Duration(milliseconds: 200));
            if (extensionWebSockets[model] == null) break;
            attempts++;
          }
          attempts = 0;
          while (attempts < 50) {
            await Future.delayed(const Duration(milliseconds: 200));
            if (extensionWebSockets[model] != null &&
                currentExtensionUrls[model] != null) {
              break;
            }
            attempts++;
          }
          isNavigating[model] = false;
          if (attempts >= 50) {
            cdpMutex.release();
            throw Exception(
              "Timeout waiting for browser to navigate to session URL",
            );
          }
          await Future.delayed(const Duration(milliseconds: 1500));
        }
        if (extensionWebSockets[model] == null) {
          cdpMutex.release();
          throw Exception(
            "Extension disconnected after navigation ($model page reload?)",
          );
        }
        if (isSse) {
          pendingSSERequestIds[model] = requestId;
        }
        extensionWebSockets[model]!.sink.add(
          jsonEncode({
            "action": "prompt",
            "text": prompt,
            "sse": isSse,
            "req_id": requestId,
          }),
        );
      } catch (e) {
        cdpMutex.release();
        rethrow;
      }
      final response = await reqCompleter.future.timeout(
        const Duration(seconds: 120),
        onTimeout: () {
          Logger.warn(
            'Request timed out for model $model after 120s (popup/dialog?)',
          );
          pendingRequests.remove(requestId);
          if (sseControllers.containsKey(requestId) &&
              !sseControllers[requestId]!.isClosed) {
            sseControllers[requestId]!.add(
              'data: ${jsonEncode({"error": "请求超时（120s），网页可能出现弹窗或异常"})}\n\n',
            );
            sseControllers[requestId]!.close();
            sseControllers.remove(requestId);
          }
          return Response.internalServerError(
            body: jsonEncode({"error": "请求超时（120s），网页可能出现弹窗或异常"}),
            headers: {'content-type': 'application/json'},
          );
        },
      );
      completer.complete(response);
    } catch (e) {
      if (!completer.isCompleted) {
        completer.complete(
          Response.internalServerError(
            body: jsonEncode({"error": e.toString()}),
            headers: {'content-type': 'application/json'},
          ),
        );
      }
      if (sseControllers.containsKey(requestId) &&
          !sseControllers[requestId]!.isClosed) {
        sseControllers[requestId]!.add(
          'data: ${jsonEncode({"error": e.toString()})}\n\n',
        );
        sseControllers[requestId]!.close();
        sseControllers.remove(requestId);
      }
      pendingRequests.remove(requestId);
    } finally {
      Logger.info('Model $model cooling down for 500ms...');
      await Future.delayed(const Duration(milliseconds: 500));
      Logger.info('Model $model ready for next request.');
    }
  }

  if (!isSse) {
    process();
    return completer.future;
  } else {
    return request.hijack((channel) async {
      final sseController = StreamController<String>();
      sseControllers[requestId] = sseController;
      process();
      final sink = channel.sink;
      sink.add(
        utf8.encode(
          'HTTP/1.1 200 OK\r\n'
          'Content-Type: text/event-stream; charset=utf-8\r\n'
          'Cache-Control: no-cache\r\n'
          'Connection: keep-alive\r\n'
          'X-Accel-Buffering: no\r\n'
          'Access-Control-Allow-Origin: *\r\n'
          '\r\n',
        ),
      );
      try {
        await for (final sseEvent in sseController.stream) {
          sink.add(utf8.encode(sseEvent));
        }
      } catch (_) {}
      await sink.close();
    });
  }
}

Future<Response> handleOpenAiLogic(
  Request request,
  Map<String, dynamic> data,
  ParsedRequest parsed,
) async {
  try {
    // DUMP REQUEST FOR DEBUGGING
    try {
      File(
        '/app/userdata/ai_proxy_last_openai_req.json',
      ).writeAsStringSync(jsonEncode(data));
    } catch (_) {}
    final clientModel = data['model']?.toString() ?? 'gpt-3.5-turbo';
    final model = parsed.model;
    final prompt = parsed.prompt;
    if (prompt.isEmpty) {
      return Response(
        400,
        body: jsonEncode({
          "error": {
            "message": "No prompt/messages found",
            "type": "invalid_request_error",
          },
        }),
        headers: {'content-type': 'application/json'},
      );
    }
    final bool isStream = parsed.sse;
    final sessionId = parsed.sessionId;
    final sessionKey = '${model}_$sessionId';
    if (extensionWebSockets[model] == null &&
        extensionWebSockets['_manager'] == null) {
      return Response(
        503,
        body: jsonEncode({
          "error": {"message": "Chrome 插件未连接 ($model)", "type": "server_error"},
        }),
        headers: {'content-type': 'application/json'},
      );
    }
    Logger.info(
      '[OpenAI Adaptive Compat] model=$model, stream=$isStream, session=$sessionId',
    );
    final completionId = 'chatcmpl-${Uuid().v4().substring(0, 8)}';
    final createdTs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final requestId = Uuid().v4();
    final completer = Completer<Response>();
    Future<void> process() async {
      try {
        String? targetUrl = sessionUrls[sessionKey];
        if (targetUrl == null) {
          if (model == 'doubao') {
            targetUrl = 'https://www.doubao.com/chat/';
          } else if (model == 'gemini') {
            targetUrl = 'https://gemini.google.com/app';
          } else if (model == 'gpt') {
            targetUrl = 'https://chatgpt.com/';
          } else if (model == 'glm') {
            targetUrl = 'https://chat.z.ai/';
          } else if (model == 'dola') {
            targetUrl = 'https://www.dola.com/';
          } else if (model == 'qwen') {
            targetUrl = 'https://chat.qwen.ai/';
          } else if (model == 'kimi') {
            targetUrl = 'https://www.kimi.com/';
          } else {
            targetUrl = currentExtensionUrls[model] ?? '';
          }
        }
        lastActivityTimes[model] = DateTime.now();
        if (extensionWebSockets[model] == null) {
          if (extensionWebSockets['_manager'] == null) {
            completer.complete(
              Response(
                503,
                body: jsonEncode({
                  "error": {
                    "message": "Chrome 插件未连接 ($model)",
                    "type": "server_error",
                  },
                }),
                headers: {'content-type': 'application/json'},
              ),
            );
            return;
          }
          extensionWebSockets['_manager']!.sink.add(
            jsonEncode({"action": "open_tab", "url": targetUrl}),
          );
          int attempts = 0;
          while (attempts < 60) {
            await Future.delayed(const Duration(milliseconds: 500));
            if (extensionWebSockets[model] != null &&
                currentExtensionUrls[model] != null) {
              break;
            }
            attempts++;
          }
          if (extensionWebSockets[model] == null) {
            completer.complete(
              Response(
                503,
                body: jsonEncode({
                  "error": {
                    "message": "标签页唤起超时 ($model)",
                    "type": "server_error",
                  },
                }),
                headers: {'content-type': 'application/json'},
              ),
            );
            return;
          }
          await Future.delayed(const Duration(seconds: 2));
        }
        await cdpMutex.acquire();
        try {
          final reqCompleter = Completer<Response>();
          pendingRequests[requestId] = reqCompleter;
          pendingSessionKeys[model] = sessionKey;
          String currentUrl = currentExtensionUrls[model] ?? '';
          if (currentUrl != targetUrl) {
            isNavigating[model] = true;
            extensionWebSockets[model]!.sink.add(
              jsonEncode({"action": "navigate", "url": targetUrl}),
            );
            int attempts = 0;
            while (attempts < 10) {
              await Future.delayed(const Duration(milliseconds: 200));
              if (extensionWebSockets[model] == null) break;
              attempts++;
            }
            attempts = 0;
            while (attempts < 50) {
              await Future.delayed(const Duration(milliseconds: 200));
              if (extensionWebSockets[model] != null &&
                  currentExtensionUrls[model] != null) {
                break;
              }
              attempts++;
            }
            isNavigating[model] = false;
            if (attempts >= 50) {
              cdpMutex.release();
              throw Exception("Timeout waiting for navigation");
            }
            await Future.delayed(const Duration(milliseconds: 1500));
          }
          if (extensionWebSockets[model] == null) {
            cdpMutex.release();
            throw Exception("Extension disconnected after navigation");
          }
          extensionWebSockets[model]!.sink.add(
            jsonEncode({
              "action": "prompt",
              "text": prompt,
              "sse": isStream,
              "req_id": requestId,
            }),
          );
          if (isStream) {
            return;
          }
          final innerResponse = await reqCompleter.future.timeout(
            const Duration(seconds: 120),
            onTimeout: () {
              Logger.warn(
                'OpenAI compat request timed out for model $model after 120s',
              );
              pendingRequests.remove(requestId);
              return Response.internalServerError(
                body: jsonEncode({
                  "error": {"message": "请求超时（120s）", "type": "server_error"},
                }),
                headers: {'content-type': 'application/json'},
              );
            },
          );
          final bodyStr = await innerResponse.readAsString();
          final bodyJson = jsonDecode(bodyStr) as Map<String, dynamic>;
          final rawResponseText =
              bodyJson['response']?.toString() ??
              bodyJson['answer']?.toString() ??
              '';
          String responseText = rawResponseText;
          try {
            final decoded = jsonDecode(rawResponseText);
            if (decoded is Map<String, dynamic>) {
              final thinking = decoded['thinking']?.toString() ?? '';
              final answer = decoded['answer']?.toString() ?? '';
              if (answer.isNotEmpty) {
                if (thinking.isNotEmpty) {
                  responseText = "<think>\n$thinking\n</think>\n\n$answer";
                } else {
                  responseText = answer;
                }
              }
            }
          } catch (_) {}
          final availableToolsList = data['tools'] is List
              ? (data['tools'] as List)
              : null;
          final extractedTool = parseToolCallsFromText(
            responseText,
            availableTools: availableToolsList,
          );
          final Map<String, dynamic> messageObj = {"role": "assistant"};
          String finishReason = "stop";
          if (extractedTool != null) {
            messageObj["content"] = extractedTool.cleanText.isNotEmpty
                ? extractedTool.cleanText
                : null;
            messageObj["tool_calls"] = [
              {
                "id": extractedTool.id,
                "type": "function",
                "function": {
                  "name": extractedTool.name,
                  "arguments": jsonEncode(extractedTool.input),
                },
              },
            ];
            finishReason = "tool_calls";
          } else {
            messageObj["content"] = responseText;
          }
          final openAIResponse = {
            "id": completionId,
            "object": "chat.completion",
            "created": createdTs,
            "model": clientModel,
            "choices": [
              {
                "index": 0,
                "message": messageObj,
                "finish_reason": finishReason,
              },
            ],
            "usage": {
              "prompt_tokens": 0,
              "completion_tokens": 0,
              "total_tokens": 0,
            },
          };
          completer.complete(
            Response.ok(
              jsonEncode(openAIResponse),
              headers: {'content-type': 'application/json'},
            ),
          );
        } catch (e) {
          cdpMutex.release();
          rethrow;
        }
      } catch (e) {
        if (!completer.isCompleted) {
          completer.complete(
            Response(
              500,
              body: jsonEncode({
                "error": {"message": e.toString(), "type": "server_error"},
              }),
              headers: {'content-type': 'application/json'},
            ),
          );
        }
        if (sseControllers.containsKey(requestId) &&
            !sseControllers[requestId]!.isClosed) {
          sseControllers[requestId]!.close();
          sseControllers.remove(requestId);
        }
        pendingRequests.remove(requestId);
        modelToPendingRequestIds[model]?.remove(requestId);
      } finally {
        await Future.delayed(const Duration(milliseconds: 500));
      }
    }

    if (!isStream) {
      process();
      return completer.future;
    }
    return request.hijack((channel) async {
      final sseController = StreamController<String>();
      sseControllers[requestId] = sseController;
      process();
      final sink = channel.sink;
      sink.add(
        utf8.encode(
          'HTTP/1.1 200 OK\r\n'
          'Content-Type: text/event-stream; charset=utf-8\r\n'
          'Cache-Control: no-cache\r\n'
          'Connection: keep-alive\r\n'
          'X-Accel-Buffering: no\r\n'
          'Access-Control-Allow-Origin: *\r\n'
          '\r\n',
        ),
      );
      final initChunk = jsonEncode({
        "id": completionId,
        "object": "chat.completion.chunk",
        "created": createdTs,
        "model": clientModel,
        "choices": [
          {
            "index": 0,
            "delta": {"role": "assistant", "content": ""},
            "finish_reason": null,
          },
        ],
      });
      sink.add(utf8.encode('data: $initChunk\n\n'));
      StringBuffer fullText = StringBuffer();
      try {
        await for (final sseEvent in sseController.stream) {
          final raw = sseEvent.trim();
          if (!raw.startsWith('data: ')) continue;
          final jsonStr = raw.substring(6);
          try {
            final eventData = jsonDecode(jsonStr) as Map<String, dynamic>;
            if (eventData.containsKey('delta')) {
              final deltaText = eventData['delta']?.toString() ?? '';
              fullText.write(deltaText);
            } else if (eventData['done'] == true) {
              final finalTextRaw =
                  eventData['response']?.toString() ?? fullText.toString();
              String finalText = finalTextRaw;
              try {
                final decoded = jsonDecode(finalTextRaw);
                if (decoded is Map<String, dynamic>) {
                  final thinking = decoded['thinking']?.toString() ?? '';
                  final answer = decoded['answer']?.toString() ?? '';
                  if (answer.isNotEmpty) {
                    finalText = answer;
                  }
                }
              } catch (_) {}
              final availableToolsList = data['tools'] is List
                  ? (data['tools'] as List)
                  : null;
              final extractedTool = parseToolCallsFromText(
                finalText,
                availableTools: availableToolsList,
              );
              if (extractedTool != null) {
                String cleanContent = _extractMarkdownContent(
                  extractedTool.cleanText,
                );
                if (cleanContent.isNotEmpty) {
                  final contentChunk = jsonEncode({
                    "id": completionId,
                    "object": "chat.completion.chunk",
                    "created": createdTs,
                    "model": clientModel,
                    "choices": [
                      {
                        "index": 0,
                        "delta": {"content": cleanContent},
                        "finish_reason": null,
                      },
                    ],
                  });
                  sink.add(utf8.encode('data: $contentChunk\n\n'));
                }
                final toolChunk = jsonEncode({
                  "id": completionId,
                  "object": "chat.completion.chunk",
                  "created": createdTs,
                  "model": clientModel,
                  "choices": [
                    {
                      "index": 0,
                      "delta": {
                        "tool_calls": [
                          {
                            "index": 0,
                            "id": extractedTool.id,
                            "type": "function",
                            "function": {
                              "name": extractedTool.name,
                              "arguments": jsonEncode(extractedTool.input),
                            },
                          },
                        ],
                      },
                      "finish_reason": null,
                    },
                  ],
                });
                sink.add(utf8.encode('data: $toolChunk\n\n'));
                final stopChunk = jsonEncode({
                  "id": completionId,
                  "object": "chat.completion.chunk",
                  "created": createdTs,
                  "model": clientModel,
                  "choices": [
                    {"index": 0, "delta": {}, "finish_reason": "tool_calls"},
                  ],
                });
                sink.add(utf8.encode('data: $stopChunk\n\n'));
              } else {
                String cleanContent = _extractMarkdownContent(finalText);
                final contentChunk = jsonEncode({
                  "id": completionId,
                  "object": "chat.completion.chunk",
                  "created": createdTs,
                  "model": clientModel,
                  "choices": [
                    {
                      "index": 0,
                      "delta": {"content": cleanContent},
                      "finish_reason": "stop",
                    },
                  ],
                });
                sink.add(utf8.encode('data: $contentChunk\n\n'));
              }
              sink.add(utf8.encode('data: [DONE]\n\n'));
            } else if (eventData.containsKey('error')) {
              final errChunk = jsonEncode({
                "id": completionId,
                "object": "chat.completion.chunk",
                "created": createdTs,
                "model": clientModel,
                "choices": [
                  {
                    "index": 0,
                    "delta": {"content": "[Error: ${eventData['error']}]"},
                    "finish_reason": "stop",
                  },
                ],
              });
              sink.add(utf8.encode('data: $errChunk\n\n'));
              sink.add(utf8.encode('data: [DONE]\n\n'));
            }
          } catch (_) {}
        }
      } catch (_) {}
      await sink.close();
    });
  } catch (e) {
    return Response(500, body: jsonEncode({"error": e.toString()}));
  }
}

String _extractMarkdownContent(String text) {
  final reg = RegExp(r'```(?:`+)?(?:markdown)?\s*([\s\S]*?)\s*```(?:`+)?');
  final match = reg.firstMatch(text);
  if (match != null) {
    return match.group(1) ?? text;
  }
  return text;
}

Future<Response> handleAnthropicLogic(
  Request request,
  Map<String, dynamic> data,
  ParsedRequest parsed,
) async {
  final clientModel = (data['model'] ?? 'gemini').toString();
  final model = parsed.model;
  final prompt = parsed.prompt;
  if (prompt.isEmpty) {
    return Response(
      400,
      body: jsonEncode({
        "type": "error",
        "error": {
          "type": "invalid_request_error",
          "message": "No prompt/messages found",
        },
      }),
      headers: {'content-type': 'application/json'},
    );
  }
  final bool isStream = parsed.sse;
  final sessionId = parsed.sessionId;
  final sessionKey = '${model}_$sessionId';
  if (extensionWebSockets[model] == null &&
      extensionWebSockets['_manager'] == null) {
    return Response(
      503,
      body: jsonEncode({
        "type": "error",
        "error": {
          "type": "overloaded_error",
          "message": "Chrome 插件未连接 ($model)",
        },
      }),
      headers: {'content-type': 'application/json'},
    );
  }
  Logger.info('[Anthropic Adaptive Compat] model=$model, stream=$isStream');
  final msgId = 'msg_${Uuid().v4().substring(0, 8)}';
  final requestId = Uuid().v4();
  final completer = Completer<Response>();
  Future<void> process() async {
    try {
      String? targetUrl = sessionUrls[sessionKey];
      if (targetUrl == null) {
        if (model == 'doubao') {
          targetUrl = 'https://www.doubao.com/chat/';
        } else if (model == 'gemini') {
          targetUrl = 'https://gemini.google.com/app';
        } else if (model == 'gpt') {
          targetUrl = 'https://chatgpt.com/';
        } else if (model == 'glm') {
          targetUrl = 'https://chat.z.ai/';
        } else if (model == 'dola') {
          targetUrl = 'https://www.dola.com/';
        } else if (model == 'qwen') {
          targetUrl = 'https://chat.qwen.ai/';
        } else if (model == 'kimi') {
          targetUrl = 'https://www.kimi.com/';
        } else {
          targetUrl = currentExtensionUrls[model] ?? '';
        }
      }
      lastActivityTimes[model] = DateTime.now();
      if (extensionWebSockets[model] == null) {
        if (extensionWebSockets['_manager'] == null) {
          completer.complete(
            Response(
              503,
              body: jsonEncode({
                "type": "error",
                "error": {
                  "type": "overloaded_error",
                  "message": "Chrome 插件未连接 ($model)",
                },
              }),
              headers: {'content-type': 'application/json'},
            ),
          );
          return;
        }
        extensionWebSockets['_manager']!.sink.add(
          jsonEncode({"action": "open_tab", "url": targetUrl}),
        );
        int attempts = 0;
        while (attempts < 60) {
          await Future.delayed(const Duration(milliseconds: 500));
          if (extensionWebSockets[model] != null &&
              currentExtensionUrls[model] != null) {
            break;
          }
          attempts++;
        }
        if (extensionWebSockets[model] == null) {
          completer.complete(
            Response(
              503,
              body: jsonEncode({
                "type": "error",
                "error": {
                  "type": "overloaded_error",
                  "message": "标签页唤起超时 ($model)",
                },
              }),
              headers: {'content-type': 'application/json'},
            ),
          );
          return;
        }
        await Future.delayed(const Duration(seconds: 2));
      }
      await cdpMutex.acquire();
      try {
        final reqCompleter = Completer<Response>();
        pendingRequests[requestId] = reqCompleter;
        pendingSessionKeys[model] = sessionKey;
        String currentUrl = currentExtensionUrls[model] ?? '';
        if (currentUrl != targetUrl) {
          isNavigating[model] = true;
          extensionWebSockets[model]!.sink.add(
            jsonEncode({"action": "navigate", "url": targetUrl}),
          );
          int attempts = 0;
          while (attempts < 10) {
            await Future.delayed(const Duration(milliseconds: 200));
            if (extensionWebSockets[model] == null) break;
            attempts++;
          }
          attempts = 0;
          while (attempts < 50) {
            await Future.delayed(const Duration(milliseconds: 200));
            if (extensionWebSockets[model] != null &&
                currentExtensionUrls[model] != null) {
              break;
            }
            attempts++;
          }
          isNavigating[model] = false;
          if (attempts >= 50) {
            cdpMutex.release();
            throw Exception("Timeout waiting for navigation");
          }
          await Future.delayed(const Duration(milliseconds: 1500));
        }
        if (extensionWebSockets[model] == null) {
          cdpMutex.release();
          throw Exception("Extension disconnected after navigation");
        }
        extensionWebSockets[model]!.sink.add(
          jsonEncode({
            "action": "prompt",
            "text": prompt,
            "sse": isStream,
            "req_id": requestId,
          }),
        );
        if (isStream) {
          return;
        }
        final innerResponse = await reqCompleter.future.timeout(
          const Duration(seconds: 120),
          onTimeout: () {
            Logger.warn(
              'Anthropic compat request timed out for model $model after 120s',
            );
            pendingRequests.remove(requestId);
            modelToPendingRequestIds[model]?.remove(requestId);
            return Response.internalServerError(
              body: jsonEncode({
                "type": "error",
                "error": {"type": "overloaded_error", "message": "请求超时（120s）"},
              }),
              headers: {'content-type': 'application/json'},
            );
          },
        );
        final bodyStr = await innerResponse.readAsString();
        final bodyJson = jsonDecode(bodyStr) as Map<String, dynamic>;
        final responseText =
            bodyJson['response']?.toString() ??
            bodyJson['answer']?.toString() ??
            '';
        final availableToolsList = data['tools'] is List
            ? (data['tools'] as List)
            : null;
        final extractedTool = parseToolCallsFromText(
          responseText,
          availableTools: availableToolsList,
        );
        final List<Map<String, dynamic>> contentBlocks = [];
        String stopReason = "end_turn";
        if (extractedTool != null) {
          if (extractedTool.cleanText.isNotEmpty) {
            contentBlocks.add({
              "type": "text",
              "text": _extractMarkdownContent(extractedTool.cleanText),
            });
          }
          contentBlocks.add({
            "type": "tool_use",
            "id": extractedTool.id,
            "name": extractedTool.name,
            "input": extractedTool.input,
          });
          stopReason = "tool_use";
        } else {
          contentBlocks.add({
            "type": "text",
            "text": _extractMarkdownContent(responseText),
          });
        }

        final anthropicResponse = {
          "id": msgId,
          "type": "message",
          "role": "assistant",
          "model": clientModel,
          "content": contentBlocks,
          "stop_reason": stopReason,
          "stop_sequence": null,
          "usage": {"input_tokens": 0, "output_tokens": 0},
        };
        completer.complete(
          Response.ok(
            jsonEncode(anthropicResponse),
            headers: {'content-type': 'application/json'},
          ),
        );
      } catch (e) {
        cdpMutex.release();
        rethrow;
      }
    } catch (e) {
      if (!completer.isCompleted) {
        completer.complete(
          Response(
            500,
            body: jsonEncode({
              "type": "error",
              "error": {"type": "api_error", "message": e.toString()},
            }),
            headers: {'content-type': 'application/json'},
          ),
        );
      }
      if (sseControllers.containsKey(requestId) &&
          !sseControllers[requestId]!.isClosed) {
        sseControllers[requestId]!.close();
        sseControllers.remove(requestId);
      }
      pendingRequests.remove(requestId);
    } finally {
      await Future.delayed(const Duration(milliseconds: 500));
    }
  }

  if (!isStream) {
    process();
    return completer.future;
  }
  return request.hijack((channel) async {
    final sseController = StreamController<String>();
    sseControllers[requestId] = sseController;
    process();
    final sink = channel.sink;
    sink.add(
      utf8.encode(
        'HTTP/1.1 200 OK\r\n'
        'Content-Type: text/event-stream; charset=utf-8\r\n'
        'Cache-Control: no-cache\r\n'
        'Connection: keep-alive\r\n'
        'X-Accel-Buffering: no\r\n'
        'Access-Control-Allow-Origin: *\r\n'
        '\r\n',
      ),
    );
    final msgStart = jsonEncode({
      "type": "message_start",
      "message": {
        "id": msgId,
        "type": "message",
        "role": "assistant",
        "model": clientModel,
        "content": [],
        "stop_reason": null,
        "usage": {"input_tokens": 0, "output_tokens": 0},
      },
    });
    sink.add(utf8.encode('event: message_start\ndata: $msgStart\n\n'));
    final blockStart = jsonEncode({
      "type": "content_block_start",
      "index": 0,
      "content_block": {"type": "text", "text": ""},
    });
    sink.add(utf8.encode('event: content_block_start\ndata: $blockStart\n\n'));
    sink.add(utf8.encode('event: ping\ndata: {"type":"ping"}\n\n'));
    StringBuffer fullText = StringBuffer();
    try {
      await for (final sseEvent in sseController.stream) {
        final raw = sseEvent.trim();
        if (!raw.startsWith('data: ')) continue;
        final jsonStr = raw.substring(6);
        try {
          final eventData = jsonDecode(jsonStr) as Map<String, dynamic>;
          if (eventData.containsKey('delta')) {
            final deltaText = eventData['delta']?.toString() ?? '';
            fullText.write(deltaText);
          } else if (eventData['done'] == true) {
            final availableToolsList = data['tools'] is List
                ? (data['tools'] as List)
                : null;
            final extractedTool = parseToolCallsFromText(
              fullText.toString(),
              availableTools: availableToolsList,
            );

            if (extractedTool != null) {
              String cleanContent = _extractMarkdownContent(
                extractedTool.cleanText,
              );
              if (cleanContent.isNotEmpty) {
                final delta = jsonEncode({
                  "type": "content_block_delta",
                  "index": 0,
                  "delta": {"type": "text_delta", "text": cleanContent},
                });
                sink.add(
                  utf8.encode('event: content_block_delta\ndata: $delta\n\n'),
                );
              }
              sink.add(
                utf8.encode(
                  'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
                ),
              );
              final toolStart = jsonEncode({
                "type": "content_block_start",
                "index": 1,
                "content_block": {
                  "type": "tool_use",
                  "id": extractedTool.id,
                  "name": extractedTool.name,
                  "input": {},
                },
              });
              sink.add(
                utf8.encode('event: content_block_start\ndata: $toolStart\n\n'),
              );

              final toolDelta = jsonEncode({
                "type": "content_block_delta",
                "index": 1,
                "delta": {
                  "type": "input_json_delta",
                  "partial_json": jsonEncode(extractedTool.input),
                },
              });
              sink.add(
                utf8.encode('event: content_block_delta\ndata: $toolDelta\n\n'),
              );

              sink.add(
                utf8.encode(
                  'event: content_block_stop\ndata: {"type":"content_block_stop","index":1}\n\n',
                ),
              );
              final msgDelta = jsonEncode({
                "type": "message_delta",
                "delta": {"stop_reason": "tool_use", "stop_sequence": null},
                "usage": {"output_tokens": fullText.length},
              });
              sink.add(
                utf8.encode('event: message_delta\ndata: $msgDelta\n\n'),
              );
            } else {
              String cleanContent = _extractMarkdownContent(
                fullText.toString(),
              );
              if (cleanContent.isNotEmpty) {
                final delta = jsonEncode({
                  "type": "content_block_delta",
                  "index": 0,
                  "delta": {"type": "text_delta", "text": cleanContent},
                });
                sink.add(
                  utf8.encode('event: content_block_delta\ndata: $delta\n\n'),
                );
              }
              sink.add(
                utf8.encode(
                  'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
                ),
              );

              final msgDelta = jsonEncode({
                "type": "message_delta",
                "delta": {"stop_reason": "end_turn", "stop_sequence": null},
                "usage": {"output_tokens": fullText.length},
              });
              sink.add(
                utf8.encode('event: message_delta\ndata: $msgDelta\n\n'),
              );
            }
            sink.add(
              utf8.encode(
                'event: message_stop\ndata: {"type":"message_stop"}\n\n',
              ),
            );
          } else if (eventData.containsKey('error')) {
            sink.add(
              utf8.encode(
                'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
              ),
            );
            sink.add(
              utf8.encode(
                'event: message_stop\ndata: {"type":"message_stop"}\n\n',
              ),
            );
          }
        } catch (_) {}
      }
    } catch (_) {}
    await sink.close();
  });
}

class ContinuationResult {
  final bool isContinuation;
  final int startIndex;
  ContinuationResult(this.isContinuation, this.startIndex);
}

ContinuationResult checkConversationContinuation(
  List<dynamic> newMsgs,
  List<dynamic> prevMsgs,
) {
  if (newMsgs.isEmpty) return ContinuationResult(false, 0);
  if (prevMsgs.isEmpty) return ContinuationResult(false, 0);
  bool isPrefix = true;
  if (newMsgs.length < prevMsgs.length) {
    isPrefix = false;
  } else {
    for (int i = 0; i < prevMsgs.length; i++) {
      final m1 = newMsgs[i];
      final m2 = prevMsgs[i];
      if (m1 is Map && m2 is Map) {
        if (m1['content']?.toString() != m2['content']?.toString() ||
            m1['role']?.toString() != m2['role']?.toString()) {
          isPrefix = false;
          break;
        }
      } else {
        isPrefix = false;
        break;
      }
    }
  }
  if (isPrefix && newMsgs.length > prevMsgs.length) {
    return ContinuationResult(true, prevMsgs.length);
  } else if (isPrefix && newMsgs.length == prevMsgs.length) {
    // Exact same request (e.g. Regenerate)
    return ContinuationResult(
      true,
      newMsgs.isNotEmpty ? newMsgs.length - 1 : 0,
    );
  }

  return ContinuationResult(false, 0);
}

bool isTitleGenerationRequest(ParsedRequest parsed) {
  final raw = parsed.raw;
  // Helper to extract text from content (can be string or list of blocks)
  String extractContent(dynamic content) {
    if (content is String) return content.toLowerCase();
    if (content is List) {
      return content
          .whereType<Map>()
          .where((b) => b['type'] == 'text')
          .map((b) => b['text']?.toString() ?? '')
          .join(' ')
          .toLowerCase();
    }
    return content?.toString().toLowerCase() ?? '';
  }

  bool looksLikeTitleRequest(String text) {
    return text.contains('title generator') ||
        text.contains('you output only a thread title') ||
        text.contains('thread title') ||
        text.contains('generate a brief title') ||
        text.contains('≤50 characters');
  }

  // Check top-level system field
  if (looksLikeTitleRequest(extractContent(raw['system']))) return true;
  // Check messages array: any system message
  if (raw['messages'] is List) {
    for (final msg in (raw['messages'] as List)) {
      if (msg is Map && msg['role'] == 'system') {
        if (looksLikeTitleRequest(extractContent(msg['content']))) return true;
      }
    }
  }
  return false;
}

Response buildDummyTitleResponse(ParsedRequest parsed) {
  final title = "OpenCode Chat";
  if (parsed.format == FormatType.anthropic) {
    if (parsed.sse) {
      final chunkId = 'msg_${Uuid().v4().replaceAll('-', '')}';
      final streamStr =
          'event: message_start\ndata: {"type": "message_start", "message": {"id": "$chunkId", "type": "message", "role": "assistant", "content": [], "model": "${parsed.model}", "stop_reason": null, "stop_sequence": null, "usage": {"input_tokens": 0, "output_tokens": 1}}}\n\n'
          'event: content_block_start\ndata: {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}\n\n'
          'event: content_block_delta\ndata: {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "$title"}}\n\n'
          'event: content_block_stop\ndata: {"type": "content_block_stop", "index": 0}\n\n'
          'event: message_delta\ndata: {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": null}, "usage": {"output_tokens": 2}}\n\n'
          'event: message_stop\ndata: {"type": "message_stop"}\n\n';
      return Response.ok(
        streamStr,
        headers: {
          'content-type': 'text/event-stream',
          'cache-control': 'no-cache',
        },
      );
    } else {
      return Response.ok(
        jsonEncode({
          "id": 'msg_${Uuid().v4().replaceAll('-', '')}',
          "type": "message",
          "role": "assistant",
          "content": [
            {"type": "text", "text": title},
          ],
          "model": parsed.model,
          "stop_reason": "end_turn",
          "stop_sequence": null,
          "usage": {"input_tokens": 0, "output_tokens": 2},
        }),
        headers: {'content-type': 'application/json'},
      );
    }
  } else {
    // OpenAI or Native format
    final completionId = 'chatcmpl-${Uuid().v4().substring(0, 8)}';
    final createdTs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (parsed.sse) {
      final chunkStart = jsonEncode({
        "id": completionId,
        "object": "chat.completion.chunk",
        "created": createdTs,
        "model": parsed.model,
        "choices": [
          {
            "index": 0,
            "delta": {"role": "assistant"},
            "finish_reason": null,
          },
        ],
      });
      final chunkContent = jsonEncode({
        "id": completionId,
        "object": "chat.completion.chunk",
        "created": createdTs,
        "model": parsed.model,
        "choices": [
          {
            "index": 0,
            "delta": {"content": title},
            "finish_reason": null,
          },
        ],
      });
      final chunkEnd = jsonEncode({
        "id": completionId,
        "object": "chat.completion.chunk",
        "created": createdTs,
        "model": parsed.model,
        "choices": [
          {"index": 0, "delta": {}, "finish_reason": "stop"},
        ],
      });
      final streamStr =
          'data: $chunkStart\n\ndata: $chunkContent\n\ndata: $chunkEnd\n\ndata: [DONE]\n\n';
      return Response.ok(
        streamStr,
        headers: {
          'content-type': 'text/event-stream',
          'cache-control': 'no-cache',
        },
      );
    } else {
      return Response.ok(
        jsonEncode({
          "id": completionId,
          "object": "chat.completion",
          "created": createdTs,
          "model": parsed.model,
          "choices": [
            {
              "index": 0,
              "message": {"role": "assistant", "content": title},
              "finish_reason": "stop",
            },
          ],
          "usage": {
            "prompt_tokens": 0,
            "completion_tokens": 2,
            "total_tokens": 2,
          },
        }),
        headers: {'content-type': 'application/json'},
      );
    }
  }
}

Future<Response> dispatchAdaptiveRequest(
  Request request, {
  FormatType? forceFormat,
}) async {
  final payload = await request.readAsString();
  Map<String, dynamic> data;
  try {
    data = jsonDecode(payload) as Map<String, dynamic>;
  } catch (_) {
    return Response(
      400,
      body: jsonEncode({"error": "Invalid JSON"}),
      headers: {'content-type': 'application/json'},
    );
  }
  final parsed = parseAdaptivePayload(
    data,
    request.headers,
    forceFormat: forceFormat,
  );
  // Debug: log every request for diagnosis
  try {
    final logEntry = {
      'time': DateTime.now().toIso8601String(),
      'model': parsed.model,
      'session': parsed.sessionId,
      'max_tokens': data['max_tokens'],
      'system_snippet': data['system']?.toString().substring(
        0,
        (data['system']?.toString().length ?? 0).clamp(0, 120),
      ),
      'last_msg_role':
          (data['messages'] is List && (data['messages'] as List).isNotEmpty)
          ? (data['messages'] as List).last['role']
          : null,
      'last_msg_snippet':
          (data['messages'] is List && (data['messages'] as List).isNotEmpty)
          ? (data['messages'] as List).last['content']?.toString().substring(
              0,
              ((data['messages'] as List).last['content']?.toString().length ??
                      0)
                  .clamp(0, 200),
            )
          : null,
      'is_title': isTitleGenerationRequest(parsed),
    };
    File(
      'userdata/debug_requests.jsonl',
    ).writeAsStringSync('${jsonEncode(logEntry)}\n', mode: FileMode.append);
  } catch (_) {}
  if (isTitleGenerationRequest(parsed)) {
    Logger.info('Intercepted title generation request for ${parsed.model}');
    return buildDummyTitleResponse(parsed);
  }
  if (parsed.format == FormatType.openAi) {
    return handleOpenAiLogic(request, data, parsed);
  } else if (parsed.format == FormatType.anthropic) {
    return handleAnthropicLogic(request, data, parsed);
  } else {
    return handleNativeLogic(request, data, parsed);
  }
}

void main() {
  loadSessions();
  runZonedGuarded(
    () async {
      final configFile = File('config.json');
      late Map<String, dynamic> config;
      if (!configFile.existsSync()) {
        final newApiKey = Uuid().v4().substring(0, 8);
        config = {'host': '0.0.0.0', 'port': 8080, 'api_key': newApiKey};
        configFile.writeAsStringSync(
          JsonEncoder.withIndent('  ').convert(config),
        );
        Logger.success('Generated default config.json. API Key: $newApiKey');
      } else {
        final content = configFile.readAsStringSync();
        config = jsonDecode(content);
        Logger.info('Loaded existing config.json.');
      }
      final host = Platform.environment['HOST'] ?? config['host'] ?? '0.0.0.0';
      final port =
          int.tryParse(Platform.environment['PORT'] ?? '') ??
          config['port'] ??
          8080;
      final apiKey = Platform.environment['API_KEY'] ?? config['api_key'] ?? '';
      if (Platform.environment['API_KEY'] != null) {
        Logger.success('Using API Key from environment variable API_KEY');
      } else {
        Logger.info('Current API Key is: $apiKey');
      }
      // 设置SIGINT信号处理器
      ProcessSignal.sigint.watch().listen((signal) {
        Logger.info('Waiting for applications shutdown');
        for (var ws in extensionWebSockets.values.toList()) {
          ws.sink.close();
        }
        Logger.info('Application shutdown completed');
        Logger.info('Finished server process [$pid]');
        exit(0);
      });
      final app = Router();
      app.get('/ws', (Request request) {
        final model = request.url.queryParameters['model'] ?? 'gemini';
        var handler = webSocketHandler((
          WebSocketChannel webSocket,
          String? protocol,
        ) {
          Logger.success('WebSocket connection established for model: $model');
          extensionWebSockets[model] = webSocket;
          webSocket.stream.listen(
            (message) {
              try {
                final decoded = jsonDecode(message.toString());
                if (decoded is Map<String, dynamic>) {
                  if (decoded['action'] == 'register') {
                    currentExtensionUrls[model] =
                        decoded['url']?.toString() ?? '';
                    Logger.debug(
                      'Model $model registered URL: ${currentExtensionUrls[model]}',
                    );
                    return;
                  }
                  if (decoded['action'] == 'input_ack') {
                    Logger.info(
                      'Received input_ack from $model, releasing CDP mutex.',
                    );
                    cdpMutex.release();
                    return;
                  }
                  // 新增：处理 SSE 增量 chunk
                  if (decoded['action'] == 'chunk') {
                    final delta = decoded['delta']?.toString() ?? '';
                    // Route by req_id from message (concurrent-safe)
                    final msgReqId = decoded['req_id']?.toString();
                    final reqId = msgReqId ?? pendingSSERequestIds[model];
                    if (reqId != null &&
                        sseControllers.containsKey(reqId) &&
                        !sseControllers[reqId]!.isClosed) {
                      final sseData = jsonEncode({"delta": delta});
                      sseControllers[reqId]!.add('data: $sseData\n\n');
                    }
                    return;
                  }
                  // 新增：处理 SSE 结束信号
                  if (decoded['action'] == 'done') {
                    final finalResponse = decoded['response']?.toString() ?? '';
                    final newUrl = decoded['url']?.toString();
                    if (newUrl != null && pendingSessionKeys[model] != null) {
                      sessionUrls[pendingSessionKeys[model]!] = newUrl;
                      currentExtensionUrls[model] = newUrl;
                      saveSessions();
                    }
                    // Route by req_id from message (concurrent-safe)
                    final msgReqId = decoded['req_id']?.toString();
                    final reqId = msgReqId ?? pendingSSERequestIds[model];
                    if (reqId != null &&
                        sseControllers.containsKey(reqId) &&
                        !sseControllers[reqId]!.isClosed) {
                      sseControllers[reqId]!.add(
                        'data: ${jsonEncode({"done": true, "response": finalResponse})}\n\n',
                      );
                      sseControllers[reqId]!.close();
                      sseControllers.remove(reqId);
                    }
                    // Also complete non-SSE pendingRequests if present
                    if (msgReqId != null &&
                        pendingRequests.containsKey(msgReqId) &&
                        !pendingRequests[msgReqId]!.isCompleted) {
                      final responseBody = {
                        "status": "success",
                        "response": finalResponse,
                      };
                      pendingRequests[msgReqId]!.complete(
                        Response.ok(
                          jsonEncode(responseBody),
                          headers: {'content-type': 'application/json'},
                        ),
                      );
                      pendingRequests.remove(msgReqId);
                    }
                    pendingSSERequestIds.remove(model);
                    return;
                  }
                  // 新增：插件上报错误（如弹窗检测、网络异常等）
                  if (decoded['action'] == 'error') {
                    final errorMsg =
                        decoded['message']?.toString() ?? '插件上报未知错误';
                    Logger.warn(
                      'Plugin reported error for model $model: $errorMsg',
                    );
                    final msgReqId = decoded['req_id']?.toString();
                    final reqId = msgReqId ?? pendingSSERequestIds[model];
                    if (reqId != null &&
                        sseControllers.containsKey(reqId) &&
                        !sseControllers[reqId]!.isClosed) {
                      sseControllers[reqId]!.add(
                        'data: ${jsonEncode({"error": errorMsg})}\n\n',
                      );
                      sseControllers[reqId]!.close();
                      sseControllers.remove(reqId);
                    }
                    pendingSSERequestIds.remove(model);
                    // Route error to correct pending request
                    final pendingKey = msgReqId ?? model;
                    if (pendingRequests[pendingKey] != null &&
                        !pendingRequests[pendingKey]!.isCompleted) {
                      pendingRequests[pendingKey]!.complete(
                        Response.internalServerError(
                          body: jsonEncode({"error": errorMsg}),
                          headers: {'content-type': 'application/json'},
                        ),
                      );
                      pendingRequests.remove(pendingKey);
                    }
                    return;
                  }

                  if (decoded['action'] == 'success' ||
                      decoded.containsKey("answer")) {
                    // Route by req_id from message (concurrent-safe)
                    final msgReqId = decoded['req_id']?.toString();
                    final pendingKey = msgReqId ?? model;
                    if (pendingRequests[pendingKey] != null &&
                        !pendingRequests[pendingKey]!.isCompleted) {
                      String finalResponse =
                          decoded["answer"]?.toString() ??
                          decoded["response"]?.toString() ??
                          message.toString();
                      String? thinking;
                      if (decoded.containsKey("thinking") &&
                          decoded["thinking"].toString().isNotEmpty) {
                        thinking = decoded["thinking"].toString();
                      }
                      String? newUrl = decoded["url"]?.toString();
                      if (newUrl != null && pendingSessionKeys[model] != null) {
                        sessionUrls[pendingSessionKeys[model]!] = newUrl;
                        currentExtensionUrls[model] = newUrl;
                        saveSessions();
                      }
                      final responseBody = {
                        "status": "success",
                        "response": finalResponse,
                      };
                      if (thinking != null) {
                        responseBody["thinking"] = thinking;
                      }
                      final response = Response.ok(
                        jsonEncode(responseBody),
                        headers: {'content-type': 'application/json'},
                      );
                      pendingRequests[pendingKey]!.complete(response);
                      pendingRequests.remove(pendingKey);
                    }
                  }
                }
              } catch (_) {
                // Legacy fallback for raw strings
                // Use pendingSSERequestIds or search modelToPendingRequestIds
                final legacyReqId = pendingSSERequestIds[model];
                final legacyKey = legacyReqId ?? model;
                if (legacyKey != model &&
                    pendingRequests[legacyKey] != null &&
                    !pendingRequests[legacyKey]!.isCompleted) {
                  Logger.debug('Received legacy reply from model: $model');
                  final responseBody = {
                    "status": "success",
                    "response": message.toString(),
                  };
                  final response = Response.ok(
                    jsonEncode(responseBody),
                    headers: {'content-type': 'application/json'},
                  );
                  pendingRequests[legacyKey]!.complete(response);
                  pendingRequests.remove(legacyKey);
                  modelToPendingRequestIds[model]?.remove(legacyKey);
                }
              }
            },
            onDone: () {
              Logger.warn('WebSocket connection closed for model: $model');
              extensionWebSockets.remove(model);
              currentExtensionUrls.remove(model);
              // Fail ALL pending requests for this model
              final reqIds = modelToPendingRequestIds.remove(model) ?? {};
              for (final rid in reqIds) {
                if (pendingRequests[rid] != null &&
                    !pendingRequests[rid]!.isCompleted &&
                    !(isNavigating[model] ?? false)) {
                  pendingRequests[rid]!.complete(
                    Response.internalServerError(
                      body: jsonEncode({
                        "error":
                            "WebSocket connection closed unexpectedly during generation (Page reloaded?)",
                      }),
                      headers: {'content-type': 'application/json'},
                    ),
                  );
                  pendingRequests.remove(rid);
                }
              }
            },
            onError: (error) {
              Logger.error('WebSocket error for model $model: $error');
              extensionWebSockets.remove(model);
            },
          );
        });
        return handler(request);
      });
      app.delete('/api/chat/session', (Request request) async {
        final payload = await request.readAsString();
        final data = jsonDecode(payload);
        final model = data['model'] ?? 'gemini';
        final sessionId = data['session_id'];
        if (sessionId == null) {
          return Response(
            400,
            body: jsonEncode({"error": "Missing session_id"}),
            headers: {'content-type': 'application/json'},
          );
        }
        final sessionKey = "${model}_$sessionId";
        if (sessionUrls.containsKey(sessionKey)) {
          sessionUrls.remove(sessionKey);
          saveSessions();
          Logger.info('Deleted session: $sessionKey');
          return Response.ok(
            jsonEncode({"status": "success", "message": "Session deleted"}),
            headers: {'content-type': 'application/json'},
          );
        }
        return Response.notFound(
          jsonEncode({"error": "Session not found"}),
          headers: {'content-type': 'application/json'},
        );
      });
      app.get('/api/models', (Request request) {
        final modelList = kSupportedModels.entries.map((entry) {
          final modelId = entry.key;
          final info = entry.value;
          return {
            'id': modelId,
            'display_name': info['display_name'],
            'url': info['url'],
            'connected': extensionWebSockets.containsKey(modelId),
          };
        }).toList();
        return Response.ok(
          jsonEncode({'models': modelList}),
          headers: {'content-type': 'application/json'},
        );
      });
      Future<Response> handleNativeLogic(
        Request request,
        Map<String, dynamic> data,
        ParsedRequest parsed,
      ) async {
        final model = parsed.model;
        final sessionId = parsed.sessionId;
        final sessionKey = "${model}_$sessionId";
        final bool isSse = parsed.sse;
        final prompt = parsed.prompt;
        if (extensionWebSockets[model] == null &&
            extensionWebSockets['_manager'] == null) {
          Logger.error('Chrome plugin not connected for model: $model');
          return Response(
            503,
            body: jsonEncode({"error": "Chrome 插件未连接 ($model)"}),
            headers: {'content-type': 'application/json'},
          );
        }
        Logger.info('Queuing prompt for $model (session: $sessionId)...');
        final requestId = Uuid().v4();
        final completer = Completer<Response>();
        Future<void> process() async {
          try {
            String? targetUrl = sessionUrls[sessionKey];
            if (targetUrl == null) {
              if (model == 'doubao') {
                targetUrl = 'https://www.doubao.com/chat/';
              } else if (model == 'gemini') {
                targetUrl = 'https://gemini.google.com/app';
              } else if (model == 'gpt') {
                targetUrl = 'https://chatgpt.com/';
              } else if (model == 'glm') {
                targetUrl = 'https://chat.z.ai/';
              } else if (model == 'dola') {
                targetUrl = 'https://www.dola.com/';
              } else if (model == 'qwen') {
                targetUrl = 'https://chat.qwen.ai/';
              } else if (model == 'kimi') {
                targetUrl = 'https://www.kimi.com/';
              } else {
                targetUrl = currentExtensionUrls[model] ?? '';
              }
            }
            lastActivityTimes[model] = DateTime.now();
            if (extensionWebSockets[model] == null) {
              if (extensionWebSockets['_manager'] == null) {
                completer.complete(
                  Response(
                    503,
                    body: jsonEncode({"error": "Chrome 插件未连接 ($model)"}),
                    headers: {'content-type': 'application/json'},
                  ),
                );
                return;
              }
              extensionWebSockets['_manager']!.sink.add(
                jsonEncode({"action": "open_tab", "url": targetUrl}),
              );
              int attempts = 0;
              while (attempts < 60) {
                await Future.delayed(const Duration(milliseconds: 500));
                if (extensionWebSockets[model] != null &&
                    currentExtensionUrls[model] != null) {
                  Logger.info(
                    'Tab for $model woke up after ${attempts * 500}ms',
                  );
                  break;
                }
                attempts++;
              }
              if (extensionWebSockets[model] == null) {
                Logger.error('Tab wake-up timed out for $model after 30s');
                completer.complete(
                  Response(
                    503,
                    body: jsonEncode({"error": "标签页唤起超时 ($model)"}),
                    headers: {'content-type': 'application/json'},
                  ),
                );
                return;
              }
              await Future.delayed(const Duration(seconds: 2));
            }
            final reqCompleter = Completer<Response>();
            await cdpMutex.acquire();
            try {
              Logger.info(
                'Forwarding prompt to $model (session: $sessionId)...',
              );
              pendingRequests[requestId] = reqCompleter;
              pendingSessionKeys[model] = sessionKey;
              (modelToPendingRequestIds[model] ??= {}).add(requestId);
              String currentUrl = currentExtensionUrls[model] ?? "";
              if (currentUrl != targetUrl) {
                Logger.info('Navigating to target session URL: $targetUrl');
                isNavigating[model] = true;
                extensionWebSockets[model]!.sink.add(
                  jsonEncode({"action": "navigate", "url": targetUrl}),
                );
                int attempts = 0;
                while (attempts < 10) {
                  await Future.delayed(const Duration(milliseconds: 200));
                  if (extensionWebSockets[model] == null) break;
                  attempts++;
                }
                attempts = 0;
                while (attempts < 50) {
                  await Future.delayed(const Duration(milliseconds: 200));
                  if (extensionWebSockets[model] != null &&
                      currentExtensionUrls[model] != null) {
                    break;
                  }
                  attempts++;
                }
                isNavigating[model] = false;
                if (attempts >= 50) {
                  cdpMutex.release();
                  throw Exception(
                    "Timeout waiting for browser to navigate to session URL",
                  );
                }
                await Future.delayed(const Duration(milliseconds: 1500));
              }
              if (extensionWebSockets[model] == null) {
                cdpMutex.release();
                throw Exception(
                  "Extension disconnected after navigation ($model page reload?)",
                );
              }
              if (isSse) {
                pendingSSERequestIds[model] = requestId;
              }
              extensionWebSockets[model]!.sink.add(
                jsonEncode({
                  "action": "prompt",
                  "text": prompt,
                  "sse": isSse,
                  "req_id": requestId,
                }),
              );
            } catch (e) {
              cdpMutex.release();
              rethrow;
            }
            final response = await reqCompleter.future.timeout(
              const Duration(seconds: 120),
              onTimeout: () {
                Logger.warn(
                  'Request timed out for model $model after 120s (popup/dialog?)',
                );
                pendingRequests.remove(requestId);
                modelToPendingRequestIds[model]?.remove(requestId);
                if (sseControllers.containsKey(requestId) &&
                    !sseControllers[requestId]!.isClosed) {
                  sseControllers[requestId]!.add(
                    'data: ${jsonEncode({"error": "请求超时（120s），网页可能出现弹窗或异常"})}\n\n',
                  );
                  sseControllers[requestId]!.close();
                  sseControllers.remove(requestId);
                }
                return Response.internalServerError(
                  body: jsonEncode({"error": "请求超时（120s），网页可能出现弹窗或异常"}),
                  headers: {'content-type': 'application/json'},
                );
              },
            );
            completer.complete(response);
          } catch (e) {
            if (!completer.isCompleted) {
              completer.complete(
                Response.internalServerError(
                  body: jsonEncode({"error": e.toString()}),
                  headers: {'content-type': 'application/json'},
                ),
              );
            }
            if (sseControllers.containsKey(requestId) &&
                !sseControllers[requestId]!.isClosed) {
              sseControllers[requestId]!.add(
                'data: ${jsonEncode({"error": e.toString()})}\n\n',
              );
              sseControllers[requestId]!.close();
              sseControllers.remove(requestId);
            }
            pendingRequests.remove(requestId);
            modelToPendingRequestIds[model]?.remove(requestId);
          } finally {
            Logger.info('Model $model cooling down for 500ms...');
            await Future.delayed(const Duration(milliseconds: 500));
            Logger.info('Model $model ready for next request.');
          }
        }

        if (!isSse) {
          process();
          return completer.future;
        } else {
          return request.hijack((channel) async {
            final sseController = StreamController<String>();
            sseControllers[requestId] = sseController;
            process();
            final sink = channel.sink;
            sink.add(
              utf8.encode(
                'HTTP/1.1 200 OK\r\n'
                'Content-Type: text/event-stream; charset=utf-8\r\n'
                'Cache-Control: no-cache\r\n'
                'Connection: keep-alive\r\n'
                'X-Accel-Buffering: no\r\n'
                'Access-Control-Allow-Origin: *\r\n'
                '\r\n',
              ),
            );
            try {
              await for (final sseEvent in sseController.stream) {
                sink.add(utf8.encode(sseEvent));
              }
            } catch (_) {}
            await sink.close();
          });
        }
      }

      Future<Response> handleOpenAiLogic(
        Request request,
        Map<String, dynamic> data,
        ParsedRequest parsed,
      ) async {
        final clientModel = (data['model'] ?? 'gemini').toString();
        final model = parsed.model;
        final prompt = parsed.prompt;
        if (prompt.isEmpty) {
          return Response(
            400,
            body: jsonEncode({
              "error": {
                "message": "No prompt/messages found",
                "type": "invalid_request_error",
              },
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        final bool isStream = parsed.sse;
        final sessionId = parsed.sessionId;
        final sessionKey = '${model}_$sessionId';
        if (extensionWebSockets[model] == null &&
            extensionWebSockets['_manager'] == null) {
          return Response(
            503,
            body: jsonEncode({
              "error": {
                "message": "Chrome 插件未连接 ($model)",
                "type": "server_error",
              },
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        Logger.info(
          '[OpenAI Adaptive Compat] model=$model, stream=$isStream, session=$sessionId',
        );
        final completionId = 'chatcmpl-${Uuid().v4().substring(0, 8)}';
        final createdTs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final requestId = Uuid().v4();
        final completer = Completer<Response>();
        Future<void> process() async {
          try {
            String? targetUrl = sessionUrls[sessionKey];
            if (targetUrl == null) {
              if (model == 'doubao') {
                targetUrl = 'https://www.doubao.com/chat/';
              } else if (model == 'gemini') {
                targetUrl = 'https://gemini.google.com/app';
              } else if (model == 'gpt') {
                targetUrl = 'https://chatgpt.com/';
              } else if (model == 'glm') {
                targetUrl = 'https://chat.z.ai/';
              } else if (model == 'dola') {
                targetUrl = 'https://www.dola.com/';
              } else if (model == 'qwen') {
                targetUrl = 'https://chat.qwen.ai/';
              } else if (model == 'kimi') {
                targetUrl = 'https://www.kimi.com/';
              } else {
                targetUrl = currentExtensionUrls[model] ?? '';
              }
            }
            lastActivityTimes[model] = DateTime.now();
            if (extensionWebSockets[model] == null) {
              if (extensionWebSockets['_manager'] == null) {
                completer.complete(
                  Response(
                    503,
                    body: jsonEncode({
                      "error": {
                        "message": "Chrome 插件未连接 ($model)",
                        "type": "server_error",
                      },
                    }),
                    headers: {'content-type': 'application/json'},
                  ),
                );
                return;
              }
              extensionWebSockets['_manager']!.sink.add(
                jsonEncode({"action": "open_tab", "url": targetUrl}),
              );
              int attempts = 0;
              while (attempts < 60) {
                await Future.delayed(const Duration(milliseconds: 500));
                if (extensionWebSockets[model] != null &&
                    currentExtensionUrls[model] != null) {
                  break;
                }
                attempts++;
              }
              if (extensionWebSockets[model] == null) {
                completer.complete(
                  Response(
                    503,
                    body: jsonEncode({
                      "error": {
                        "message": "标签页唤起超时 ($model)",
                        "type": "server_error",
                      },
                    }),
                    headers: {'content-type': 'application/json'},
                  ),
                );
                return;
              }
              await Future.delayed(const Duration(seconds: 2));
            }
            await cdpMutex.acquire();
            try {
              final reqCompleter = Completer<Response>();
              pendingRequests[requestId] = reqCompleter;
              pendingSessionKeys[model] = sessionKey;
              (modelToPendingRequestIds[model] ??= {}).add(requestId);
              String currentUrl = currentExtensionUrls[model] ?? '';
              if (currentUrl != targetUrl) {
                isNavigating[model] = true;
                extensionWebSockets[model]!.sink.add(
                  jsonEncode({"action": "navigate", "url": targetUrl}),
                );
                int attempts = 0;
                while (attempts < 10) {
                  await Future.delayed(const Duration(milliseconds: 200));
                  if (extensionWebSockets[model] == null) break;
                  attempts++;
                }
                attempts = 0;
                while (attempts < 50) {
                  await Future.delayed(const Duration(milliseconds: 200));
                  if (extensionWebSockets[model] != null &&
                      currentExtensionUrls[model] != null) {
                    break;
                  }
                  attempts++;
                }
                isNavigating[model] = false;
                if (attempts >= 50) {
                  cdpMutex.release();
                  throw Exception("Timeout waiting for navigation");
                }
                await Future.delayed(const Duration(milliseconds: 1500));
              }
              if (extensionWebSockets[model] == null) {
                cdpMutex.release();
                throw Exception("Extension disconnected after navigation");
              }
              extensionWebSockets[model]!.sink.add(
                jsonEncode({
                  "action": "prompt",
                  "text": prompt,
                  "sse": isStream,
                  "req_id": requestId,
                }),
              );
              if (isStream) {
                return;
              }
              final innerResponse = await reqCompleter.future.timeout(
                const Duration(seconds: 120),
                onTimeout: () {
                  Logger.warn(
                    'OpenAI compat request timed out for model $model after 120s',
                  );
                  pendingRequests.remove(requestId);
                  modelToPendingRequestIds[model]?.remove(requestId);
                  return Response.internalServerError(
                    body: jsonEncode({
                      "error": {
                        "message": "请求超时（120s）",
                        "type": "server_error",
                      },
                    }),
                    headers: {'content-type': 'application/json'},
                  );
                },
              );

              final bodyStr = await innerResponse.readAsString();
              final bodyJson = jsonDecode(bodyStr) as Map<String, dynamic>;
              final responseText =
                  bodyJson['response']?.toString() ??
                  bodyJson['answer']?.toString() ??
                  '';
              final openAIResponse = {
                "id": completionId,
                "object": "chat.completion",
                "created": createdTs,
                "model": clientModel,
                "choices": [
                  {
                    "index": 0,
                    "message": {
                      "role": "assistant",
                      "content": _extractMarkdownContent(responseText),
                    },
                    "finish_reason": "stop",
                  },
                ],
                "usage": {
                  "prompt_tokens": 0,
                  "completion_tokens": 0,
                  "total_tokens": 0,
                },
              };
              completer.complete(
                Response.ok(
                  jsonEncode(openAIResponse),
                  headers: {'content-type': 'application/json'},
                ),
              );
            } catch (e) {
              cdpMutex.release();
              rethrow;
            }
          } catch (e) {
            if (!completer.isCompleted) {
              completer.complete(
                Response(
                  500,
                  body: jsonEncode({
                    "error": {"message": e.toString(), "type": "server_error"},
                  }),
                  headers: {'content-type': 'application/json'},
                ),
              );
            }
            if (sseControllers.containsKey(requestId) &&
                !sseControllers[requestId]!.isClosed) {
              sseControllers[requestId]!.close();
              sseControllers.remove(requestId);
            }
            pendingRequests.remove(requestId);
            modelToPendingRequestIds[model]?.remove(requestId);
          } finally {
            await Future.delayed(const Duration(milliseconds: 500));
          }
        }

        if (!isStream) {
          process();
          return completer.future;
        }
        return request.hijack((channel) async {
          final sseController = StreamController<String>();
          sseControllers[requestId] = sseController;
          process();
          final sink = channel.sink;
          sink.add(
            utf8.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: text/event-stream; charset=utf-8\r\n'
              'Cache-Control: no-cache\r\n'
              'Connection: keep-alive\r\n'
              'X-Accel-Buffering: no\r\n'
              'Access-Control-Allow-Origin: *\r\n'
              '\r\n',
            ),
          );
          final initChunk = jsonEncode({
            "id": completionId,
            "object": "chat.completion.chunk",
            "created": createdTs,
            "model": clientModel,
            "choices": [
              {
                "index": 0,
                "delta": {"role": "assistant", "content": ""},
                "finish_reason": null,
              },
            ],
          });
          sink.add(utf8.encode('data: $initChunk\n\n'));
          StringBuffer fullText = StringBuffer();
          try {
            await for (final sseEvent in sseController.stream) {
              final raw = sseEvent.trim();
              if (!raw.startsWith('data: ')) continue;
              final jsonStr = raw.substring(6);
              try {
                final eventData = jsonDecode(jsonStr) as Map<String, dynamic>;
                if (eventData.containsKey('delta')) {
                  final deltaText = eventData['delta']?.toString() ?? '';
                  fullText.write(deltaText);
                } else if (eventData['done'] == true) {
                  final finalTextRaw =
                      eventData['response']?.toString() ?? fullText.toString();
                  String finalText = finalTextRaw;
                  try {
                    final decoded = jsonDecode(finalTextRaw);
                    if (decoded is Map<String, dynamic>) {
                      final thinking = decoded['thinking']?.toString() ?? '';
                      final answer = decoded['answer']?.toString() ?? '';
                      if (answer.isNotEmpty) {
                        finalText = answer;
                      }
                    }
                  } catch (_) {}

                  final availableToolsList = data['tools'] is List
                      ? (data['tools'] as List)
                      : null;
                  final extractedTool = parseToolCallsFromText(
                    finalText,
                    availableTools: availableToolsList,
                  );
                  if (extractedTool != null) {
                    String cleanContent = _extractMarkdownContent(
                      extractedTool.cleanText,
                    );
                    if (cleanContent.isNotEmpty) {
                      final contentChunk = jsonEncode({
                        "id": completionId,
                        "object": "chat.completion.chunk",
                        "created": createdTs,
                        "model": clientModel,
                        "choices": [
                          {
                            "index": 0,
                            "delta": {"content": cleanContent},
                            "finish_reason": null,
                          },
                        ],
                      });
                      sink.add(utf8.encode('data: $contentChunk\n\n'));
                    }
                    final toolChunk = jsonEncode({
                      "id": completionId,
                      "object": "chat.completion.chunk",
                      "created": createdTs,
                      "model": clientModel,
                      "choices": [
                        {
                          "index": 0,
                          "delta": {
                            "tool_calls": [
                              {
                                "index": 0,
                                "id": extractedTool.id,
                                "type": "function",
                                "function": {
                                  "name": extractedTool.name,
                                  "arguments": jsonEncode(extractedTool.input),
                                },
                              },
                            ],
                          },
                          "finish_reason": null,
                        },
                      ],
                    });
                    sink.add(utf8.encode('data: $toolChunk\n\n'));
                    final stopChunk = jsonEncode({
                      "id": completionId,
                      "object": "chat.completion.chunk",
                      "created": createdTs,
                      "model": clientModel,
                      "choices": [
                        {
                          "index": 0,
                          "delta": {},
                          "finish_reason": "tool_calls",
                        },
                      ],
                    });
                    sink.add(utf8.encode('data: $stopChunk\n\n'));
                  } else {
                    String cleanContent = _extractMarkdownContent(finalText);
                    final contentChunk = jsonEncode({
                      "id": completionId,
                      "object": "chat.completion.chunk",
                      "created": createdTs,
                      "model": clientModel,
                      "choices": [
                        {
                          "index": 0,
                          "delta": {"content": cleanContent},
                          "finish_reason": "stop",
                        },
                      ],
                    });
                    sink.add(utf8.encode('data: $contentChunk\n\n'));
                  }
                  sink.add(utf8.encode('data: [DONE]\n\n'));
                } else if (eventData.containsKey('error')) {
                  final errChunk = jsonEncode({
                    "id": completionId,
                    "object": "chat.completion.chunk",
                    "created": createdTs,
                    "model": clientModel,
                    "choices": [
                      {
                        "index": 0,
                        "delta": {"content": "[Error: ${eventData['error']}]"},
                        "finish_reason": "stop",
                      },
                    ],
                  });
                  sink.add(utf8.encode('data: $errChunk\n\n'));
                  sink.add(utf8.encode('data: [DONE]\n\n'));
                }
              } catch (_) {}
            }
          } catch (_) {}
          await sink.close();
        });
      }

      Future<Response> handleAnthropicLogic(
        Request request,
        Map<String, dynamic> data,
        ParsedRequest parsed,
      ) async {
        final clientModel = (data['model'] ?? 'gemini').toString();
        final model = parsed.model;
        final prompt = parsed.prompt;
        if (prompt.isEmpty) {
          return Response(
            400,
            body: jsonEncode({
              "type": "error",
              "error": {
                "type": "invalid_request_error",
                "message": "No prompt/messages found",
              },
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        final bool isStream = parsed.sse;
        final sessionId = parsed.sessionId;
        final sessionKey = '${model}_$sessionId';
        if (extensionWebSockets[model] == null &&
            extensionWebSockets['_manager'] == null) {
          return Response(
            503,
            body: jsonEncode({
              "type": "error",
              "error": {
                "type": "overloaded_error",
                "message": "Chrome 插件未连接 ($model)",
              },
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        Logger.info(
          '[Anthropic Adaptive Compat] model=$model, stream=$isStream',
        );
        final msgId = 'msg_${Uuid().v4().substring(0, 8)}';
        final requestId = Uuid().v4();
        final completer = Completer<Response>();
        Future<void> process() async {
          try {
            String? targetUrl = sessionUrls[sessionKey];
            if (targetUrl == null) {
              if (model == 'doubao') {
                targetUrl = 'https://www.doubao.com/chat/';
              } else if (model == 'gemini') {
                targetUrl = 'https://gemini.google.com/app';
              } else if (model == 'gpt') {
                targetUrl = 'https://chatgpt.com/';
              } else if (model == 'glm') {
                targetUrl = 'https://chat.z.ai/';
              } else if (model == 'dola') {
                targetUrl = 'https://www.dola.com/';
              } else if (model == 'qwen') {
                targetUrl = 'https://chat.qwen.ai/';
              } else if (model == 'kimi') {
                targetUrl = 'https://www.kimi.com/';
              } else {
                targetUrl = currentExtensionUrls[model] ?? '';
              }
            }
            lastActivityTimes[model] = DateTime.now();
            if (extensionWebSockets[model] == null) {
              if (extensionWebSockets['_manager'] == null) {
                completer.complete(
                  Response(
                    503,
                    body: jsonEncode({
                      "type": "error",
                      "error": {
                        "type": "overloaded_error",
                        "message": "Chrome 插件未连接 ($model)",
                      },
                    }),
                    headers: {'content-type': 'application/json'},
                  ),
                );
                return;
              }
              extensionWebSockets['_manager']!.sink.add(
                jsonEncode({"action": "open_tab", "url": targetUrl}),
              );
              int attempts = 0;
              while (attempts < 60) {
                await Future.delayed(const Duration(milliseconds: 500));
                if (extensionWebSockets[model] != null &&
                    currentExtensionUrls[model] != null) {
                  break;
                }
                attempts++;
              }
              if (extensionWebSockets[model] == null) {
                completer.complete(
                  Response(
                    503,
                    body: jsonEncode({
                      "type": "error",
                      "error": {
                        "type": "overloaded_error",
                        "message": "标签页唤起超时 ($model)",
                      },
                    }),
                    headers: {'content-type': 'application/json'},
                  ),
                );
                return;
              }
              await Future.delayed(const Duration(seconds: 2));
            }
            await cdpMutex.acquire();
            try {
              final reqCompleter = Completer<Response>();
              pendingRequests[requestId] = reqCompleter;
              pendingSessionKeys[model] = sessionKey;
              (modelToPendingRequestIds[model] ??= {}).add(requestId);
              String currentUrl = currentExtensionUrls[model] ?? '';
              if (currentUrl != targetUrl) {
                isNavigating[model] = true;
                extensionWebSockets[model]!.sink.add(
                  jsonEncode({"action": "navigate", "url": targetUrl}),
                );
                int attempts = 0;
                while (attempts < 10) {
                  await Future.delayed(const Duration(milliseconds: 200));
                  if (extensionWebSockets[model] == null) break;
                  attempts++;
                }
                attempts = 0;
                while (attempts < 50) {
                  await Future.delayed(const Duration(milliseconds: 200));
                  if (extensionWebSockets[model] != null &&
                      currentExtensionUrls[model] != null) {
                    break;
                  }
                  attempts++;
                }
                isNavigating[model] = false;
                if (attempts >= 50) {
                  cdpMutex.release();
                  throw Exception("Timeout waiting for navigation");
                }
                await Future.delayed(const Duration(milliseconds: 1500));
              }
              if (extensionWebSockets[model] == null) {
                cdpMutex.release();
                throw Exception("Extension disconnected after navigation");
              }
              if (isStream) {
                pendingSSERequestIds[model] = requestId;
              }
              extensionWebSockets[model]!.sink.add(
                jsonEncode({
                  "action": "prompt",
                  "text": prompt,
                  "sse": isStream,
                  "req_id": requestId,
                }),
              );
              if (isStream) {
                return;
              }
              final innerResponse = await reqCompleter.future.timeout(
                const Duration(seconds: 120),
                onTimeout: () {
                  Logger.warn(
                    'Anthropic compat request timed out for model $model after 120s',
                  );
                  pendingRequests.remove(requestId);
                  modelToPendingRequestIds[model]?.remove(requestId);
                  return Response.internalServerError(
                    body: jsonEncode({
                      "type": "error",
                      "error": {
                        "type": "overloaded_error",
                        "message": "请求超时（120s）",
                      },
                    }),
                    headers: {'content-type': 'application/json'},
                  );
                },
              );
              final bodyStr = await innerResponse.readAsString();
              final bodyJson = jsonDecode(bodyStr) as Map<String, dynamic>;
              final responseText =
                  bodyJson['response']?.toString() ??
                  bodyJson['answer']?.toString() ??
                  '';
              final anthropicResponse = {
                "id": msgId,
                "type": "message",
                "role": "assistant",
                "model": clientModel,
                "content": [
                  {
                    "type": "text",
                    "text": _extractMarkdownContent(responseText),
                  },
                ],
                "stop_reason": "end_turn",
                "stop_sequence": null,
                "usage": {"input_tokens": 0, "output_tokens": 0},
              };
              completer.complete(
                Response.ok(
                  jsonEncode(anthropicResponse),
                  headers: {'content-type': 'application/json'},
                ),
              );
            } catch (e) {
              cdpMutex.release();
              rethrow;
            }
          } catch (e) {
            if (!completer.isCompleted) {
              completer.complete(
                Response(
                  500,
                  body: jsonEncode({
                    "type": "error",
                    "error": {"type": "api_error", "message": e.toString()},
                  }),
                  headers: {'content-type': 'application/json'},
                ),
              );
            }
            if (sseControllers.containsKey(requestId) &&
                !sseControllers[requestId]!.isClosed) {
              sseControllers[requestId]!.close();
              sseControllers.remove(requestId);
            }
            pendingRequests.remove(requestId);
            modelToPendingRequestIds[model]?.remove(requestId);
          } finally {
            await Future.delayed(const Duration(milliseconds: 500));
          }
        }

        if (!isStream) {
          process();
          return completer.future;
        }
        return request.hijack((channel) async {
          final sseController = StreamController<String>();
          sseControllers[requestId] = sseController;
          process();
          final sink = channel.sink;
          sink.add(
            utf8.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: text/event-stream; charset=utf-8\r\n'
              'Cache-Control: no-cache\r\n'
              'Connection: keep-alive\r\n'
              'X-Accel-Buffering: no\r\n'
              'Access-Control-Allow-Origin: *\r\n'
              '\r\n',
            ),
          );
          // 发送 message_start
          final msgStart = jsonEncode({
            "type": "message_start",
            "message": {
              "id": msgId,
              "type": "message",
              "role": "assistant",
              "model": clientModel,
              "content": [],
              "stop_reason": null,
              "usage": {"input_tokens": 0, "output_tokens": 0},
            },
          });
          sink.add(utf8.encode('event: message_start\ndata: $msgStart\n\n'));
          // 发送 content_block_start
          final blockStart = jsonEncode({
            "type": "content_block_start",
            "index": 0,
            "content_block": {"type": "text", "text": ""},
          });
          sink.add(
            utf8.encode('event: content_block_start\ndata: $blockStart\n\n'),
          );
          // 发送 ping
          sink.add(utf8.encode('event: ping\ndata: {"type":"ping"}\n\n'));
          StringBuffer fullText = StringBuffer();
          try {
            await for (final sseEvent in sseController.stream) {
              final raw = sseEvent.trim();
              if (!raw.startsWith('data: ')) continue;
              final jsonStr = raw.substring(6);
              try {
                final eventData = jsonDecode(jsonStr) as Map<String, dynamic>;
                if (eventData.containsKey('delta')) {
                  final deltaText = eventData['delta']?.toString() ?? '';
                  fullText.write(deltaText);
                  final delta = jsonEncode({
                    "type": "content_block_delta",
                    "index": 0,
                    "delta": {"type": "text_delta", "text": deltaText},
                  });
                  sink.add(
                    utf8.encode('event: content_block_delta\ndata: $delta\n\n'),
                  );
                } else if (eventData['done'] == true) {
                  // content_block_stop
                  sink.add(
                    utf8.encode(
                      'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
                    ),
                  );
                  // message_delta
                  final msgDelta = jsonEncode({
                    "type": "message_delta",
                    "delta": {"stop_reason": "end_turn", "stop_sequence": null},
                    "usage": {"output_tokens": fullText.length},
                  });
                  sink.add(
                    utf8.encode('event: message_delta\ndata: $msgDelta\n\n'),
                  );
                  // message_stop
                  sink.add(
                    utf8.encode(
                      'event: message_stop\ndata: {"type":"message_stop"}\n\n',
                    ),
                  );
                } else if (eventData.containsKey('error')) {
                  sink.add(
                    utf8.encode(
                      'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
                    ),
                  );
                  sink.add(
                    utf8.encode(
                      'event: message_stop\ndata: {"type":"message_stop"}\n\n',
                    ),
                  );
                }
              } catch (_) {}
            }
          } catch (_) {}
          await sink.close();
        });
      }

      Future<Response> dispatchAdaptiveRequest(
        Request request, {
        FormatType? forceFormat,
      }) async {
        // NOTE: This is the REAL function called by the router (defined inside main)
        final payload = await request.readAsString();
        Map<String, dynamic> data;
        try {
          data = jsonDecode(payload) as Map<String, dynamic>;
        } catch (_) {
          return Response(
            400,
            body: jsonEncode({"error": "Invalid JSON"}),
            headers: {'content-type': 'application/json'},
          );
        }
        final parsed = parseAdaptivePayload(
          data,
          request.headers,
          forceFormat: forceFormat,
        );
        // Debug: log every request for diagnosis
        try {
          final msgs = data['messages'] is List
              ? (data['messages'] as List)
              : [];
          final lastMsg = msgs.isNotEmpty ? msgs.last : null;
          final logEntry = {
            'time': DateTime.now().toIso8601String(),
            'model': parsed.model,
            'session': parsed.sessionId,
            'max_tokens': data['max_tokens'],
            'msg_count': msgs.length,
            'system_snippet': data['system']?.toString().substring(
              0,
              (data['system']?.toString().length ?? 0).clamp(0, 150),
            ),
            'last_msg_role': lastMsg is Map ? lastMsg['role'] : null,
            'last_msg_snippet': lastMsg is Map
                ? lastMsg['content']?.toString().substring(
                    0,
                    (lastMsg['content']?.toString().length ?? 0).clamp(0, 250),
                  )
                : null,
            'is_title': isTitleGenerationRequest(parsed),
          };
          File('userdata/debug_requests.jsonl').writeAsStringSync(
            '${jsonEncode(logEntry)}\n',
            mode: FileMode.append,
          );
        } catch (_) {}
        if (isTitleGenerationRequest(parsed)) {
          Logger.info(
            'Intercepted title generation request for ${parsed.model}',
          );
          return buildDummyTitleResponse(parsed);
        }
        if (parsed.format == FormatType.openAi) {
          return handleOpenAiLogic(request, data, parsed);
        } else if (parsed.format == FormatType.anthropic) {
          return handleAnthropicLogic(request, data, parsed);
        } else {
          return handleNativeLogic(request, data, parsed);
        }
      }

      app.post('/', (Request request) => dispatchAdaptiveRequest(request));
      app.post('/chat', (Request request) => dispatchAdaptiveRequest(request));
      app.post(
        '/api/chat',
        (Request request) => dispatchAdaptiveRequest(request),
      );
      app.post(
        '/v1/chat/completions',
        (Request request) =>
            dispatchAdaptiveRequest(request, forceFormat: FormatType.openAi),
      );
      app.post(
        '/anthropic/v1/messages',
        (Request request) =>
            dispatchAdaptiveRequest(request, forceFormat: FormatType.anthropic),
      );
      app.post(
        '/v1/messages',
        (Request request) =>
            dispatchAdaptiveRequest(request, forceFormat: FormatType.anthropic),
      );
      app.get('/v1/models', (Request request) {
        final data = kSupportedModels.entries
            .map(
              (entry) => {
                'id': entry.key,
                'object': 'model',
                'created': kModelCreatedTs,
                'owned_by': 'web-ai-proxy',
              },
            )
            .toList();
        return Response.ok(
          jsonEncode({'object': 'list', 'data': data}),
          headers: {'content-type': 'application/json'},
        );
      });
      app.get('/anthropic/v1/models', (Request request) {
        final modelIds = kSupportedModels.keys.toList();
        final data = kSupportedModels.entries
            .map(
              (entry) => {
                'type': 'model',
                'id': entry.key,
                'display_name':
                    '${entry.value['display_name']} (via Web AI Proxy)',
                'created_at': kModelCreatedAt,
              },
            )
            .toList();
        return Response.ok(
          jsonEncode({
            'data': data,
            'has_more': false,
            'first_id': modelIds.isNotEmpty ? modelIds.first : null,
            'last_id': modelIds.isNotEmpty ? modelIds.last : null,
          }),
          headers: {'content-type': 'application/json'},
        );
      });
      app.get('/anthropic/v1/models/<modelId>', (
        Request request,
        String modelId,
      ) {
        final internalId = kSupportedModels.containsKey(modelId)
            ? modelId
            : (kSupportedModels.containsKey(mapModelName(modelId))
                  ? mapModelName(modelId)
                  : null);
        if (internalId == null) {
          return Response(
            404,
            body: jsonEncode({
              'type': 'error',
              'error': {
                'type': 'not_found_error',
                'message': "Model '$modelId' not found",
              },
            }),
            headers: {'content-type': 'application/json'},
          );
        }
        final info = kSupportedModels[internalId]!;
        return Response.ok(
          jsonEncode({
            'type': 'model',
            'id': internalId,
            'display_name': '${info['display_name']} (via Web AI Proxy)',
            'created_at': kModelCreatedAt,
          }),
          headers: {'content-type': 'application/json'},
        );
      });
      final handler = const Pipeline()
          .addMiddleware(customLogRequests())
          .addMiddleware(apiAuthMiddleware(apiKey))
          .addHandler(app.call);
      final server = await io.serve(handler, InternetAddress(host), port);
      Logger.info('HTTP server is starting...');
      Logger.info('Started server process [$pid]');
      // Close idle model tabs after 5 minutes of inactivity
      Timer.periodic(Duration(minutes: 1), (_) {
        final now = DateTime.now();
        for (final model in extensionWebSockets.keys.toList()) {
          if (model == '_manager') continue;
          if (pendingRequests.containsKey(model)) continue;
          final lastActivity = lastActivityTimes[model];
          if (lastActivity != null &&
              now.difference(lastActivity) > Duration(minutes: 5)) {
            Logger.info('Closing idle tab for model: $model');
            // Tell the _manager to close the tab, not navigate to about:blank
            if (extensionWebSockets['_manager'] != null) {
              extensionWebSockets['_manager']!.sink.add(
                jsonEncode({"action": "close_tab", "model": model}),
              );
            } else {
              // Fallback: just disconnect the content script's WS
              extensionWebSockets[model]?.sink.close();
            }
            lastActivityTimes.remove(model);
          }
        }
      });
      if (host.contains(":")) {
        Logger.info(
          'HTTP server listening on http://[$host]:$port (Ctrl+C to quit)',
        );
        Logger.info('WebSocket server listening on ws://[$host]:$port/ws');
      } else {
        Logger.info('Serving at http://$host:$port (Ctrl+C to quit)');
        Logger.info('WebSocket server listening on ws://$host:$port/ws');
      }
    },
    (error, stackTrace) {
      Logger.error('Unhandled Exception: $error\nStack Trace:\n$stackTrace');
    },
  );
}
