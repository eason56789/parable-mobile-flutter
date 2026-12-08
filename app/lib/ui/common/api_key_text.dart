// How an API key is shown: never the whole thing, always enough to tell two
// keys apart. The key itself lives on the computer now — this file only
// formats whatever the host reports.

/// `sk-…abcd`, or `••••` for a key too short to show any of.
String maskApiKey(String key) {
  final k = key.trim();
  if (k.isEmpty) return '';
  if (k.length <= 8) return '••••';
  final head = k.startsWith('sk-') ? 'sk-' : k.substring(0, 2);
  return '$head…${k.substring(k.length - 4)}';
}
