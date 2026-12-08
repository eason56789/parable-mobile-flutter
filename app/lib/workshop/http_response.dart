// Small HTTP helpers shared by the GitHub sign-in and pull requests.
//
// Extracted from the Creative Workshop client, which this app no longer
// ships: the account (device flow) and pull requests still need the same
// bounded, code-only response handling.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import '../update/update_http.dart';
import 'workshop_models.dart';

Future<Object?> workshopResponseJson(UpdateHttpResponse response, {int maxBytes = 1024 * 1024}) async {
  if (response.contentLength != null && response.contentLength! > maxBytes) {
    await response.discard();
    workshopInvalid();
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response.body.timeout(const Duration(seconds: 30))) {
    if (bytes.length + chunk.length > maxBytes) workshopInvalid();
    bytes.add(chunk);
  }
  try { return jsonDecode(utf8.decode(bytes.takeBytes())); } on FormatException { workshopInvalid(); }
}

Future<WorkshopException> workshopResponseError(UpdateHttpResponse response, {bool mutation = false}) async {
  var code = response.status >= 300 && response.status < 400 ? 'workshop_redirect' : 'workshop_http';
  try {
    final body = await workshopResponseJson(response, maxBytes: 8192);
    final remote = body is Map ? body['error'] : null;
    if (remote is String && RegExp(r'^workshop_[a-z0-9_]{1,100}$').hasMatch(remote)) code = remote;
  } on Object { /* Only a stable code is retained; never the response body. */ }
  final retry = int.tryParse(response.headers['retry-after'] ?? '');
  return WorkshopException(code, status: response.status, retryAfter: retry != null && retry >= 0 ? Duration(seconds: retry) : null,
    resultUnknown: mutation && (response.status >= 500 || response.status >= 300 && response.status < 400));
}

WorkshopException workshopTransportError(Object error, {bool mutation = false}) {
  if (error is WorkshopException) {
    if (mutation && error.code == 'workshop_bad_response' && !error.resultUnknown) return WorkshopException(error.code, status: error.status, resultUnknown: true);
    return error;
  }
  if (error is TimeoutException) return WorkshopException('workshop_timeout', resultUnknown: mutation);
  if (error is SocketException || error is HttpException) return WorkshopException('workshop_network', resultUnknown: mutation);
  if (error is FileSystemException) return WorkshopException('workshop_storage', resultUnknown: mutation);
  return WorkshopException('workshop_bad_response', resultUnknown: mutation);
}
