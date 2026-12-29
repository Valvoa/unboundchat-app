// SPDX-License-Identifier: MIT
part of 'google_connector_client_factory.dart';

/// Binds desktop credentials to the existing local-account publication owner.
extension GoogleConnectorDesktopPublication on GoogleConnectorClientFactory {
  GoogleConnectorDesktopAdapter? get _desktopAdapter =>
      _signInAdapter is GoogleConnectorDesktopAdapter ? _signInAdapter : null;

  /// Actual token scopes for the current desktop authorization.
  List<String>? get desktopGrantedScopes =>
      _desktopAdapter?.grant?.credentials.scopes;

  /// Refuses effects from a replaced identity or admission generation.
  void requireDesktopCurrent() {
    final authority = _desktopAuthority;
    if (authority == null) return;
    if (authority.disposed) {
      throw const GoogleConnectorOperationCancelledException();
    }
    authority.barrier.requireGeneration(
      authority.identity,
      authority.generation,
    );
    final owner = Zone.current[_desktopOwnerKey];
    if (owner is _DesktopConnectorOwner && owner.cancelled.isCompleted) {
      throw const GoogleConnectorOperationCancelledException();
    }
  }

  Future<T> _runDesktopOwner<T>(
    Future<T> Function() action, {
    void Function()? abort,
  }) async {
    final authority = _desktopAuthority;
    if (authority == null) return action();
    final inherited = Zone.current[_desktopOwnerKey];
    if (inherited is _DesktopConnectorOwner &&
        identical(inherited.factory, this)) {
      requireDesktopCurrent();
      return action();
    }
    requireDesktopCurrent();
    final lease = authority.barrier.acquire(authority.identity);
    final owner = _DesktopConnectorOwner(this, abort);
    late void Function() remove;
    try {
      remove = authority.barrier.addCloseHook(() {
        owner.cancel();
        return owner.done.future;
      });
      authority.owners.add(owner);
    } finally {
      lease.release();
    }
    var handedOff = false;
    void finish() {
      if (owner.done.isCompleted) return;
      authority.owners.remove(owner);
      if (owner.cleanupFailure == null) {
        remove();
        owner.done.complete();
      } else {
        owner.done.completeError(owner.cleanupFailure!);
        unawaited(
          owner.done.future.then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              AppLogger.instance.event(
                LogEvents.storageLocalDataAdmissionCloseFailed,
                fields: {
                  'phase': LogValue.token('connector_credential_rollback'),
                },
                error: error,
                stackTrace: stack,
              );
            },
          ),
        );
      }
    }

    try {
      final result = await runZoned(
        action,
        zoneValues: {_desktopOwnerKey: owner},
      );
      requireDesktopCurrent();
      if (result is http.StreamedResponse) {
        late StreamSubscription<List<int>> subscription;
        late StreamController<List<int>> stream;
        Future<void>? bodyCancellation;
        var retiring = false;
        Future<void> cancelBody() {
          retiring = true;
          return bodyCancellation ??= subscription.cancel().then<void>(
            (_) {
              finish();
            },
            onError: (Object error, StackTrace stack) {
              owner.cleanupFailure = error;
              finish();
              Error.throwWithStackTrace(error, stack);
            },
          );
        }

        stream = StreamController<List<int>>(
          onListen: () {
            if (!retiring && !owner.cancelled.isCompleted) {
              subscription.resume();
            }
          },
          onPause: () {
            if (!retiring) subscription.pause();
          },
          onResume: () {
            if (!retiring && !owner.cancelled.isCompleted) {
              subscription.resume();
            }
          },
          onCancel: cancelBody,
        );
        // Own the actual body before publishing headers. Pausing prevents an
        // absent consumer from buffering it, while every close can still join
        // cancellation of this same subscription.
        subscription = result.stream.listen(
          stream.add,
          onError: stream.addError,
          onDone: () {
            unawaited(stream.close());
            finish();
          },
        );
        subscription.pause();
        owner.abort = () {
          retiring = true;
          abort?.call();
          unawaited(
            Future<void>(() async {
              await cancelBody();
              if (!stream.isClosed) {
                stream.addError(
                  const GoogleConnectorOperationCancelledException(),
                );
                unawaited(stream.close());
              }
            }).then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) {
                AppLogger.instance.event(
                  LogEvents.uiAsyncDependencyDegraded,
                  fields: {
                    'entityKind': LogValue.token(
                      'google_connector_desktop_ownership',
                    ),
                    'errorRuntimeType': LogValue.errorType(error),
                    'errorCode': LogValue.errorCode(
                      AppErrorCode.asyncReadFailed,
                    ),
                  },
                  error: error,
                );

                owner.cleanupFailure = error;
                finish();
              },
            ),
          );
        };
        if (owner.cancelled.isCompleted) owner.abort?.call();
        handedOff = true;
        return http.StreamedResponse(
              stream.stream,
              result.statusCode,
              contentLength: result.contentLength,
              request: result.request,
              headers: result.headers,
              isRedirect: result.isRedirect,
              persistentConnection: result.persistentConnection,
              reasonPhrase: result.reasonPhrase,
            )
            as T;
      }
      return result;
    } finally {
      if (!handedOff) finish();
    }
  }

  /// Commits desktop account metadata through the admitted database owner.
  Future<T> withMetadataPublication<T>(Future<T> Function() action) =>
      _desktopDatabase?.transaction(action) ?? action();

  /// Serializes enrollment through credential and metadata publication.
  Future<T> withAccountPublication<T>(
    Future<T> Function() action, {
    bool reportsAdmissionRefusal = false,
  }) {
    final authority = _desktopAuthority;
    if (authority == null ||
        identical(Zone.current[_desktopPublicationKey], this)) {
      return action();
    }
    var started = false;
    final result = authority.publication.then((_) async {
      started = true;
      try {
        return await _runDesktopOwner(
          () => runZoned(() async {
            final rollback = _desktopAdapter!.captureCandidateRollback();
            try {
              return await action();
            } catch (error) {
              rollback();
              rethrow;
            }
          }, zoneValues: {_desktopPublicationKey: this}),
        );
      } catch (error) {
        if (reportsAdmissionRefusal &&
            (error is GoogleConnectorOperationCancelledException ||
                (error is GoogleConnectorAuthException &&
                    error.type ==
                        GoogleConnectorAuthErrorType.userCancelled))) {
          // A closing partition can retire a transport before it checks
          // admission. Keep a genuine cancellation when admission is current.
          authority.barrier.requireGeneration(
            authority.identity,
            authority.generation,
          );
        }
        rethrow;
      }
    });
    authority.publication = result.then<void>(
      (_) {},
      // log-hygiene: ignore consent admission refusals are reported by GoogleConnectorAccountService._authorizeAndPersist
      onError: (Object error, StackTrace stack) {
        if (reportsAdmissionRefusal &&
            error is LocalDataWorkAdmissionException) {
          return;
        }
        AppLogger.instance.event(
          LogEvents.uiAsyncDependencyDegraded,
          fields: {
            'entityKind': LogValue.token('google_connector_desktop_ownership'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
      },
    );
    final owner = Zone.current[_desktopOwnerKey];
    if (owner is! _DesktopConnectorOwner) return result;
    // Pure queue waiting owns no effect. Its scheduled continuation remains
    // observed and checks the cancelled owner before it can start. Once work
    // starts, cancellation must join that actual operation instead.
    return Future.any([
      result,
      owner.cancelled.future.then<T>((_) async {
        if (started) return await result;
        throw const GoogleConnectorOperationCancelledException();
      }),
    ]);
  }

  Future<void> _closeDesktopSessions() async {
    final authority = _desktopAuthority;
    if (authority == null) return;
    final current = Zone.current[_desktopOwnerKey];
    final owners = authority.owners
        .where((owner) => !identical(owner, current))
        .toList();
    for (final client in _desktopClients.toList()) {
      client.close();
    }
    for (final owner in owners) {
      owner.cancel();
    }
    try {
      await Future.wait(owners.map((owner) => owner.done.future));
    } catch (error) {
      throw const LocalDataWorkAdmissionCloseException();
    }
  }

  /// Saves a candidate only after the exact local metadata UUID is allocated.
  /// Returns a rollback that must be joined if database publication fails.
  Future<Future<void> Function()?> stageDesktopCredentials(
    String accountUuid,
  ) => _stageDesktopCredentials(accountUuid, _desktopAdapter?.grant);

  Future<Future<void> Function()?> _stageDesktopCredentials(
    String accountUuid,
    GoogleDesktopGrant? grant,
  ) async {
    final authority = _desktopAuthority;
    if (authority == null || grant == null) return null;
    requireDesktopCurrent();
    final secret = _desktopSecret(accountUuid);
    final previous = await authority.secrets.read(secret);
    requireDesktopCurrent();
    Future<void> rollback() async {
      try {
        if (previous == null) {
          await authority.secrets.delete(secret);
        } else {
          await authority.secrets.save(secret, previous);
        }
      } catch (error) {
        final owner = Zone.current[_desktopOwnerKey];
        if (owner is _DesktopConnectorOwner) owner.cleanupFailure = error;
        rethrow;
      }
    }

    try {
      await authority.secrets.save(
        secret,
        jsonEncode({
          'clientId': _desktopAdapter!.oauth.clientId,
          'id': grant.id,
          'email': grant.email,
          'name': grant.name,
          'credentials': grant.credentials.toJson(),
        }),
      );
      requireDesktopCurrent();
      return rollback;
    } catch (error, stack) {
      await rollback();
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<GoogleDesktopGrant?> _restoreDesktopGrant(String hash) async {
    final authority = _desktopAuthority!;
    requireDesktopCurrent();
    final row = await authority.metadata.getAccountByProviderHash(
      provider: ConnectorProviderType.googleDrive.storageValue,
      providerAccountIdHash: hash,
    );
    requireDesktopCurrent();
    if (row == null ||
        row.disconnectedAt != null ||
        row.status != ConnectorAccountStatuses.connected) {
      return null;
    }
    final encoded = await authority.secrets.read(
      _desktopSecret(row.accountUuid),
    );
    requireDesktopCurrent();
    try {
      return _decodeDesktopGrant(encoded, hash);
    } catch (error) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
  }

  /// The stored grant of this desktop client for [hash]; throws if malformed.
  GoogleDesktopGrant? _decodeDesktopGrant(String? encoded, String hash) {
    if (encoded == null) return null;
    final map = jsonDecode(encoded) as Map<String, dynamic>;
    if (map['clientId'] != _desktopAdapter!.oauth.clientId) return null;
    final grant = GoogleDesktopGrant(
      AccessCredentials.fromJson(map['credentials'] as Map<String, dynamic>),
      map['id'] as String,
      map['email'] as String,
      map['name'] as String?,
    );
    final identity = GoogleConnectorSignInIdentity(
      id: grant.id,
      email: grant.email,
    );
    return identity.providerAccountIdHash == hash ? grant : null;
  }

  Future<void> _persistDesktopRefresh(GoogleDesktopGrant grant) async {
    final authority = _desktopAuthority!;
    requireDesktopCurrent();
    final hash = GoogleConnectorSignInIdentity(
      id: grant.id,
      email: grant.email,
    ).providerAccountIdHash;
    final row = await authority.metadata.getAccountByProviderHash(
      provider: ConnectorProviderType.googleDrive.storageValue,
      providerAccountIdHash: hash,
    );
    requireDesktopCurrent();
    if (row == null || row.disconnectedAt != null) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    await _stageDesktopCredentials(row.accountUuid, grant);
  }

  /// Marks the account `auth_required` after Google refused [refused], only
  /// while the stored desktop secret still holds that exact grant.
  Future<(int, String?)> _markDesktopGrantRefused(
    GoogleDesktopGrant refused,
  ) async {
    final metadata = _desktopAuthority!.metadata;
    final hash = GoogleConnectorSignInIdentity(
      id: refused.id,
      email: refused.email,
    ).providerAccountIdHash;
    Future<ConnectorAccount?> row(ConnectorProviderType provider) {
      requireDesktopCurrent();
      return metadata.getAccountByProviderHash(
        provider: provider.storageValue,
        providerAccountIdHash: hash,
      );
    }

    final drive = await row(ConnectorProviderType.googleDrive);
    requireDesktopCurrent();
    if (drive == null || drive.disconnectedAt != null) {
      return (0, 'account_missing');
    }
    final encoded = await _desktopAuthority!.secrets.read(
      _desktopSecret(drive.accountUuid),
    );
    requireDesktopCurrent();
    final GoogleDesktopGrant? stored;
    try {
      stored = _decodeDesktopGrant(encoded, hash);
      // log-hygiene: ignore an unreadable secret no longer holds the grant; logged as reason=grant_not_current
    } on Object {
      return (0, 'grant_not_current');
    }
    if (stored == null ||
        stored.credentials.refreshToken != refused.credentials.refreshToken) {
      return (0, 'grant_not_current');
    }
    final rowCount = await withMetadataPublication(() async {
      var written = 0;
      for (final provider in const [
        ConnectorProviderType.googleDrive,
        ConnectorProviderType.gmail,
        ConnectorProviderType.googleCalendar,
        ConnectorProviderType.googleContacts,
      ]) {
        final account = await row(provider);
        if (account == null ||
            account.disconnectedAt != null ||
            account.status != ConnectorAccountStatuses.connected) {
          continue;
        }
        await metadata.updateAccountStatus(
          accountId: account.id,
          status: ConnectorAccountStatuses.authRequired,
          lastErrorType: GoogleConnectorAuthErrorType.notConnected.storageValue,
        );
        written++;
      }
      return written;
    });
    return (rowCount, null);
  }

  /// Cancels only the factory's admitted work and API transports.
  void cancelOwnedWork() => dispose();

  void _cancelDesktopOwners() {
    final authority = _desktopAuthority;
    if (authority == null) return;
    authority.disposed = true;
    for (final owner in authority.owners.toList()) {
      owner.cancel();
    }
    for (final client in _desktopClients.toList()) {
      client.close();
    }
    _desktopClients.clear();
  }
}

ConnectorSecretRef _desktopSecret(String uuid) => ConnectorSecretRef.forScopes(
  provider: ConnectorProviderType.googleDrive,
  accountUuid: uuid,
  kind: ConnectorSecretKind.session,
  scopeNames: const ['desktop_oauth_v1'],
);

final _desktopOwnerKey = Object();
final _desktopPublicationKey = Object();

final class _DesktopConnectorOwner {
  _DesktopConnectorOwner(this.factory, this.abort);
  final GoogleConnectorClientFactory factory;
  void Function()? abort;
  final cancelled = Completer<void>();
  final done = Completer<void>();
  Object? cleanupFailure;
  void cancel() {
    if (!cancelled.isCompleted) cancelled.complete();
    abort?.call();
  }
}

final class _DesktopConnectorAuthority {
  _DesktopConnectorAuthority(
    this.secrets,
    this.metadata,
    this.barrier,
    this.identity,
  ) : generation = barrier.graphGeneration;
  final ConnectorSecureAccountStore secrets;
  final ConnectorMetadataRepository metadata;
  final LocalDataWorkAdmissionBarrier barrier;
  final LocalDataIdentity identity;
  final int generation;
  final owners = <_DesktopConnectorOwner>{};
  Future<void> publication = Future.value();
  bool disposed = false;
}

/// Owns the complete unchanged refreshing client operation and returned body.
final class _DesktopOwnedHttpClient extends http.BaseClient {
  _DesktopOwnedHttpClient(this.factory, this.inner);
  final GoogleConnectorClientFactory factory;
  final http.Client inner;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      factory._runDesktopOwner(() => inner.send(request), abort: inner.close);
  @override
  void close() {
    inner.close();
    super.close();
  }
}
