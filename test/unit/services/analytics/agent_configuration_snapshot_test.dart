// SPDX-License-Identifier: MIT
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import '../../../helpers/mock_services.dart';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_browser_controls_provider.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/services/analytics/agent_configuration_snapshot.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('snapshot flags query existence and exclude inactive configuration', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final mcp = McpServerRepository(
      Future.value(prefs),
      MockSecureStorageService(),
      const LocalDataIdentity.guest(),
    );
    var sites = <String>[];
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        mcpServerRepositoryProvider.overrideWithValue(mcp),
        agentBrowserSignedInSitesProvider.overrideWith((ref) async => sites),
      ],
    );
    addTearDown(container.dispose);
    final empty = await agentConfigurationSnapshot(container);
    expect(empty, hasLength(9));
    expect(empty.values, everyElement(false));
    await db.customStatement(
      "INSERT INTO ssh_targets(id,label,host,port,username,authentication,host_key_type,host_key_fingerprint,updated_at) VALUES('id','SYNTHETIC_PRIVATE','private.invalid',22,'private','key','ssh','fingerprint',0)",
    );
    await db.customStatement(
      "INSERT INTO connector_accounts(account_uuid,provider,provider_account_id_hash,status) VALUES('id','gmail','private','connected')",
    );
    await db.customStatement(
      "INSERT INTO agent_schedule_jobs(job_uuid,prompt,schedule_expr,schedule_kind,time_zone) VALUES('00000000-0000-0000-0000-000000000000','SYNTHETIC_PRIVATE','1h','interval','UTC')",
    );
    await db.customStatement(
      "INSERT INTO agent_skills(name,description,frontmatter_json,body,provenance,content_hash,created_by,updated_by) VALUES('private','private','{}','SYNTHETIC_PRIVATE','user','0000000000000000000000000000000000000000000000000000000000000000','user','user')",
    );
    await db.customStatement(
      "INSERT INTO agent_memories(memory_uuid,type,title,summary,scope) VALUES('id','memory','private','SYNTHETIC_PRIVATE','global')",
    );
    await db.customStatement(
      "INSERT INTO tasks(task_uuid,title) VALUES('00000000-0000-0000-0000-000000000000','SYNTHETIC_PRIVATE')",
    );
    await db.customStatement(
      "INSERT INTO projects(name) VALUES('SYNTHETIC_PRIVATE')",
    );
    await mcp.addServer(
      name: 'SYNTHETIC_PRIVATE',
      url: Uri.parse('https://private.invalid'),
    );
    sites = ['private.invalid'];
    container.invalidate(agentBrowserSignedInSitesProvider);
    final configured = await agentConfigurationSnapshot(container);
    expect(configured.values, everyElement(true));
    expect(jsonEncode(configured), isNot(contains('SYNTHETIC_PRIVATE')));
    expect(jsonEncode(configured), isNot(contains('private.invalid')));
    // A tombstone can retain its active state and user provenance after sync.
    await db.customStatement('UPDATE agent_skills SET is_deleted=1');
    final deletedOnly = await agentConfigurationSnapshot(container);
    expect(deletedOnly['userSkillsPresent'], false);
    await db.customStatement('UPDATE agent_skills SET is_deleted=0');
    await db.customStatement(
      "UPDATE connector_accounts SET status='auth_required'",
    );
    await db.customStatement('UPDATE agent_schedule_jobs SET paused=1');
    await db.customStatement("UPDATE agent_skills SET bundled_key='builtin'");
    await db.customStatement("UPDATE agent_memories SET status='archived'");
    await db.customStatement("UPDATE tasks SET status='done'");
    await db.customStatement('UPDATE projects SET is_deleted=1');
    final inactive = await agentConfigurationSnapshot(container);
    for (final name in [
      'googleConnectorLinked',
      'schedulesActive',
      'userSkillsPresent',
      'memoryNotesPresent',
      'tasksOpen',
      'projectsPresent',
    ]) {
      expect(inactive[name], false, reason: name);
    }
  });
}
