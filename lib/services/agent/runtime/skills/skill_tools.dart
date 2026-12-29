// SPDX-License-Identifier: MIT
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import '../../../../features/agent/domain/skills/skill_operation.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/turn_types.dart';
import '../../trace/agent_tool_fault.dart';
import '../contracts/tool_surface.dart';

/// Kernel executors for the three Hermes skill tools.
class RuntimeSkillCapability implements AgentCapabilityExecutor {
  const RuntimeSkillCapability(this.name, this.repository, this.contexts);

  final String name;
  final SkillRepository repository;
  final RuntimeRunContextRegistry contexts;

  // Executors are recreated by deferred dispatch. Weak turn keys retain the
  // exact catalog that produced a listing without retaining retired runs.
  static final _catalogs = Expando<_SkillToolCatalog>();

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: name,
    description: 'List, read, or manage agent skills.',
    parameters: const {'type': 'object'},
    requiredPermissionCategory: name == 'v2_skill_manage'
        ? AgentPermissionCategory.memoryWrite
        : AgentPermissionCategory.memoryRead,
    purity: name == 'v2_skill_manage'
        ? AgentCapabilityPurity.sideEffecting
        : AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final scope = contexts.lookup(call.run.id);
    if (scope == null) {
      return AgentCapabilityResult.ok({
        'success': false,
        'error': 'Skill turn context is unavailable.',
        'error_type': 'runtime_context_missing',
      });
    }
    final catalog = _catalogs[scope] ??= _SkillToolCatalog(
      scope,
      this.repository,
    );
    final repository = await catalog.repository;
    scope.token.throwIfCancelled();
    if (name == 'v2_skills_list') {
      final category = call.arguments['category'];
      if (category != null && category is! String) {
        return AgentCapabilityResult.ok({
          'success': false,
          'error': 'category must be a string.',
          'error_type': 'invalid_arguments',
        });
      }
      final result = buildSkillsListResult(
        await repository.all(projectId: scope.projectId),
        category: category as String?,
      );
      for (final entry in result['skills']! as List) {
        catalog.names.add((entry as Map)['name'] as String);
      }
      return AgentCapabilityResult.ok(result);
    }
    if (name == 'v2_skill_view') {
      final skillName = call.arguments['name'];
      final filePath = call.arguments['file_path'];
      if (skillName is! String || (filePath != null && filePath is! String)) {
        return AgentCapabilityResult.ok({
          'success': false,
          'error': 'name and file_path must be strings.',
          'error_type': 'invalid_arguments',
        });
      }
      final skill = repository.getPackage(skillName);
      if (skill == null) {
        return AgentCapabilityResult.ok({
          'success': false,
          'error':
              "Skill '$skillName' not found. Use skills_list() to see available skills.",
          'error_type': catalog.missingCode(skillName),
        });
      }
      final result = scope.skillViews.view(
        skill,
        filePath: filePath as String?,
      );
      final listedFiles = result['linked_files'] ?? result['available_files'];
      if (listedFiles is Map) {
        catalog.files
            .putIfAbsent(skill.name, () => {})
            .addAll(
              listedFiles.values.expand(
                (paths) => (paths as List).cast<String>(),
              ),
            );
      }
      if (result['success'] == true) {
        catalog.names.add(skill.name);
        await repository.recordView(skillName);
      }
      return AgentCapabilityResult.ok({
        ...result,
        if (result['success'] != true)
          'error_type': result.containsKey('available_files')
              ? catalog.missingCode(skillName, filePath)
              : 'invalid_arguments',
      });
    }
    try {
      final operations = decodeSkillOperations(call.arguments);
      final result = SkillBatchPlanner().apply(
        operations,
        store: repository,
        ledger: scope.skillLedger,
        actor: scope.skillActor,
        userRequested: scope.userRequestedSkillEdit,
      );
      if (!result.success) {
        var code = _plannerFailure(result);
        final index = result.failedIndex;
        if (code == AgentFaultCode.notFound &&
            index != null &&
            index >= 0 &&
            index < operations.length) {
          final operation = operations[index];
          final path = switch (operation) {
            SkillPatchReplace(:final filePath) => filePath,
            SkillRemoveFile(:final filePath) => filePath,
            _ => null,
          };
          code = catalog.missingCode(
            operation.name,
            repository.getPackage(operation.name) == null ? null : path,
          );
        }
        return AgentCapabilityResult.ok({
          'success': false,
          'error': result.error,
          // The planner owns validation and guards. Its fixed leading verdict
          // distinguishes policy/read admission from invalid edits; names and
          // contents later in the message never become diagnostic tokens.
          'error_type': code,
          if (result.failedIndex != null) 'failed_index': result.failedIndex,
        });
      }
      final committed = await repository.commit(
        result.mutations,
        actor: scope.skillActor,
        reason: scope.kind == TurnKind.review && scope.attended
            ? 'refine'
            : scope.skillActor == SkillActor.backgroundReview
            ? 'background_review'
            : 'skill_manage',
        learningJobId: scope.learningJobId,
        runId: call.run.id,
      );
      return AgentCapabilityResult.ok({
        'success': true,
        'changed': committed.changedNames,
        'versions': committed.versions,
      });
      // log-hygiene: ignore The kernel logs the structured tool failure before returning it to the model.
    } on FormatException catch (error) {
      return AgentCapabilityResult.ok({
        'success': false,
        'error': error.message,
        'error_type': switch (error.message) {
          'Project skills are read-only.' => 'permission_denied',
          'Skill changed since it was loaded. '
              'Retry in a new turn with a fresh skill snapshot.' =>
            AppErrorCode.agentSkillRevisionConflict,
          _ => 'invalid_arguments',
        },
      });
    }
  }

  static String _plannerFailure(SkillBatchResult result) {
    final message = result.error ?? '';
    final prefix = 'operations[${result.failedIndex}] failed: ';
    final verdict = message.startsWith(prefix)
        ? message.substring(prefix.length)
        : message;
    if (verdict.startsWith('Refusing ') ||
        verdict.startsWith('Skill ') &&
            verdict.contains(
              ' is pinned and cannot be deleted by skill_manage.',
            )) {
      return 'permission_denied';
    }
    if (verdict.startsWith('Skill ') &&
            verdict.contains(' not found. Use skills_list()') ||
        verdict.startsWith('File not found: ') ||
        verdict.startsWith('File ') &&
            verdict.contains(' not found in skill ')) {
      return 'not_found';
    }
    if (verdict.contains(' content exceeds the skill file size limit.')) {
      return 'too_large';
    }
    return 'invalid_arguments';
  }
}

/// Advertises the exact Hermes names while binding to kernel-only names.
class RuntimeSkillToolFamily implements RuntimeToolFamily {
  const RuntimeSkillToolFamily();

  @override
  String get familyId => 'skills';

  @override
  Map<String, ToolAdapter> get adapters => const {};

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    for (final name in const ['skills_list', 'skill_view', 'skill_manage'])
      RuntimeToolSpec(
        name: name,
        functionSchema: schemas.functionSchema(name),
        binding: KernelDirectBinding('v2_$name'),
        parallelClass: name == 'skill_manage'
            ? ToolParallelClass.barrier
            : ToolParallelClass.parallelSafe,
        effectClass: name == 'skill_manage'
            ? ToolEffectClass.localWrite
            : ToolEffectClass.readOnly,
        kernelNames: {'v2_$name'},
        familyId: familyId,
      ),
  ];
}

/// Private evidence only; names and paths never enter diagnostic fields.
final class _SkillToolCatalog {
  _SkillToolCatalog(this.scope, this.source) {
    // Frozen structured inputs survive approval continuations. Older prompts
    // have no provenance: prose (including look-alike blocks) proves nothing.
    names.addAll(scope.session.frozenPrompt?.skillIndexNames ?? const []);
  }

  final RuntimeTurnScope scope;
  final SkillRepository source;
  Future<SkillRepository>? _repository;

  Future<SkillRepository> get repository => _repository ??= _snapshot();

  Future<SkillRepository> _snapshot() async {
    try {
      return scope.skillRepository ??
          await Future<SkillRepository>.sync(
            () => source.snapshotForScope(projectId: scope.projectId),
          );
    } catch (error) {
      // The kernel owns reporting. A transient load cannot poison the turn.
      _repository = null;
      rethrow;
    }
  }

  final names = <String>{};
  final files = <String, Set<String>>{};

  String missingCode(String name, [String? path]) =>
      (path == null
          ? names.contains(name)
          : files[name]?.contains(path) == true)
      ? AgentFaultCode.skillCatalogMismatch
      : AgentFaultCode.notFound;
}
