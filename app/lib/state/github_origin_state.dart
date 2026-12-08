// The GitHub endpoints the device-flow sign-in and pull requests talk to.
//
// This file used to also hold the Creative Workshop's data directory and
// client; the workshop is gone (this app is a thin client for a desktop
// agent), but the account itself is still how pull requests are read.

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../workshop/workshop_http.dart';
import '../workshop/workshop_models.dart';

/// Our own deployment unless the build names another; an empty value builds
/// without a sign-in host. Never an implicit third-party host.
final workshopOriginProvider = Provider<Uri?>((ref) {
  const configured = String.fromEnvironment('DSH_WORKSHOP_ORIGIN', defaultValue: 'https://go.chimneys.ai');
  if (configured.isEmpty) return null;
  final parsed = Uri.tryParse(configured);
  if (parsed == null) workshopInvalid('workshop_untrusted_origin');
  return workshopOrigin(parsed);
});

/// The HTTP seam tests replace, without touching a socket.
final workshopHttpFactoryProvider = Provider<WorkshopHttp Function(Uri)>((ref) => IoWorkshopHttp.new);
