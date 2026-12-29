// SPDX-License-Identifier: MIT
import '../../core/config/backend_build_profile.dart';

/// Public Supabase connection configuration.
///
/// Anonymous telemetry is accepted only through the bounded RPCs installed by
/// the canonical migrations. Client code must never write telemetry tables
/// directly.
class SupabaseConfig {
  static String get supabaseUrl => BackendBuildProfile.selected.supabaseUrl;

  static String get supabaseAnonKey =>
      BackendBuildProfile.selected.supabasePublishableKey;

  /// Edge function name for free tier proxy
  static const String freeTierProxyFunction = 'free-tier-proxy';

  /// Check if Supabase is configured
  static bool get isConfigured =>
      supabaseUrl.isNotEmpty &&
      supabaseAnonKey.isNotEmpty &&
      !supabaseUrl.contains('YOUR_PROJECT_ID') &&
      !supabaseAnonKey.contains('YOUR_ANON_KEY');
}
