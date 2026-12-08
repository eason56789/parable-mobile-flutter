// Speaking other voices: the phone's own text-to-speech, or an external speech
// API whose audio the app fetches sentence by sentence and plays in order.
// Both play through the native side (channel `dsh/voice_speech`); the app
// keeps no audio once a sentence has played.
//
// 朗读 and 语音通话 use this whenever their voice isn't DeepSeek's (that one
// streams PCM: speech_out.dart).

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../state/android_features.dart';
import 'deepseek_speech.dart';
import 'speech_out.dart' show SpeechChunker;
import 'voice_settings.dart';

/// The largest recording kept for cloning: MiMo takes at most 10 MB of base64.
const voiceCloneMaxBytes = 7 * 1024 * 1024;

enum VoiceEventType {
  start,
  range,
  done,
  stopped,
  error,

  /// The external voice failed for this sentence; the phone's own reads it.
  fallback,
}

class VoiceEvent {
  const VoiceEvent(this.type, this.id, {this.start, this.end, this.loudness});

  final VoiceEventType type;
  final String id;

  /// For [VoiceEventType.range]: the characters being spoken now.
  final int? start;
  final int? end;

  /// For [VoiceEventType.start] of fetched WAV audio: how loud the voice is
  /// every 40 ms (voiceLoudness).
  final List<double>? loudness;
}

/// The native side, as it is.
class VoiceSpeech {
  VoiceSpeech([MethodChannel? channel]) : _channel = channel ?? const MethodChannel('dsh/voice_speech') {
    _channel.setMethodCallHandler(_heard);
  }

  final MethodChannel _channel;
  final _events = StreamController<VoiceEvent>.broadcast();

  Stream<VoiceEvent> get events => _events.stream;

  Future<void> _heard(MethodCall call) async {
    if (call.method != 'event') return;
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    final id = args['id'];
    final type = VoiceEventType.values.asNameMap()[args['type']];
    if (id is! String || type == null) return;
    if (!_events.isClosed) {
      _events.add(
        VoiceEvent(type, id, start: (args['start'] as num?)?.toInt(), end: (args['end'] as num?)?.toInt()),
      );
    }
  }

  /// Whether the phone's engine can speak [language] at all.
  Future<bool> ready({String language = 'zh-CN'}) async {
    try {
      return await _channel.invokeMethod<bool>('ready', {'language': language}) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Speaks [text] under [id] once the ones before it have been taken.
  Future<bool> speak(String id, String text, {bool flush = false, bool ohosCall = false}) async {
    try {
      final args = <String, Object?>{'id': id, 'text': text};
      if (flush) args['flush'] = true;
      if (ohosCall) args['usage'] = 'communication';
      return await _channel.invokeMethod<bool>('speak', args) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Plays the audio file at [path] under [id].
  Future<bool> play(String id, String path) async {
    try {
      return await _channel.invokeMethod<bool>('play', {'id': id, 'path': path}) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } on PlatformException {
      // Silence asked for; nothing to say back.
    } on MissingPluginException {
      // No engine here.
    }
  }
}

@immutable
class VoiceAudio {
  const VoiceAudio(this.bytes, this.ext);

  final Uint8List bytes;

  /// wav, mp3, ogg, flac, m4a, or bin when unknown (the player may still manage).
  final String ext;
}

/// The format [bytes] are in, by their first bytes.
String voiceAudioKind(Uint8List bytes) {
  bool at(int i, List<int> magic) =>
      bytes.length >= i + magic.length && Iterable<int>.generate(magic.length).every((k) => bytes[i + k] == magic[k]);
  if (at(0, ascii.encode('RIFF')) && at(8, ascii.encode('WAVE'))) return 'wav';
  if (at(0, ascii.encode('ID3')) || (bytes.length > 1 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0)) return 'mp3';
  if (at(0, ascii.encode('OggS'))) return 'ogg';
  if (at(0, ascii.encode('fLaC'))) return 'flac';
  if (at(4, ascii.encode('ftyp'))) return 'm4a';
  return 'bin';
}

/// One sentence of [text] from the settings' external source.
Future<VoiceAudio> fetchVoice(
  VoiceSettings settings,
  String text,
  http.Client client, {
  Duration timeout = const Duration(seconds: 20),
  DeepSeekSpeechResolver? deepseek,
}) async {
  if (settings.source == VoiceSource.deepseek) return _deepseek(settings, text, deepseek, timeout);
  if (settings.cloning) {
    final voice = await voiceClone(settings.cloneSample);
    settings = settings.copyWith(presetVoices: {...settings.presetVoices, settings.preset: voice});
  }
  settings = settings.resolved();
  final http.Response response;
  try {
    response = await switch (settings.source) {
      VoiceSource.openai => client.post(
        Uri.parse('${settings.openaiBase.trim().replaceAll(RegExp(r'/+$'), '')}/audio/speech'),
        headers: {
          'content-type': 'application/json',
          if (settings.openaiKey.trim().isNotEmpty) 'authorization': 'Bearer ${settings.openaiKey.trim()}',
        },
        body: jsonEncode({
          'model': settings.openaiModel.trim(),
          'input': text,
          'voice': settings.openaiVoice.trim(),
          // Raw loudness for the visuals; servers that can't still answer in their own format.
          'response_format': 'wav',
          if (settings.openaiInstructions.trim().isNotEmpty) 'instructions': settings.openaiInstructions.trim(),
        }),
      ),
      VoiceSource.custom => _custom(settings, text, client),
      VoiceSource.deepseek || VoiceSource.system || VoiceSource.preset => throw const VoiceError('system voice is not fetched'),
    }.timeout(timeout);
  } on TimeoutException {
    throw const VoiceError('timeout');
  } on VoiceError {
    rethrow;
  } on Object catch (error) {
    throw VoiceError(error.toString().split('\n').first);
  }
  if (response.statusCode != 200) {
    final note = utf8.decode(response.bodyBytes.take(160).toList(), allowMalformed: true).replaceAll('\n', ' ').trim();
    throw VoiceError('HTTP ${response.statusCode}${note.isEmpty ? '' : ' $note'}');
  }
  var bytes = response.bodyBytes;
  final field = settings.source == VoiceSource.custom ? settings.customField.trim() : '';
  if (field.isNotEmpty) bytes = await _fromJson(bytes, field, client, timeout);
  final kind = voiceAudioKind(bytes);
  // A JSON or HTML error page that came back as 200.
  if (kind == 'bin' && bytes.isNotEmpty && (bytes.first == 0x7B || bytes.first == 0x3C)) {
    throw const VoiceError('not audio');
  }
  if (bytes.isEmpty) throw const VoiceError('empty reply');
  return VoiceAudio(bytes, kind);
}

/// One sentence from DeepSeek, as a WAV (the visual reads its loudness).
Future<VoiceAudio> _deepseek(
  VoiceSettings settings,
  String text,
  DeepSeekSpeechResolver? resolve,
  Duration timeout,
) async {
  final speech = resolve == null ? null : await resolve();
  if (speech == null) throw const VoiceError('no-deepseek');
  try {
    final pcm = BytesBuilder(copy: false);
    await for (final chunk in speech.synthesize(text, voice: settings.deepseekVoice).timeout(timeout)) {
      pcm.add(chunk);
    }
    if (pcm.isEmpty) throw const VoiceError('empty reply');
    return VoiceAudio(deepSeekWav(pcm.takeBytes()), 'wav');
  } on DeepSeekSpeechError catch (error) {
    throw VoiceError('deepseek ${error.failure.name}${error.detail.isEmpty ? '' : ' ${error.detail}'}');
  } on TimeoutException {
    throw const VoiceError('timeout');
  } finally {
    speech.close();
  }
}

Future<http.Response> _custom(VoiceSettings settings, String text, http.Client client) {
  final url = Uri.parse(settings.customUrl.trim().replaceAll('{text}', Uri.encodeQueryComponent(text)));
  final headers = <String, String>{};
  for (final line in const LineSplitter().convert(settings.customHeaders)) {
    final colon = line.indexOf(':');
    if (colon <= 0) continue;
    headers[line.substring(0, colon).trim()] = line.substring(colon + 1).trim();
  }
  if (!settings.customPost) return client.get(url, headers: headers);
  // Inside the template's quotes: the text escaped as a JSON string's content.
  final escaped = jsonEncode(text);
  final body = settings.customBody.replaceAll('{text}', escaped.substring(1, escaped.length - 1));
  headers.putIfAbsent('content-type', () => 'application/json');
  return client.post(url, headers: headers, body: body);
}

/// The audio at [path] in a JSON reply: base64 (a data: URL too) or a link.
Future<Uint8List> _fromJson(Uint8List body, String path, http.Client client, Duration timeout) async {
  Object? node;
  try {
    node = jsonDecode(utf8.decode(body));
  } on FormatException {
    throw const VoiceError('reply is not JSON');
  }
  for (final step in path.split('.')) {
    final index = int.tryParse(step);
    if (node is Map && node.containsKey(step)) {
      node = node[step];
    } else if (node is List && index != null && index >= 0 && index < node.length) {
      node = node[index];
    } else {
      throw VoiceError('no field $path');
    }
  }
  if (node is! String || node.isEmpty) throw VoiceError('no field $path');
  if (node.startsWith('http://') || node.startsWith('https://')) {
    try {
      final audio = await client.get(Uri.parse(node)).timeout(timeout);
      if (audio.statusCode != 200) throw VoiceError('HTTP ${audio.statusCode} for the audio link');
      return audio.bodyBytes;
    } on TimeoutException {
      throw const VoiceError('timeout');
    }
  }
  final data = node.contains(',') && node.startsWith('data:') ? node.substring(node.indexOf(',') + 1) : node;
  try {
    return base64.decode(base64.normalize(data.replaceAll(RegExp(r'\s'), '')));
  } on FormatException {
    throw VoiceError('field $path is neither base64 nor a link');
  }
}

// ── Cloning ────────────────────────────────────────────────────────────────

String? _cloneKey;
String? _cloneUri;

/// The recording at [path] as the `data:` URI a cloning request carries. Kept
/// in memory while the file is unchanged: every sentence sends it.
Future<String> voiceClone(String path) async {
  final file = File(path);
  final FileStat stat;
  try {
    stat = await file.stat();
  } on FileSystemException {
    throw const VoiceError('recording missing');
  }
  if (stat.type != FileSystemEntityType.file) throw const VoiceError('recording missing');
  final key = '$path:${stat.size}:${stat.modified.millisecondsSinceEpoch}';
  if (key == _cloneKey && _cloneUri != null) return _cloneUri!;
  final bytes = await file.readAsBytes();
  final mime = switch (voiceAudioKind(bytes)) {
    'wav' => 'audio/wav',
    'mp3' => 'audio/mpeg',
    _ => throw const VoiceError('recording is not mp3 or wav'),
  };
  _cloneKey = key;
  return _cloneUri = 'data:$mime;base64,${base64.encode(bytes)}';
}

// ── Loudness ───────────────────────────────────────────────────────────────

/// How loud the audio is every [frameMs] while a WAV plays (0–1), from its
/// loudness against its own loudest moment; null for anything that isn't
/// 16-bit PCM WAV.
List<double>? voiceLoudness(Uint8List wav, {int frameMs = 40}) {
  if (voiceAudioKind(wav) != 'wav') return null;
  final data = ByteData.sublistView(wav);
  int? channels;
  int? rate;
  int? bits;
  var offset = 12;
  int? start;
  int? length;
  while (offset + 8 <= wav.length) {
    final id = ascii.decode(wav.sublist(offset, offset + 4), allowInvalid: true);
    var size = data.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (id == 'fmt ' && body + 16 <= wav.length) {
      if (data.getUint16(body, Endian.little) != 1) return null; // Not PCM.
      channels = data.getUint16(body + 2, Endian.little);
      rate = data.getUint32(body + 4, Endian.little);
      bits = data.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      start = body;
      // Streaming servers write a placeholder size: take what is there.
      length = min(size, wav.length - body);
      break;
    }
    offset = body + size + (size.isOdd ? 1 : 0);
  }
  final from = start;
  final count = length;
  if (from == null || count == null || channels == null || rate == null || bits != 16 || channels <= 0 || rate <= 0) {
    return null;
  }
  final frameBytes = channels * 2;
  final framesPerStep = max(1, rate * frameMs ~/ 1000);
  final values = <double>[];
  var peak = 0.0;
  for (var i = 0; i + frameBytes <= count; i += frameBytes * framesPerStep) {
    var sum = 0.0;
    final end = min(count, i + frameBytes * framesPerStep);
    for (var j = i; j + 1 < end; j += 2) {
      final sample = data.getInt16(from + j, Endian.little);
      sum += (sample / 32768) * (sample / 32768);
    }
    final level = sqrt(sum / max(1, (end - i) ~/ 2));
    values.add(level);
    if (level > peak) peak = level;
  }
  if (peak <= 0) return values;
  return [for (final v in values) (v / peak).clamp(0.0, 1.0)];
}

class VoiceError implements Exception {
  const VoiceError(this.reason);

  /// Short and technical: `HTTP 401 …`, `timeout`, `not audio`, `no field data.audio`.
  final String reason;

  @override
  String toString() => 'VoiceError($reason)';
}

// ── Speaking ───────────────────────────────────────────────────────────────

class _Line {
  _Line(this.id, this.text, this.generation, this.audio);
  final String id;
  final String text;
  final int generation;
  final Future<VoiceAudio?> audio;
}

/// Lines in whichever voice is chosen, in order. External sentences are
/// fetched as soon as they are queued, so the next is ready while one plays; a
/// sentence that can't be fetched or played is read in the phone's own voice
/// when it has one. Events carry the loudness of fetched WAV audio.
class VoiceSpeaker {
  VoiceSpeaker(
    this._voice,
    this._client,
    this._folder, [
    this._deepseek,
    this._ohosCall,
    this._ohosOutput,
    this._ohos = false,
  ]) {
    _native = _voice.events.listen(_heard);
  }

  final VoiceSpeech _voice;
  final http.Client Function() _client;
  final Future<Directory> Function() _folder;

  /// Who pays for DeepSeek's voice, asked per sentence (an account may sign in or out).
  final DeepSeekSpeechResolver? _deepseek;
  // OH's system TTS needs communication usage for call audio. Android's
  // native payload remains unchanged; this optional route is only wired on OH.
  final bool Function()? _ohosCall;
  final Object? Function()? _ohosOutput;
  // OH's ordinary speech uses system TTS; fetched files have no player.
  final bool _ohos;
  late final StreamSubscription<VoiceEvent> _native;
  final _events = StreamController<VoiceEvent>.broadcast();

  VoiceSettings _settings = const VoiceSettings();
  final _stops = StreamController<void>.broadcast(sync: true);
  bool _phoneReady = false;
  Future<void> _phoneLines = Future.value();
  int _generation = 0;
  static int _previews = 0;
  // Private native receipts distinguish the parts of a single failed external line.
  static const _fallbackPrefix = 'voice-fallback-';
  static int _fallbackSerial = 0;
  void Function(VoiceEvent)? _fallbackReceipt;
  bool _pumping = false;
  final _queue = Queue<_Line>();
  final _ends = <String, Completer<void>>{};
  final _loudness = <String, List<double>>{};
  final _files = <String, File>{};
  var _cut = Completer<void>();

  /// Why the last fetched sentence failed, for the settings page.
  String? lastError;

  Stream<VoiceEvent> get events => _events.stream;

  /// A preview or another caller can stop a sentence before native playback knows its ID.
  Stream<void> get stops => _stops.stream;

  /// The settings to speak with from now on; a different source cuts what is under way.
  set settings(VoiceSettings next) {
    if (next.source != _settings.source) stop();
    _settings = next;
  }

  /// Whether [next] can speak now: the engine for the phone's voice; for an
  /// external one, that it is filled in (and the phone's voice warms up as its stand-in).
  Future<bool> ready(VoiceSettings next) async {
    settings = next;
    if (next.source == VoiceSource.system) return _phoneReady = await _voice.ready();
    unawaited(_voice.ready().then((ok) => _phoneReady = ok));
    if (next.source == VoiceSource.deepseek) {
      final speech = await _deepseek?.call();
      speech?.close();
      return speech != null;
    }
    return next.configured;
  }

  /// Starts the phone's engine, leaving what is under way alone (a voice
  /// chosen while a reply is read: [ready] would cut it off).
  Future<bool> warmPhone() async => _phoneReady = await _voice.ready();

  /// Queues [text] under [id]; [flush] first drops whatever is being said.
  void speak(String id, String text, {bool flush = false}) {
    if (flush) stop();
    if (_settings.source == VoiceSource.system) {
      // In order, each after the engine is up; a line it won't take ends as
      // an error, or whoever waits for its end would wait for good.
      final generation = _generation;
      final ohosCall = _ohosCall?.call() ?? false;
      final ohosOutput = _ohosOutput?.call();
      _phoneLines = _phoneLines.then((_) async {
        if (!_phoneReady) await warmPhone();
        if (generation != _generation ||
            (_ohosOutput != null && !identical(ohosOutput, _ohosOutput())) ||
            await _voice.speak(id, text, flush: flush, ohosCall: ohosCall)) {
          return;
        }
        if (!_events.isClosed) _events.add(VoiceEvent(VoiceEventType.error, id));
      });
      return;
    }
    _queue.add(_Line(id, text, _generation, _fetch(_settings, text)));
    unawaited(_pump());
  }

  /// Silence now: nothing queued plays, nothing on its way is waited for.
  void stop() {
    _generation++;
    _queue.clear();
    for (final end in _ends.values) {
      if (!end.isCompleted) end.complete();
    }
    _ends.clear();
    if (!_cut.isCompleted) _cut.complete();
    _cut = Completer<void>();
    if (!_stops.isClosed) _stops.add(null);
    unawaited(_voice.stop());
  }

  /// Says [text] with [next] at once, for the person to hear what they set up.
  /// Null when it played; else why not.
  Future<String?> preview(VoiceSettings next, String text) async {
    settings = next;
    stop();
    final generation = _generation;
    final id = 'preview-${++_previews}';
    if (next.source == VoiceSource.system) {
      final ready = await _voice.ready();
      if (generation != _generation) return 'cancelled';
      if (!ready) return 'no-phone-voice';
      final accepted = await _voice.speak(id, text, flush: true);
      if (generation != _generation) return 'cancelled';
      return accepted ? null : 'no-phone-voice';
    }
    if (!next.configured) return 'not-set-up';
    if (_ohos) return lastError = 'unsupported voice format';
    final client = _client();
    try {
      final audio = await fetchVoice(next, text, client, deepseek: _deepseek);
      if (generation != _generation) return 'cancelled';
      final file = await _write(id, audio);
      _files[id] = file;
      if (generation != _generation) return 'cancelled';
      final accepted = await _voice.play(id, file.path);
      if (generation != _generation) return 'cancelled';
      return accepted ? null : 'cannot play ${audio.ext}';
    } on VoiceError catch (error) {
      return error.reason;
    } finally {
      client.close();
      // Android has opened the descriptor and iOS has loaded the clip before
      // play answers. A refusal or a later stop may send no terminal event.
      _finish(id);
    }
  }

  Future<VoiceAudio?> _fetch(VoiceSettings settings, String text) async {
    if (_ohos) {
      lastError = 'unsupported voice format';
      return null;
    }
    final client = _client();
    try {
      final audio = await fetchVoice(settings, text, client, deepseek: _deepseek);
      lastError = null;
      return audio;
    } on VoiceError catch (error) {
      lastError = error.reason;
      return null;
    } finally {
      client.close();
    }
  }

  Future<File> _write(String id, VoiceAudio audio) async {
    final file = File('${(await _folder()).path}/voice-$id.${audio.ext}');
    await file.writeAsBytes(audio.bytes, flush: true);
    return file;
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_queue.isNotEmpty) {
        final line = _queue.removeFirst();
        if (line.generation != _generation) continue;
        final cut = _cut.future;
        VoiceAudio? audio;
        // Complete with nothing: the long-lived cut keeps every race's result
        // until the next stop, and the audio bytes shouldn't stay with it.
        await Future.any([
          line.audio.then<void>((a) {
            audio = a;
          }),
          cut,
        ]);
        if (line.generation != _generation) continue;
        final end = _ends[line.id] = Completer<void>();
        try {
          var started = false;
          if (audio case final fetched?) {
            try {
              final file = await _write(line.id, fetched);
              _files[line.id] = file;
              if (line.generation != _generation) continue;
              if (fetched.ext == 'wav') {
                if (voiceLoudness(fetched.bytes) case final levels?) _loudness[line.id] = levels;
              }
              started = await _voice.play(line.id, file.path);
            } on FileSystemException {
              started = false;
            }
          }
          if (line.generation != _generation) continue;
          if (!started && !_phoneReady) {
            // The phone may still be starting when the first external line fails.
            await Future.any([warmPhone(), cut]);
            if (line.generation != _generation) continue;
          }
          if (!started && _phoneReady) {
            _events.add(VoiceEvent(VoiceEventType.fallback, line.id));
            if (line.text.length > _systemSpeechLimit) {
              await _speakLongFallback(line);
              continue;
            }
            started = await _voice.speak(line.id, line.text);
          }
          if (!started) {
            _events.add(VoiceEvent(VoiceEventType.error, line.id));
          } else {
            await end.future.timeout(const Duration(minutes: 1), onTimeout: () {});
          }
        } finally {
          _finish(line.id);
        }
      }
    } finally {
      _pumping = false;
    }
  }

  /// One paid request has already failed. Admit one short native utterance at
  /// a time; the page and any reader keep the original ID until the last one.
  Future<void> _speakLongFallback(_Line line) async {
    var announced = false;
    var offset = 0;
    try {
      // Use the reader's normal group size under the existing one-minute
      // watchdog. A 3999-unit utterance can take many minutes to say.
      for (final part in voiceSystemSpeechParts(line.text, limit: SpeechChunker().target)) {
        final nativeId = '$_fallbackPrefix${++_fallbackSerial}';
        final end = _ends[line.id] = Completer<void>();
        var result = VoiceEventType.error;
        void finish(VoiceEventType type) {
          if (end.isCompleted) return;
          result = type;
          end.complete();
        }

        Timer? watchdog;
        void progress() {
          watchdog?.cancel();
          watchdog = Timer(const Duration(minutes: 1), () => finish(VoiceEventType.error));
        }

        _fallbackReceipt = (event) {
          if (event.id != nativeId || end.isCompleted || line.generation != _generation) return;
          switch (event.type) {
            case VoiceEventType.start:
              progress();
              if (announced) return;
              announced = true;
              _events.add(VoiceEvent(event.type, line.id));
            case VoiceEventType.range:
              progress();
              _events.add(
                VoiceEvent(
                  event.type,
                  line.id,
                  start: event.start == null ? null : offset + event.start!,
                  end: event.end == null ? null : offset + event.end!,
                ),
              );
            case VoiceEventType.done || VoiceEventType.stopped || VoiceEventType.error:
              finish(event.type);
            case VoiceEventType.fallback:
              break;
          }
        };
        progress();
        unawaited(
          _voice.speak(nativeId, part).then((ok) {
            if (!ok) finish(VoiceEventType.error);
          }),
        );
        await end.future;
        watchdog?.cancel();
        if (line.generation != _generation) {
          if (!_events.isClosed) _events.add(VoiceEvent(VoiceEventType.stopped, line.id));
          return;
        }
        if (result != VoiceEventType.done) {
          _events.add(VoiceEvent(result, line.id));
          return;
        }
        offset += part.length;
      }
      _events.add(VoiceEvent(VoiceEventType.done, line.id));
    } finally {
      _fallbackReceipt = null;
    }
  }

  void _heard(VoiceEvent event) {
    if (event.id.startsWith(_fallbackPrefix)) {
      _fallbackReceipt?.call(event);
      return;
    }
    switch (event.type) {
      case VoiceEventType.start:
        _events.add(VoiceEvent(event.type, event.id, loudness: _loudness[event.id]));
        return;
      case VoiceEventType.done || VoiceEventType.stopped || VoiceEventType.error:
        final end = _ends.remove(event.id);
        if (end != null && !end.isCompleted) end.complete();
      case VoiceEventType.range || VoiceEventType.fallback:
        break;
    }
    _events.add(event);
  }

  void _finish(String id) {
    _ends.remove(id);
    _loudness.remove(id);
    final file = _files.remove(id);
    if (file != null) unawaited(file.delete().then((_) {}, onError: (Object _) {}));
  }

  void dispose() {
    stop();
    unawaited(_native.cancel());
    unawaited(_stops.close());
    unawaited(_events.close());
  }
}

final voiceSpeechProvider = Provider<VoiceSpeech>((ref) {
  final voice = VoiceSpeech();
  ref.onDispose(() => unawaited(voice.stop()));
  return voice;
});

final voiceClientProvider = Provider<http.Client Function()>((ref) => http.Client.new);
final voiceFolderProvider = Provider<Future<Directory> Function()>((ref) => getTemporaryDirectory);

/// The speaker for 朗读 and 语音通话 when their voice isn't DeepSeek's (that
/// one streams: speech_out.dart). Its own queue: reading a reply aloud never
/// cuts into anything else.
final speechSpeakerProvider = Provider<VoiceSpeaker>((ref) {
  final speaker = VoiceSpeaker(
    ref.watch(voiceSpeechProvider),
    ref.watch(voiceClientProvider),
    ref.watch(voiceFolderProvider),
    ref.watch(deepSeekSpeechProvider),
    null,
    null,
    ref.watch(operatingSystemProvider) == 'ohos',
  );
  ref.onDispose(speaker.dispose);
  return speaker;
});

// Android 9 rejects even exactly getMaxSpeechInputLength() (4000 UTF-16 units).
const _systemSpeechLimit = 3999;
final _sentenceEnd = RegExp(r'[。！？!?…~～]');

/// Lossless, bounded pieces for the phone's synthesizer. Keep surrogate pairs
/// together and prefer the last sentence end inside the available space.
Iterable<String> voiceSystemSpeechParts(String text, {int limit = _systemSpeechLimit}) sync* {
  for (var start = 0; start < text.length;) {
    var end = text.length;
    if (end - start > limit) {
      end = start + limit;
      final boundary = _sentenceEnd.allMatches(text.substring(start, end)).lastOrNull;
      if (boundary != null) {
        end = start + boundary.end;
      } else if ((text.codeUnitAt(end - 1) & 0xfc00) == 0xd800) {
        end--;
      }
    }
    yield text.substring(start, end);
    start = end;
  }
}
