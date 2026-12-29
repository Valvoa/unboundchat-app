// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';
import 'migration_v02.dart';
import 'migration_v03.dart';
import 'migration_v04.dart';
import 'migration_v05.dart';
import 'migration_v06.dart';
import 'migration_v07.dart';
import 'migration_v08.dart';
import 'migration_v09.dart';
import 'migration_v10.dart';
import 'migration_v11.dart';
import 'migration_v12.dart';
import 'migration_v13.dart';
import 'migration_v14.dart';
import 'migration_v15.dart';
import 'migration_v16.dart';
import 'migration_v17.dart';
import 'migration_v18.dart';
import 'migration_v19.dart';
import 'migration_v20.dart';
import 'migration_v21.dart';
import 'migration_v22.dart';
import 'migration_v23.dart';
import 'migration_v24.dart';
import 'migration_v25.dart';
import 'migration_v26.dart';
import 'migration_v27.dart';
import 'migration_v28.dart';
import 'migration_v29.dart';
import 'migration_v30.dart';
import 'migration_v31.dart';
import 'migration_v32.dart';
import 'migration_v33.dart';
import 'migration_v34.dart';
import 'migration_v35.dart';
import 'migration_v36.dart';
import 'migration_v37.dart';
import 'migration_v38.dart';
import 'migration_v39.dart';
import 'migration_v40.dart';
import 'migration_v41.dart';
import 'migration_v42.dart';
import 'migration_v43.dart';
import 'migration_v44.dart';
import 'migration_v45.dart';
import 'migration_v46.dart';
import 'migration_v47.dart';
import 'migration_v48.dart';
import 'migration_v49.dart';
import 'migration_v50.dart';
import 'migration_v51.dart';
import 'migration_v52.dart';
import 'migration_v53.dart';
import 'migration_v54.dart';
import 'migration_v55.dart';
import 'migration_v56.dart';
import 'migration_v57.dart';
import 'migration_v58.dart';
import 'migration_v59.dart';
import 'migration_v60.dart';
import 'migration_v61.dart';
import 'migration_v62.dart';
import 'migration_v63.dart';
import 'migration_v64.dart';
import 'migration_v65.dart';
import 'migration_v66.dart';
import 'migration_v67.dart';
import 'migration_v68.dart';
import 'migration_v69.dart';
import 'migration_v70.dart';
import 'migration_v71.dart';
import 'migration_v72.dart';
import 'migration_v73.dart';
import 'migration_v74.dart';

Future<void> runMigrationSteps(
  Migrator m,
  AppDatabase db,
  int from, {
  bool emitSuccessEvent = true,
}) async {
  const to = AppDatabase.currentSchemaVersion;
  final firstStep = from < to ? from + 1 : to;
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationStarted,
    fields: migrationBoundaryFields(
      fromVersion: from,
      toVersion: to,
      step: firstStep,
    ),
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 2,
    migrate: () async {
      if (from < 2) await migrateToV2(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 3,
    migrate: () async {
      if (from < 3) await migrateToV3(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 4,
    migrate: () async {
      if (from < 4) await migrateToV4(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 5,
    migrate: () async {
      if (from < 5) await migrateToV5(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 6,
    migrate: () async {
      if (from < 6) await migrateToV6(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 7,
    migrate: () async {
      if (from < 7) await migrateToV7(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 8,
    migrate: () async {
      if (from < 8) await migrateToV8(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 9,
    migrate: () async {
      if (from < 9) await migrateToV9(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 10,
    migrate: () async {
      if (from < 10) await migrateToV10(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 11,
    migrate: () async {
      if (from < 11) await migrateToV11(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 12,
    migrate: () async {
      if (from < 12) await migrateToV12(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 13,
    migrate: () async {
      if (from < 13) await migrateToV13(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 14,
    migrate: () async {
      if (from < 14) await migrateToV14(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 15,
    migrate: () async {
      if (from < 15) await migrateToV15(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 16,
    migrate: () async {
      if (from < 16) await migrateToV16(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 17,
    migrate: () async {
      if (from < 17) await migrateToV17(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 18,
    migrate: () async {
      if (from < 18) await migrateToV18(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 19,
    migrate: () async {
      if (from < 19) await migrateToV19(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 20,
    migrate: () async {
      if (from < 20) await migrateToV20(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 21,
    migrate: () async {
      if (from < 21) await migrateToV21(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 22,
    migrate: () async {
      if (from < 22) await migrateToV22(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 23,
    migrate: () async {
      if (from < 23) await migrateToV23(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 24,
    migrate: () async {
      if (from < 24) await migrateToV24(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 25,
    migrate: () async {
      if (from < 25) await migrateToV25(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 26,
    migrate: () async {
      if (from < 26) await migrateToV26(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 27,
    migrate: () async {
      if (from < 27) await migrateToV27(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 28,
    migrate: () async {
      if (from < 28) await migrateToV28(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 29,
    migrate: () async {
      if (from < 29) await migrateToV29(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 30,
    migrate: () async {
      if (from < 30) await migrateToV30(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 31,
    migrate: () async {
      if (from < 31) await migrateToV31(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 32,
    migrate: () async {
      if (from < 32) await migrateToV32(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 33,
    migrate: () async {
      if (from < 33) await migrateToV33(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 34,
    migrate: () async {
      if (from < 34) await migrateToV34(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 35,
    migrate: () async {
      if (from < 35) await migrateToV35(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 36,
    migrate: () async {
      if (from < 36) await migrateToV36(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 37,
    migrate: () async {
      if (from < 37) await migrateToV37(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 38,
    migrate: () async {
      if (from < 38) await migrateToV38(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 39,
    migrate: () async {
      if (from < 39) await migrateToV39(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 40,
    migrate: () async {
      if (from < 40) await migrateToV40(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 41,
    migrate: () async {
      if (from < 41) await migrateToV41(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 42,
    migrate: () async {
      if (from < 42) await migrateToV42(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 43,
    migrate: () async {
      if (from < 43) await migrateToV43(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 44,
    migrate: () async {
      if (from < 44) await migrateToV44(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 45,
    migrate: () async {
      if (from < 45) await migrateToV45(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 46,
    migrate: () async {
      if (from < 46) await migrateToV46(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 47,
    migrate: () async {
      if (from < 47) await migrateToV47(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 48,
    migrate: () async {
      if (from < 48) await migrateToV48(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 49,
    migrate: () async {
      if (from < 49) await migrateToV49(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 50,
    migrate: () async {
      if (from < 50) await migrateToV50(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 51,
    migrate: () async {
      if (from < 51) await migrateToV51(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 52,
    migrate: () async {
      if (from < 52) await migrateToV52(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 53,
    migrate: () async {
      if (from < 53) await migrateToV53(m, db);
    },
  );
  await _runMigrationStep(
    from: from,
    targetVersion: 54,
    migrate: () async {
      if (from < 54) await migrateToV54(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 55,
    migrate: () async {
      if (from < 55) await migrateToV55(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 56,
    migrate: () async {
      if (from < 56) await migrateToV56(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 57,
    migrate: () async {
      if (from < 57) await migrateToV57(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 58,
    migrate: () async {
      if (from < 58) await migrateToV58(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 59,
    migrate: () async {
      if (from < 59) await migrateToV59(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 60,
    migrate: () async {
      if (from < 60) await migrateToV60(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 61,
    migrate: () async {
      if (from < 61) await migrateToV61(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 62,
    migrate: () async {
      if (from < 62) await migrateToV62(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 63,
    migrate: () async {
      if (from < 63) await migrateToV63(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 64,
    migrate: () async {
      if (from < 64) await migrateToV64(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 65,
    migrate: () async {
      if (from < 65) await migrateToV65(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 66,
    migrate: () async {
      if (from < 66) await migrateToV66(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 67,
    migrate: () async {
      if (from < 67) await migrateToV67(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 68,
    migrate: () async {
      if (from < 68) await migrateToV68(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 69,
    migrate: () async {
      if (from < 69) await migrateToV69(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 70,
    migrate: () async {
      if (from < 70) await migrateToV70(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 71,
    migrate: () async {
      if (from < 71) await migrateToV71(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 72,
    migrate: () async {
      if (from < 72) await migrateToV72(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 73,
    migrate: () async {
      if (from < 73) await migrateToV73(m, db);
    },
  );

  await _runMigrationStep(
    from: from,
    targetVersion: 74,
    migrate: () async {
      if (from < 74) await migrateToV74(m, db);
    },
  );

  if (emitSuccessEvent) {
    AppLogger.instance.event(
      LogEvents.storageSchemaMigrationOk,
      fields: migrationBoundaryFields(
        fromVersion: from,
        toVersion: to,
        step: to,
      ),
    );
  }
}

Future<void> _runMigrationStep({
  required int from,
  required int targetVersion,
  required Future<void> Function() migrate,
}) async {
  if (from >= targetVersion) return;
  try {
    await migrate();
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.storageSchemaMigrationStepFailed,
      fields: migrationBoundaryFields(
        fromVersion: from,
        toVersion: targetVersion,
        step: targetVersion,
        error: error,
      ),
      error: error,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}
