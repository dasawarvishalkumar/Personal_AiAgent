import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api_client.dart';
import '../../core/device_actions.dart';
import '../../core/voice.dart';

class ChatMessage {
  ChatMessage({
    required this.role,
    this.text = '',
    this.actions = const [],
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();
  final String role;
  final DateTime createdAt;
  String text;
  List<AgentAction> actions;
}

class ChatState {
  const ChatState({
    this.conversationId,
    this.messages = const [],
    this.streaming = false,
    this.error,
    this.voiceTurn = false,
    this.status,
    this.pendingConfirm,
  });
  final String? conversationId;
  final List<ChatMessage> messages;
  final bool streaming;
  final String? error;

  /// True when this turn was triggered by voice — reply is auto-spoken.
  final bool voiceTurn;

  /// What the agent is doing right now ("Checking contacts…").
  final String? status;

  /// A tier>=2 action waiting for the user's explicit OK.
  final AgentAction? pendingConfirm;

  ChatState copyWith({
    String? conversationId,
    List<ChatMessage>? messages,
    bool? streaming,
    String? error,
    bool clearError = false,
    bool? voiceTurn,
    String? status,
    bool clearStatus = false,
    AgentAction? pendingConfirm,
    bool clearPending = false,
  }) =>
      ChatState(
        conversationId: conversationId ?? this.conversationId,
        messages: messages ?? this.messages,
        streaming: streaming ?? this.streaming,
        error: clearError ? null : (error ?? this.error),
        voiceTurn: voiceTurn ?? this.voiceTurn,
        status: clearStatus ? null : (status ?? this.status),
        pendingConfirm:
            clearPending ? null : (pendingConfirm ?? this.pendingConfirm),
      );
}

/// Present-tense label shown while the agent runs a tool.
const _stepLabels = <String, String>{
  'find_contact': 'Checking contacts…',
  'read_calendar': 'Reading your calendar…',
  'read_notifications': 'Reading notifications…',
  'battery_status': 'Checking battery…',
  'get_current_time': 'Checking the time…',
  'create_task': 'Adding to your tasks…',
  'list_tasks': 'Looking at your tasks…',
  'complete_task': 'Updating your tasks…',
  'save_memory': 'Noting that down…',
  'set_alarm': 'Setting an alarm…',
  'set_timer': 'Starting a timer…',
  'create_reminder': 'Setting a reminder…',
  'create_calendar_event': 'Preparing the event…',
  'call_phone': 'Calling…',
  'screen_read': 'Looking at the screen…',
  'screen_tap': 'Tapping…',
  'screen_type': 'Typing…',
  'screen_scroll': 'Scrolling…',
  'screen_key': 'Pressing a key…',
  'wait': 'Waiting for the app…',
  'navigate': 'Starting navigation…',
  'dial_call': 'Getting the dialer ready…',
  'compose_email': 'Drafting the email…',
  'send_sms': 'Drafting the message…',
  'open_whatsapp_chat': 'Opening WhatsApp…',
  'web_search': 'Searching…',
  'youtube_search': 'Searching YouTube…',
  'open_app': 'Opening the app…',
  'open_url': 'Opening the link…',
  'flashlight': 'Toggling the flashlight…',
  'set_volume': 'Adjusting the volume…',
};

class ChatController extends Notifier<ChatState> {
  @override
  ChatState build() {
    // Stop pill / notification action → cancel the run.
    DeviceActions.onAgentStop = stop;
    return const ChatState();
  }

  bool _agentRunning = false;

  Future<void> _agentStart() async {
    if (_agentRunning) return;
    _agentRunning = true;
    await DeviceActions.agentRun(true);
  }

  Future<void> _agentEnd() async {
    if (!_agentRunning) return;
    _agentRunning = false;
    await DeviceActions.agentStatus(null);
    await DeviceActions.agentRun(false);
  }

  final _api = ApiClient();
  CancelToken? _cancel;
  String? _lastText;
  String? notice; // transient UI notice (memory events)

  /// Re-publish state after in-place message/action mutations.
  void _refresh({bool? streaming}) => state = state.copyWith(
        messages: List.of(state.messages),
        streaming: streaming,
      );

  Future<void> send(String text, {bool voice = false}) async {
    if (text.trim().isEmpty || state.streaming) return;
    _lastText = text;
    notice = null;
    // Speak while streaming for voice turns (or if the user enabled auto-speak).
    final speak = voice || await VoiceService.autoSpeak();
    var spoken = false;
    try {
      final cid = state.conversationId ?? await _api.createConversation();
      final user = ChatMessage(role: 'user', text: text);
      final assistant = ChatMessage(role: 'assistant');
      state = state.copyWith(
        conversationId: cid,
        messages: [...state.messages, user, assistant],
        streaming: true,
        voiceTurn: voice,
        clearError: true,
        clearStatus: true,
        clearPending: true,
      );
      if (speak) {
        await VoiceService.beginReply(
          notifyWhenDone: voice && await VoiceService.conversationMode(),
        );
        spoken = true;
      }

      _cancel = CancelToken();
      final actions = <AgentAction>[];
      await for (final ev
          in _api.sendMessage(cid, text, token: _cancel, voice: voice)) {
        final data = ev.data;
        switch (ev.event) {
          case 'message.delta':
            final d = (jsonDecode(data)['delta'] as String?) ?? '';
            assistant.text += d;
            if (spoken) VoiceService.feed(d);
            break;
          case 'action.proposed':
            final a =
                AgentAction.fromJson(jsonDecode(data) as Map<String, dynamic>);
            actions.add(a);
            assistant.actions = List.of(actions);
            // First device action of the task: hold a foreground service so the
            // run survives while another app is in front, and arm the kill switch.
            if (a.awaitResult) await _agentStart();
            _onAction(a);
            break;
          case 'agent.step':
            final m = jsonDecode(data) as Map<String, dynamic>;
            if (m['state'] == 'running') {
              final label = _stepLabels[m['tool']] ?? 'Working on it…';
              state = state.copyWith(status: label);
              if (_agentRunning) DeviceActions.agentStatus(label);
            }
            break;
          case 'memory.proposed':
            notice = 'Memory proposed — review it in the Memory tab';
            break;
          case 'memory.rejected':
            notice = 'Not stored — looked sensitive';
            break;
          case 'memory.deleted':
            final n = jsonDecode(data)['count'];
            notice = n == 0
                ? 'No matching memory found'
                : 'Forgot $n memor${n == 1 ? "y" : "ies"}';
            break;
          case 'error':
            assistant.text += '\n[error: ${jsonDecode(data)['error']}]';
            break;
        }
        assistant.actions = List.of(actions);
        _refresh(streaming: true);
      }
      if (spoken) {
        VoiceService.followUpWindow = VoiceService.isOfferOnly(assistant.text)
            ? const Duration(seconds: 5) // "Anything else?" — no answer → close
            : const Duration(seconds: 8); // a question the task is waiting on
        VoiceService.endReply(
          expectAnswer: voice && VoiceService.asksQuestion(assistant.text),
        );
      }
      await _agentEnd();
      state = state.copyWith(
        messages: List.of(state.messages),
        streaming: false,
        clearStatus: true,
        clearPending: true,
      );
    } on DioException catch (e) {
      await _agentEnd();
      if (spoken) VoiceService.stopSpeaking();
      state = state.copyWith(
        streaming: false,
        clearStatus: true,
        clearPending: true,
        error: CancelToken.isCancel(e)
            ? null
            : e.error is UnauthorizedException
                ? '${e.error}'
                : 'network error: ${e.message}',
        clearError: CancelToken.isCancel(e),
      );
    } catch (e) {
      await _agentEnd();
      if (spoken) VoiceService.stopSpeaking();
      state = state.copyWith(
        streaming: false,
        clearStatus: true,
        clearPending: true,
        error: '$e',
      );
    }
  }

  // ---------------------------------------------------------------- actions

  /// Decide what to do with an action the agent just proposed.
  void _onAction(AgentAction a) {
    if (a.requiresConfirmation) {
      if (a.awaitResult) {
        // The agent is paused until the user says yes/no — raise the dialog.
        state = state.copyWith(pendingConfirm: a);
      }
      return; // legacy mode: the card's Review button handles it
    }
    if (!a.isExpired) runAction(a);
  }

  /// Execute on the phone and, if the agent is waiting, report the outcome.
  Future<ActionOutcome> runAction(AgentAction a) async {
    final out = await DeviceActions.perform(a);
    a.result = out.text;
    if (state.pendingConfirm?.actionId == a.actionId) {
      state = state.copyWith(clearPending: true);
    }
    if (a.awaitResult) {
      await _api.reportActionResult(a.actionId, out.ok, out.text);
    }
    _refresh();
    return out;
  }

  /// The user said no: tell the agent so it can adapt.
  Future<void> denyAction(AgentAction a) async {
    a.result = 'cancelled';
    state = state.copyWith(clearPending: true);
    if (a.awaitResult) {
      await _api.reportActionResult(a.actionId, false, 'denied by user');
    }
    _refresh();
  }

  Future<void> retry() async {
    final t = _lastText;
    if (t == null) return;
    await send(t);
  }

  /// Stop generating and stop talking.
  void stop() {
    _cancel?.cancel();
    VoiceService.stopSpeaking();
  }
}

final chatProvider = NotifierProvider<ChatController, ChatState>(
  ChatController.new,
);
