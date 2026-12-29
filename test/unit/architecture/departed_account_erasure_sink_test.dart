// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

// A partition transition only quiesces. Exactly three explicit
// departures may erase an account's device keys and E2E records: Sign out,
// Sign out everywhere and account deletion. This pins every erase primitive
// and every mint of their authority; a fourth call site turns it red.
const _authService = 'lib/services/sync/sync_auth_service.dart';
const _deletionHooks =
    'lib/services/local_data/riverpod_local_data_partition_hooks.dart';
const _deviceKeys = 'lib/services/e2e/device_key_store.dart';
const _authority = 'lib/core/local_data/departed_account_erasure.dart';
const _providers = 'lib/services/sync/sync_providers.dart';
const _partition = 'lib/core/local_data/local_data_partition_controller.dart';

/// Every reviewed call site, with why it may erase.
const _allowed = {
  // The three authority mints, each from its one owner (fix 4).
  '$_authService#SyncAuthService.signOut:DepartedAccountErasure.explicitSignOut':
      'Sign out on this device',
  '$_authService#SyncAuthService.signOutAllDevices:DepartedAccountErasure.signOutEverywhere':
      'Sign out everywhere',
  '$_deletionHooks#RiverpodLocalDataPartitionHooks.eraseActiveAccountData:DepartedAccountErasure.accountDeletion':
      'server-confirmed account deletion',
  // The private constructor, reached only through the three factories.
  '$_authority#DepartedAccountErasure.explicitSignOut:DepartedAccountErasure._':
      'factory body',
  '$_authority#DepartedAccountErasure.signOutEverywhere:DepartedAccountErasure._':
      'factory body',
  '$_authority#DepartedAccountErasure.accountDeletion:DepartedAccountErasure._':
      'factory body',
  // Erase primitives (fix 5). Each takes the authority or sits behind one.
  '$_deletionHooks#RiverpodLocalDataPartitionHooks.eraseActiveAccountData:wipe':
      'DeviceKeyStore.wipe with the accountDeletion authority',
  '$_deviceKeys#DeviceKeyStore.eraseDepartedAccount:wipe':
      'DeviceKeyStore.wipe with the caller-supplied authority',
  '$_deviceKeys#DeviceKeyStore.wipe:wipeIdentity':
      'SecureProtocolStore.wipeIdentity inside the authority-checked wipe',
  '$_deletionHooks#RiverpodLocalDataPartitionHooks.eraseActiveAccountData:deleteAccountNamespace':
      'whole namespace, after the accountDeletion wipe',
  // The sink handed to the explicit-sign-out erasure owner.
  '$_authService#SyncAuthService:eraseDepartedAccount':
      'default owner sink; erases only a minted authority',
  '$_providers#departedAccountErasureLedgerProvider:eraseDepartedAccount':
      'production owner sink; erases only a minted authority',
  // The account-data erasers behind the accountDeletion mint (F4). Only the
  // server-confirmed deletion cutover may call them.
  '$_partition#LocalDataPartitionController._performAccountDeletionCutover:eraseActiveAccountData':
      'deletion cutover, after the server confirms',
  '$_partition#LocalDataPartitionController._performAccountDeletionCutover:eraseClosedAccountDatabase':
      'deletion cutover, after the database closed',
};

void main() {
  test('every erase primitive and authority mint in lib is reviewed', () {
    final found = <String>[];
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      found.addAll(_scan(file.path, file.readAsStringSync()));
    }
    found.sort();
    expect(found, (_allowed.keys.toList()..sort()));
  });

  test('a fourth eraser turns the pinned table red', () {
    const fixture = '''
class LocalDataPartitionController {
  Future<void> switchTo(LocalDataIdentity target) async {
    await DeviceKeyStore(identity: active).wipe(erasure);
    final mint = DepartedAccountErasure.explicitSignOut(active);
    await SecureProtocolStore.wipeIdentity(active, storage);
    await storage.deleteAccountNamespace();
    await hooks.eraseActiveAccountData(active);
    await hooks.eraseClosedAccountDatabase(active);
    final sink = DeviceKeyStore.eraseDepartedAccount;
    final tearOff = DepartedAccountErasure.accountDeletion;
  }
}
''';
    expect(_scan('lib/fixture.dart', fixture), [
      'lib/fixture.dart#LocalDataPartitionController.switchTo:wipe',
      'lib/fixture.dart#LocalDataPartitionController.switchTo:DepartedAccountErasure.explicitSignOut',
      'lib/fixture.dart#LocalDataPartitionController.switchTo:wipeIdentity',
      'lib/fixture.dart#LocalDataPartitionController.switchTo:deleteAccountNamespace',
      'lib/fixture.dart#LocalDataPartitionController.switchTo:eraseActiveAccountData',
      'lib/fixture.dart#LocalDataPartitionController.switchTo:eraseClosedAccountDatabase',
      'lib/fixture.dart#LocalDataPartitionController.switchTo:eraseDepartedAccount',
      'lib/fixture.dart#LocalDataPartitionController.switchTo:DepartedAccountErasure.accountDeletion',
    ]);
  });

  test('unrelated names and comments are not erase sites', () {
    const fixture = '''
// DeviceKeyStore(identity: a).wipe(erasure);
Future<void> f() async {
  final wipe = await auth.wipeAllRemoteData();
  print(wipe.success);
  depart(trigger: BrowserEraseTrigger.accountDeletion);
}
''';
    expect(_scan('lib/fixture.dart', fixture), isEmpty);
  });
}

List<String> _scan(String path, String source) {
  final found = <String>[];
  parseString(content: source, path: path).unit.accept(_Sites(path, found));
  return found;
}

class _Sites extends RecursiveAstVisitor<void> {
  _Sites(this.path, this.found);
  final String path;
  final List<String> found;

  static const _primitives = {
    'wipe',
    'wipeIdentity',
    'deleteAccountNamespace',
    'eraseDepartedAccount',
    'eraseActiveAccountData',
    'eraseClosedAccountDatabase',
  };
  static const _mints = {
    'explicitSignOut',
    'signOutEverywhere',
    'accountDeletion',
    '_',
  };

  String _owner(AstNode node) {
    for (AstNode? parent = node.parent; parent != null;) {
      String? member;
      if (parent is MethodDeclaration) member = parent.name.lexeme;
      if (parent is ConstructorDeclaration) {
        member = parent.name?.lexeme ?? '';
      }
      if (member != null) {
        for (AstNode? up = parent.parent; up != null; up = up.parent) {
          if (up is ClassDeclaration) {
            final type = up.namePart.typeName.lexeme;
            return member.isEmpty ? type : '$type.$member';
          }
        }
        return member;
      }
      if (parent is FunctionDeclaration) return parent.name.lexeme;
      if (parent is ClassDeclaration) return parent.namePart.typeName.lexeme;
      if (parent is VariableDeclaration &&
          parent.parent?.parent is TopLevelVariableDeclaration) {
        return parent.name.lexeme;
      }
      parent = parent.parent;
    }
    return '';
  }

  void _record(AstNode node, String name) =>
      found.add('$path#${_owner(node)}:$name');

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final target = node.target?.toSource();
    if (target == 'DepartedAccountErasure' && _mints.contains(name)) {
      _record(node, 'DepartedAccountErasure.$name');
    } else if (_primitives.contains(name)) {
      _record(node, name);
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final constructor = node.constructorName;
    if (constructor.type.name.lexeme == 'DepartedAccountErasure') {
      _record(node, 'DepartedAccountErasure.${constructor.name?.name ?? ''}');
    }
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    // Tear-offs: `DepartedAccountErasure.explicitSignOut`, `x.wipe`.
    final name = node.identifier.name;
    if (node.prefix.name == 'DepartedAccountErasure' && _mints.contains(name)) {
      _record(node, 'DepartedAccountErasure.$name');
    } else if (_primitives.contains(name) && node.parent is! MethodInvocation) {
      _record(node, name);
    }
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    if (_primitives.contains(node.propertyName.name)) {
      _record(node, node.propertyName.name);
    }
    super.visitPropertyAccess(node);
  }

  @override
  void visitConstructorReference(ConstructorReference node) {
    final constructor = node.constructorName;
    if (constructor.type.name.lexeme == 'DepartedAccountErasure') {
      _record(node, 'DepartedAccountErasure.${constructor.name?.name ?? ''}');
    }
    super.visitConstructorReference(node);
  }
}
