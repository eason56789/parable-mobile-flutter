// The speech voice's settings: where a voice comes from, the services a person
// only needs a key for, and one set of settings as it is saved. Used by 朗读
// and 语音通话 (speech_settings.dart) and by the player that speaks other
// voices sentence by sentence (speech_out.dart).

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'deepseek_speech.dart';

/// The order the voice page lists them in. [deepseek] is DeepSeek's own speech
/// API, paid by the signed-in account or the API key (deepseek_speech.dart).
enum VoiceSource { deepseek, system, preset, openai, custom }

/// A style for services that take one, when the person hasn't written their own.
const voiceStyleDefault = '用自然、温柔、带一点俏皮的少女语气说，像在陪朋友聊天。';

/// A voice a preset offers: its id at the service, and what kind it is.
typedef PresetVoice = ({String id, String? kind});

/// A service the person only needs a key for. [build] turns the key, voice and
/// style into an ordinary OpenAI-compatible or custom request; nothing of it is
/// stored, so a change to a preset reaches everyone who uses it.
@immutable
class VoicePreset {
  const VoicePreset({
    required this.id,
    required this.name,
    required this.site,
    required this.voices,
    required this.build,
    this.styled = false,
    this.clones = false,
  });

  final String id;
  final String name;

  /// Where to get a key.
  final String site;
  final List<PresetVoice> voices;

  /// Whether the service takes a speaking style.
  final bool styled;

  /// Whether it can speak in a voice cloned from the person's own recording
  /// (sent as a `data:` URI in place of a voice id).
  final bool clones;
  final VoiceSettings Function(VoiceSettings base, String key, String voice, String style) build;
}

String _jsonText(Object value) => jsonEncode(value);

/// The services the app knows how to ask. Formats checked against each one's
/// docs (2026-11-07); MiMo's against its docs and a working client's report.
final voicePresets = <VoicePreset>[
  VoicePreset(
    id: 'mimo',
    name: '小米 MiMo',
    site: 'platform.xiaomimimo.com',
    styled: true,
    clones: true,
    voices: const [
      (id: '冰糖', kind: 'f'),
      (id: '茉莉', kind: 'f'),
      (id: '苏打', kind: 'm'),
      (id: '白桦', kind: 'm'),
      (id: 'mimo_default', kind: null),
      (id: 'Mia', kind: 'f'),
      (id: 'Chloe', kind: 'f'),
      (id: 'Milo', kind: 'm'),
      (id: 'Dean', kind: 'm'),
    ],
    // Chat completions, not /audio/speech: the line is the assistant's message,
    // the style the user's; the audio comes back as base64 WAV (24 kHz PCM16).
    // A recording in place of the voice id means the cloning model.
    build: (base, key, voice, style) => base.copyWith(
      source: VoiceSource.custom,
      customUrl: 'https://api.xiaomimimo.com/v1/chat/completions',
      customPost: true,
      customHeaders: 'api-key: $key\nAuthorization: Bearer $key',
      customBody: _jsonText({
        'model': voice.startsWith('data:') ? 'mimo-v2.5-tts-voiceclone' : 'mimo-v2.5-tts',
        'messages': [
          {'role': 'user', 'content': style},
          {'role': 'assistant', 'content': '{text}'},
        ],
        'audio': {'format': 'wav', 'voice': voice},
      }),
      customField: 'choices.0.message.audio.data',
    ),
  ),
  VoicePreset(
    id: 'openai',
    name: 'OpenAI',
    site: 'platform.openai.com',
    styled: true,
    voices: const [
      (id: 'coral', kind: null),
      (id: 'nova', kind: null),
      (id: 'shimmer', kind: null),
      (id: 'sage', kind: null),
      (id: 'alloy', kind: null),
      (id: 'ash', kind: null),
      (id: 'ballad', kind: null),
      (id: 'echo', kind: null),
      (id: 'fable', kind: null),
      (id: 'onyx', kind: null),
      (id: 'verse', kind: null),
    ],
    build: (base, key, voice, style) => base.copyWith(
      source: VoiceSource.openai,
      openaiBase: 'https://api.openai.com/v1',
      openaiKey: key,
      openaiModel: 'gpt-4o-mini-tts',
      openaiVoice: voice,
      openaiInstructions: style,
    ),
  ),
  VoicePreset(
    id: 'siliconflow',
    name: '硅基流动',
    site: 'cloud.siliconflow.cn',
    voices: const [
      (id: 'claire', kind: 'f'),
      (id: 'diana', kind: 'f'),
      (id: 'anna', kind: 'f'),
      (id: 'bella', kind: 'f'),
      (id: 'alex', kind: 'm'),
      (id: 'benjamin', kind: 'm'),
      (id: 'charles', kind: 'm'),
      (id: 'david', kind: 'm'),
    ],
    build: (base, key, voice, style) => base.copyWith(
      source: VoiceSource.openai,
      openaiBase: 'https://api.siliconflow.cn/v1',
      openaiKey: key,
      openaiModel: 'FunAudioLLM/CosyVoice2-0.5B',
      // A voice of its own (speech:…) is sent as it is.
      openaiVoice: voice.contains(':') ? voice : 'FunAudioLLM/CosyVoice2-0.5B:$voice',
      openaiInstructions: '',
    ),
  ),
  VoicePreset(
    id: 'bailian',
    name: '阿里云百炼',
    site: 'bailian.console.aliyun.com',
    voices: const [
      (id: 'Cherry', kind: 'f'),
      (id: 'Ethan', kind: 'm'),
      (id: 'Jennifer', kind: 'f'),
      (id: 'Ryan', kind: 'm'),
    ],
    // Qwen-TTS (Beijing region): the reply links to a WAV for 24 hours.
    build: (base, key, voice, style) => base.copyWith(
      source: VoiceSource.custom,
      customUrl: 'https://dashscope.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation',
      customPost: true,
      customHeaders: 'Authorization: Bearer $key',
      customBody: _jsonText({
        'model': 'qwen3-tts-flash',
        'input': {'text': '{text}', 'voice': voice},
      }),
      customField: 'output.audio.url',
    ),
  ),
];

VoicePreset voicePreset(String id) => voicePresets.firstWhere((p) => p.id == id, orElse: () => voicePresets.first);

@immutable
class VoiceSettings {
  const VoiceSettings({
    this.on = false,
    this.follow = false,
    this.source = VoiceSource.system,
    this.deepseekVoice = 'stella',
    this.preset = 'mimo',
    this.presetKeys = const {},
    this.presetVoices = const {},
    this.presetStyle = '',
    this.cloneOn = false,
    this.cloneSample = '',
    this.openaiBase = 'https://api.openai.com/v1',
    this.openaiKey = '',
    this.openaiModel = 'gpt-4o-mini-tts',
    this.openaiVoice = 'alloy',
    this.openaiInstructions = '',
    this.customUrl = '',
    this.customPost = true,
    this.customHeaders = '',
    this.customBody = '{"text": "{text}"}',
    this.customField = '',
  });

  final bool on;

  /// A second voice that is whatever 设置 › 语音 › 朗读 uses (speech_settings.dart);
  /// the rest of these settings wait for when it has its own again.
  final bool follow;
  final VoiceSource source;

  /// [deepSeekVoices]: stella (海星) or tide (暗潮).
  final String deepseekVoice;

  /// The chosen [voicePresets] id, and per preset its key (secure storage)
  /// and voice; one style for all that take one ('' for the default).
  final String preset;
  final Map<String, String> presetKeys;
  final Map<String, String> presetVoices;
  final String presetStyle;

  /// Speak in a voice cloned from [cloneSample] (a file this app keeps), for
  /// presets that can.
  final bool cloneOn;
  final String cloneSample;

  /// Whether the current preset speaks in the cloned voice.
  bool get cloning => source == VoiceSource.preset && presetInfo.clones && cloneOn;

  final String openaiBase;
  final String openaiKey;
  final String openaiModel;
  final String openaiVoice;

  /// How to speak, for models that take it (gpt-4o-mini-tts). Not stored: presets set it.
  final String openaiInstructions;
  final String customUrl;
  final bool customPost;

  /// One `Name: value` per line. Kept in secure storage: it often carries a key.
  final String customHeaders;
  final String customBody;

  /// Where the audio is in a JSON reply (`data.audio`, `items.0.url`); empty
  /// when the reply is the audio itself.
  final String customField;

  VoicePreset get presetInfo => voicePreset(preset);

  /// The voice chosen for the current preset (its first until one is picked).
  String get presetVoice => presetVoices[presetInfo.id] ?? presetInfo.voices.first.id;

  String get presetKey => presetKeys[presetInfo.id] ?? '';

  /// What is actually asked: a preset becomes its OpenAI-compatible or custom request.
  VoiceSettings resolved() {
    if (source != VoiceSource.preset) return this;
    final style = presetStyle.trim().isEmpty ? voiceStyleDefault : presetStyle.trim();
    return presetInfo.build(this, presetKey.trim(), presetVoice.trim(), style);
  }

  /// Whether the chosen source has what it needs to be asked at all.
  bool get configured => switch (source) {
    // Who pays is only known when asking (deepseek_speech.dart).
    VoiceSource.deepseek || VoiceSource.system => true,
    VoiceSource.preset =>
      presetKey.trim().isNotEmpty && (cloning ? cloneSample.isNotEmpty : presetVoice.trim().isNotEmpty),
    VoiceSource.openai => openaiBase.trim().isNotEmpty && openaiVoice.trim().isNotEmpty,
    VoiceSource.custom => customUrl.trim().isNotEmpty,
  };

  VoiceSettings copyWith({
    bool? on,
    bool? follow,
    VoiceSource? source,
    String? deepseekVoice,
    String? preset,
    Map<String, String>? presetKeys,
    Map<String, String>? presetVoices,
    String? presetStyle,
    bool? cloneOn,
    String? cloneSample,
    String? openaiBase,
    String? openaiKey,
    String? openaiModel,
    String? openaiVoice,
    String? openaiInstructions,
    String? customUrl,
    bool? customPost,
    String? customHeaders,
    String? customBody,
    String? customField,
  }) => VoiceSettings(
    on: on ?? this.on,
    follow: follow ?? this.follow,
    source: source ?? this.source,
    deepseekVoice: deepseekVoice ?? this.deepseekVoice,
    preset: preset ?? this.preset,
    presetKeys: presetKeys ?? this.presetKeys,
    presetVoices: presetVoices ?? this.presetVoices,
    presetStyle: presetStyle ?? this.presetStyle,
    cloneOn: cloneOn ?? this.cloneOn,
    cloneSample: cloneSample ?? this.cloneSample,
    openaiBase: openaiBase ?? this.openaiBase,
    openaiKey: openaiKey ?? this.openaiKey,
    openaiModel: openaiModel ?? this.openaiModel,
    openaiVoice: openaiVoice ?? this.openaiVoice,
    openaiInstructions: openaiInstructions ?? this.openaiInstructions,
    customUrl: customUrl ?? this.customUrl,
    customPost: customPost ?? this.customPost,
    customHeaders: customHeaders ?? this.customHeaders,
    customBody: customBody ?? this.customBody,
    customField: customField ?? this.customField,
  );

  /// The part kept in plain preferences: no keys, no headers.
  Map<String, Object?> plain() => {
    'follow': follow,
    'source': source.name,
    'deepseekVoice': deepseekVoice,
    'preset': preset,
    'presetVoices': presetVoices,
    'presetStyle': presetStyle,
    'cloneOn': cloneOn,
    'cloneSample': cloneSample,
    'openaiBase': openaiBase,
    'openaiModel': openaiModel,
    'openaiVoice': openaiVoice,
    'customUrl': customUrl,
    'customPost': customPost,
    'customBody': customBody,
    'customField': customField,
  };

  /// Settings as kept; [defaults] for what was never saved. Settings saved
  /// before [follow] existed keep their own voice.
  static VoiceSettings fromPlain(
    Object? json, {
    bool on = false,
    VoiceSettings defaults = const VoiceSettings(),
  }) {
    if (json is! Map) return defaults.copyWith(on: on);
    final map = json;
    String text(String key, String fallback) => map[key] is String ? map[key] as String : fallback;
    final voices = map['presetVoices'];
    final d = defaults;
    return VoiceSettings(
      on: on,
      follow: map['follow'] == true,
      source: VoiceSource.values.asNameMap()[map['source']] ?? d.source,
      deepseekVoice: deepSeekVoices.contains(map['deepseekVoice']) ? map['deepseekVoice'] as String : d.deepseekVoice,
      preset: text('preset', d.preset),
      presetVoices: {
        if (voices is Map)
          for (final MapEntry(:key, :value) in voices.entries)
            if (key is String && value is String) key: value,
      },
      presetStyle: text('presetStyle', d.presetStyle),
      cloneOn: map['cloneOn'] == true,
      cloneSample: text('cloneSample', d.cloneSample),
      openaiBase: text('openaiBase', d.openaiBase),
      openaiModel: text('openaiModel', d.openaiModel),
      openaiVoice: text('openaiVoice', d.openaiVoice),
      customUrl: text('customUrl', d.customUrl),
      customPost: map['customPost'] is bool ? map['customPost'] as bool : d.customPost,
      customBody: text('customBody', d.customBody),
      customField: text('customField', d.customField),
    );
  }
}

/// Where one set of voice settings is kept.
class VoiceSettingsKeys {
  const VoiceSettingsKeys({
    required this.on,
    required this.plain,
    required this.openaiKey,
    required this.headers,
    required this.presetKeys,
  });

  final String on;
  final String plain;
  final String openaiKey;
  final String headers;
  final String presetKeys;
}

/// One set of voice settings; null until read (then nothing speaks).
abstract class VoiceOutputSettingsController extends Notifier<VoiceSettings?> {
  static const _secure = FlutterSecureStorage();

  VoiceSettingsKeys get keys;

  /// What a person who never saved anything gets.
  VoiceSettings get defaults;

  String get _onKey => keys.on;
  String get _plainKey => keys.plain;
  String get _openaiKeyKey => keys.openaiKey;
  String get _headersKey => keys.headers;
  String get _presetKeysKey => keys.presetKeys;

  @override
  VoiceSettings? build() {
    _loaded = _load();
    return null;
  }

  late Future<void> _loaded;

  /// The settings once they have been read (the defaults when nothing could be).
  Future<VoiceSettings> ready() async {
    await _loaded;
    return state ?? defaults;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_plainKey);
      var settings = VoiceSettings.fromPlain(
        raw == null ? null : jsonDecode(raw),
        on: prefs.getBool(_onKey) ?? defaults.on,
        defaults: defaults,
      );
      try {
        final keys = await _secure.read(key: _presetKeysKey);
        final decoded = keys == null ? null : jsonDecode(keys);
        settings = settings.copyWith(
          openaiKey: await _secure.read(key: _openaiKeyKey) ?? '',
          customHeaders: await _secure.read(key: _headersKey) ?? '',
          presetKeys: {
            if (decoded is Map)
              for (final MapEntry(:key, :value) in decoded.entries)
                if (key is String && value is String) key: value,
          },
        );
      } on Object {
        // No secure storage (tests, a broken keystore): no keys, nothing else lost.
      }
      if (ref.mounted && state == null) state = settings;
    } on Object {
      if (ref.mounted && state == null) state = defaults;
    }
  }

  Future<void> update(VoiceSettings next) async {
    final before = state;
    state = next;
    final prefs = await SharedPreferences.getInstance();
    if (before?.on != next.on) await prefs.setBool(_onKey, next.on);
    await prefs.setString(_plainKey, jsonEncode(next.plain()));
    try {
      if (before?.openaiKey != next.openaiKey) await _secure.write(key: _openaiKeyKey, value: next.openaiKey);
      if (before?.customHeaders != next.customHeaders) await _secure.write(key: _headersKey, value: next.customHeaders);
      if (!mapEquals(before?.presetKeys, next.presetKeys)) {
        await _secure.write(key: _presetKeysKey, value: jsonEncode(next.presetKeys));
      }
    } on Object {
      // Kept for this run only.
    }
  }
}
