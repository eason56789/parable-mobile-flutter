// The live activity (native: android/.../notify/LiveActivity.kt): one ongoing
// notification Android 16 promotes to a Live Update — the status bar chip, the
// top of the shade, the lock screen — and HyperOS, ColorOS and MagicOS draw in
// their islands.
//
// What it says now comes from the Parable sessions themselves, not from a pet:
// running while any session runs, waiting while an approval or a question
// waits on the person, and done / failed for the last turn that finished while
// the app was away. Phone control is added natively and outranks this.
//
// | session | live activity |
// |---|---|
// | any running | running: 「正在思考」 / 「正在干活」 / subagents / compacting |
// | an approval waits | waiting: 「待确认」 |
// | a question waits | waiting: 「待回答」 |
// | last turn finished, app away | done: 「完成」 |
// | last turn failed, app away | failed: 「出错」 |
// | nothing | nothing |

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../state/chat_state.dart';
import '../state/hosts_state.dart';
import '../state/notify_state.dart' show appForegroundProvider, notifyPrefsProvider, viewedChatProvider;
import '../state/sessions_state.dart';
import 'chat_alerts.dart' show alertTitle;

enum LiveKind { running, waiting, done, failed }

/// Identifies the conversation a tap on the live activity opens.
@immutable
class LiveTarget {
  const LiveTarget(this.host, this.sessionId);

  final HostRef host;
  final String sessionId;

  Map<String, Object?> toMap() => {'host': host.encode(), 'sessionId': sessionId};

  @override
  bool operator ==(Object other) => other is LiveTarget && other.host == host && other.sessionId == sessionId;

  @override
  int get hashCode => Object.hash(host, sessionId);

  @override
  String toString() => 'LiveTarget(${host.kind.name}:${host.id}|$sessionId)';
}

/// What a conversation is doing, as far as the live activity cares.
enum LivePhase { thinking, working, juggling, sweeping }

/// A conversation the Host reports running.
@immutable
class LiveRun {
  const LiveRun(this.target, {this.since, this.title});

  final LiveTarget target;

  /// When the turn started; null when unknown.
  final DateTime? since;

  /// Its title, unmasked.
  final String? title;
}

/// A request waiting on the person: an approval or a question.
@immutable
class LivePending {
  const LivePending(this.target, this.eventId, {this.question = false});

  final LiveTarget target;
  final String eventId;
  final bool question;
}

/// What the live activity says. Equal values are not pushed again.
@immutable
class LiveActivity {
  const LiveActivity({
    required this.kind,
    required this.title,
    required this.text,
    required this.chip,
    required this.publicText,
    this.phase = LivePhase.thinking,
    this.since,
    this.target,
    this.eventId,
  });

  final LiveKind kind;

  /// The conversation's title, masked.
  final String title;
  final String text;

  /// A word or two for the chip and the island.
  final String chip;

  /// The lock screen's line when it hides sensitive content.
  final String publicText;

  /// What the conversation is doing while [kind] is running. Kept under the
  /// native `mood` key so older builds read it the same way; it no longer
  /// names a picture.
  final LivePhase phase;

  /// When the run started: the chip counts up from it.
  final DateTime? since;

  /// The conversation a tap opens.
  final LiveTarget? target;

  /// The request it waits on.
  final String? eventId;

  Map<String, Object?> toMap() => {
    'kind': kind.name,
    'title': title,
    'text': text,
    'chip': chip,
    'publicText': publicText,
    'mood': phase.name,
    'sinceMs': ?since?.millisecondsSinceEpoch,
    if (target case final target?) ...target.toMap(),
    'eventId': ?eventId,
  };

  @override
  bool operator ==(Object other) =>
      other is LiveActivity &&
      other.kind == kind &&
      other.title == title &&
      other.text == text &&
      other.chip == chip &&
      other.publicText == publicText &&
      other.phase == phase &&
      other.since == since &&
      other.target == target &&
      other.eventId == eventId;

  @override
  int get hashCode => Object.hash(kind, title, text, chip, publicText, phase, since, target, eventId);

  @override
  String toString() => 'LiveActivity(${kind.name} "$title" · $text)';
}

/// What the live activity shows for what [runs] do and what [pending] waits on;
/// null: nothing.
///
/// [titles] holds the titles of conversations seen running (unmasked), so a
/// finished one keeps its name for its moment. [showDone] / [showFailed]
/// follow the 「一轮完成」 / 「出错或被停下」 notification switches, and both
/// show only while the app is away ([foreground] false). [lastEnded] is the
/// last turn that finished; without it there is nothing to say once nothing runs.
LiveActivity? liveActivityOf({
  required List<LiveRun> runs,
  required List<LivePending> pending,
  Map<LiveTarget, String> titles = const {},
  bool showDone = true,
  bool showFailed = true,
  bool foreground = true,
  ({LiveTarget target, bool failed})? lastEnded,
}) {
  final l10n = appL10n;
  final roots = {for (final r in runs) r.target};
  final running = roots.isNotEmpty;

  DateTime? started(LiveTarget t) {
    DateTime? first;
    for (final r in runs) {
      final since = r.since;
      if (r.target != t || since == null) continue;
      if (first == null || since.isBefore(first)) first = since;
    }
    return first;
  }

  // The conversation it names: a running one first, else the last finish, else
  // whatever waits on the person.
  final LiveTarget? target = running ? roots.first : (lastEnded?.target ?? (pending.isEmpty ? null : pending.first.target));
  if (target == null) return null;

  // Its own title while it runs, else the one it last had.
  var title = titles[target];
  for (final r in runs) {
    final t = r.title;
    if (r.target == target && t != null && t.trim().isNotEmpty) {
      title = t;
      break;
    }
  }

  // More conversations than the one it names: 「· 3 个对话在跑」.
  String counted(String line) => roots.length > 1 ? '$line · ${l10n.liveRunsCount(roots.length)}' : line;

  LiveActivity make(
    LiveKind kind,
    String text,
    String chip,
    String publicText, {
    LivePhase phase = LivePhase.thinking,
    String? eventId,
  }) => LiveActivity(
    kind: kind,
    title: alertTitle(title),
    text: text,
    chip: chip,
    publicText: publicText,
    phase: phase,
    since: kind == LiveKind.running || kind == LiveKind.waiting ? started(target) : null,
    target: target,
    eventId: eventId,
  );

  LiveActivity? runningAs(LivePhase phase) {
    if (!running) return null;
    final (text, chip) = switch (phase) {
      LivePhase.working => (l10n.liveWorking, l10n.liveChipWorking),
      LivePhase.juggling => (l10n.liveJuggling, l10n.liveChipJuggling),
      LivePhase.sweeping => (l10n.liveSweeping, l10n.liveChipSweeping),
      LivePhase.thinking => (l10n.liveThinking, l10n.liveChipThinking),
    };
    return make(LiveKind.running, counted(text), chip, l10n.livePublicRunning, phase: phase);
  }

  // An approval outranks a question, and one on the conversation it names
  // outranks one elsewhere.
  LivePending? pick({required bool question}) =>
      pending.where((p) => p.target == target && p.question == question).firstOrNull ??
      pending.where((p) => p.question == question).firstOrNull;

  final request = pick(question: false) ?? pick(question: true);
  if (request != null) {
    return make(
      LiveKind.waiting,
      counted(request.question ? l10n.commonWaitingAnswer : l10n.commonWaitingApproval),
      request.question ? l10n.liveChipQuestion : l10n.liveChipApproval,
      l10n.livePublicWaiting,
      eventId: request.eventId,
    );
  }

  if (running) return runningAs(LivePhase.thinking);

  final ended = lastEnded;
  if (ended != null && !foreground) {
    if (ended.failed && showFailed) {
      return make(LiveKind.failed, l10n.statePetFailed, l10n.liveChipFailed, l10n.livePublicFailed);
    }
    if (!ended.failed && showDone) {
      return make(LiveKind.done, l10n.statePetDone, l10n.liveChipDone, l10n.livePublicDone);
    }
  }
  return null;
}

/// What this app's sessions say: which run, what waits on the person, and what
/// the last turn ended with. Read from the signals the app already holds.
@immutable
class LiveSignals {
  const LiveSignals({required this.host, required this.sessions, required this.chat, required this.chatId});

  final HostRef host;

  /// The open conversation's id; null when none is open.
  final String? chatId;

  /// `session/list` rows of [host].
  final List<SessionSummary> sessions;

  /// The open conversation's state (empty when none is open).
  final ChatState chat;

  /// The conversations running: the Host's rows that say so, plus the open
  /// chat when it runs before the list caught up.
  List<LiveRun> get runs {
    final runs = <LiveRun>[
      for (final s in sessions)
        if (s.running && !s.isSubagent) LiveRun(LiveTarget(host, s.sessionId), since: s.updatedAt, title: s.title),
    ];
    final id = chatId;
    if (chat.running && id != null && !runs.any((r) => r.target.sessionId == id)) {
      runs.add(LiveRun(LiveTarget(host, id), since: chatStartedAt, title: chat.title));
    }
    return runs;
  }

  /// Approvals and questions the open chat waits on. Each chat screen posts
  /// its own requests as notifications, so this is the one on screen.
  List<LivePending> get pending {
    final id = chatId;
    if (id == null) return const [];
    final target = LiveTarget(host, id);
    return [
      for (final a in chat.approvals)
        if (!chat.autoAnswered.contains(a.eventId)) LivePending(target, a.eventId),
      for (final q in chat.questions) LivePending(target, q.eventId, question: true),
    ];
  }

  /// _last turn that finished; the open chat's once it has a title and no run
  /// is going.
  ({LiveTarget target, bool failed})? get lastEnded {
    final id = chatId;
    if (id == null || chat.running || chat.title == null) return null;
    final error = chat.error;
    final failed = chat.streamLost || (error != null && error.trim().isNotEmpty);
    if (!failed && chat.items.isEmpty) return null;
    return (target: LiveTarget(host, id), failed: failed);
  }

  /// When the open chat's turn started: the latest time among its items; null
  /// when it holds none.
  DateTime? get chatStartedAt {
    for (final item in chat.items.reversed) {
      final time = switch (item) {
        UserChatItem(:final time) => time,
        AssistantChatItem(:final time) => time,
        _ => null,
      };
      if (time != null) return time;
    }
    return null;
  }
}

/// Remembers titles from [runs] and then the open [chat] (whose id is
/// [chatId]), newest last, keeping at most [max].
void learnLiveTitles(
  Map<LiveTarget, String> titles,
  List<LiveRun> runs, {
  ChatState? chat,
  HostRef? host,
  String? chatId,
  int max = 32,
}) {
  for (final r in runs) {
    final title = r.title;
    if (title == null || title.trim().isEmpty) continue;
    titles.remove(r.target);
    titles[r.target] = title;
  }
  final id = chatId;
  final chatTitle = chat?.title;
  if (host != null && id != null && chatTitle != null && chatTitle.trim().isNotEmpty) {
    final key = LiveTarget(host, id);
    titles.remove(key);
    titles[key] = chatTitle;
  }
  while (titles.length > max) {
    titles.remove(titles.keys.first);
  }
}

/// What the app tells the live activity right now; null: nothing to show.
///
/// The conversation on screen is watched live (its approvals, questions and
/// the last finish); the others come from `session/list`. The 「一轮完成」 /
/// 「出错或被停下」 switches gate the done / failed cards, as they do the
/// notifications.
final liveActivityProvider = Provider<LiveActivity?>((ref) {
  final host = ref.watch(activeHostProvider);
  final sessions = ref.watch(sessionsProvider).value ?? const <SessionSummary>[];
  final onScreen = ref.watch(viewedChatProvider);
  final chat = onScreen == null ? const ChatState() : ref.watch(chatProvider(onScreen.sessionId));
  final foreground = ref.watch(appForegroundProvider);
  final prefs = ref.watch(notifyPrefsProvider);

  final signals = LiveSignals(
    host: host,
    sessions: sessions.where((s) => !s.isSubagent).toList(),
    chat: chat,
    chatId: onScreen?.sessionId,
  );
  return liveActivityOf(
    runs: signals.runs,
    pending: signals.pending,
    showDone: prefs.done,
    showFailed: prefs.failed,
    foreground: foreground,
    lastEnded: signals.lastEnded,
  );
});
