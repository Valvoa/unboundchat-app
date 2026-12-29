// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'fake_supabase_adapter.dart';

class MockDepartureAdmin extends Mock implements GoTrueAdminApi {}

class RecordingDepartureAuth extends Mock implements GoTrueClient {
  RecordingDepartureAuth(this.delegate, this.events);
  final GoTrueClient delegate;
  final List<String> events;
  final remote = MockDepartureAdmin();
  bool fail = false;
  bool removeFirst = false;
  Completer<void>? pending;
  Stream<AuthState>? observedEvents;
  void Function()? onSignOut;

  @override
  GoTrueAdminApi get admin => remote;
  @override
  Session? get currentSession => delegate.currentSession;
  @override
  User? get currentUser => delegate.currentUser;
  @override
  Stream<AuthState> get onAuthStateChange =>
      observedEvents ?? delegate.onAuthStateChange;
  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) async {
    events.add('sdk');
    onSignOut?.call();
    if (removeFirst || !fail) {
      // The adapter forwards through two asynchronous streams. Join delivery
      // before failing the server response, as GoTrue emits before /logout.
      final signedOut = delegate.onAuthStateChange.firstWhere(
        (state) => state.event == AuthChangeEvent.signedOut,
      );
      await delegate.signOut(scope: scope);
      await signedOut;
    }
    if (pending != null) await pending!.future;
    if (fail) throw StateError('sdk logout');
  }
}

class AuthOverrideSupabaseAdapter extends FakeSupabaseAdapter {
  AuthOverrideSupabaseAdapter(super.client, this.wrap);
  final GoTrueClient Function(GoTrueClient) wrap;
  GoTrueClient? _wrapped;
  final activeChannels = <RealtimeChannel, String>{};
  final removedChannels = <String>[];
  var removalEntered = Completer<void>();
  Completer<void>? releaseRemoval;
  String? heldChannelPrefix;

  @override
  RealtimeChannel channel(
    String name, {
    RealtimeChannelConfig opts = const RealtimeChannelConfig(),
  }) {
    final result = RecordingRealtimeChannel(
      super.channel(name, opts: opts),
      beforeUnsubscribe: () async {
        if (heldChannelPrefix == null || name.startsWith(heldChannelPrefix!)) {
          if (!removalEntered.isCompleted) removalEntered.complete();
          await releaseRemoval?.future;
        }
      },
      afterUnsubscribe: (channel) {
        final removed = activeChannels.remove(channel);
        if (removed != null) removedChannels.add(removed);
      },
    );
    activeChannels[result] = name;
    return result;
  }

  @override
  Future<String> removeChannel(RealtimeChannel channel) async {
    final name = activeChannels[channel];
    if (heldChannelPrefix == null ||
        (name?.startsWith(heldChannelPrefix!) ?? false)) {
      if (!removalEntered.isCompleted) removalEntered.complete();
      await releaseRemoval?.future;
    }
    activeChannels.remove(channel);
    if (name != null) removedChannels.add(name);
    return super.removeChannel(
      channel is RecordingRealtimeChannel ? channel.delegate : channel,
    );
  }

  @override
  GoTrueClient get auth => _wrapped ??= wrap(super.auth);
}

/// Delegates delivery to the server fake while controlling transport teardown.
class RecordingRealtimeChannel extends Mock implements RealtimeChannel {
  RecordingRealtimeChannel(
    this.delegate, {
    required this.beforeUnsubscribe,
    required this.afterUnsubscribe,
  });
  final RealtimeChannel delegate;
  final Future<void> Function() beforeUnsubscribe;
  final void Function(RealtimeChannel) afterUnsubscribe;

  @override
  RealtimeChannel onPostgresChanges({
    required PostgresChangeEvent event,
    String? schema,
    String? table,
    PostgresChangeFilter? filter,
    List<PostgresChangeFilter>? filters,
    List<String>? select,
    required void Function(PostgresChangePayload) callback,
  }) {
    delegate.onPostgresChanges(
      event: event,
      schema: schema,
      table: table,
      filter: filter,
      filters: filters,
      select: select,
      callback: callback,
    );
    return this;
  }

  @override
  RealtimeChannel subscribe([
    void Function(RealtimeSubscribeStatus, Object?)? callback,
    Duration? timeout,
  ]) {
    delegate.subscribe(callback, timeout);
    return this;
  }

  @override
  Future<String> unsubscribe([Duration? timeout]) async {
    await beforeUnsubscribe();
    final result = await delegate.unsubscribe(timeout);
    afterUnsubscribe(this);
    return result;
  }
}
