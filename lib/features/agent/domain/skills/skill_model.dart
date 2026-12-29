// SPDX-License-Identifier: MIT
import 'skill_md_codec.dart';

enum SkillFileKind { references, templates, scripts, assets }

enum SkillProvenance { bundled, user, agent, imported }

enum SkillState { active, stale, archived }

class SkillFile {
  const SkillFile({required this.content, required this.kind});
  final String content;
  final SkillFileKind kind;
}

class SkillPackage {
  SkillPackage({
    required this.name,
    required this.frontmatter,
    required this.body,
    this.skillMdSource,
    this.category,
    Map<String, SkillFile> files = const {},
    this.provenance = SkillProvenance.user,
    this.state = SkillState.active,
    this.pinned = false,
    this.viewCount = 0,
    this.useCount = 0,
    this.patchCount = 0,
    this.createdAt,
    this.updatedAt,
    this.lastViewedAt,
    this.lastUsedAt,
    this.lastPatchedAt,
  }) : files = Map.unmodifiable(files) {
    for (final entry in files.entries) {
      final error = validateSkillFilePath(entry.key);
      if (error != null || entry.value.kind != kindForPath(entry.key)) {
        throw SkillMdException(
          error ?? 'Skill file kind does not match its path.',
        );
      }
    }
  }

  factory SkillPackage.fromSkillMd(
    String source, {
    String? category,
    SkillProvenance provenance = SkillProvenance.user,
  }) {
    if (source.length > 100000) {
      throw const SkillMdException(
        'SKILL.md content exceeds 100,000 characters.',
      );
    }
    final doc = const SkillMdCodec().parse(source);
    final name = doc.frontmatter['name'];
    final description = doc.frontmatter['description'];
    if (name is! String || !isValidSkillName(name)) {
      throw const SkillMdException(
        'Invalid skill name. Use lowercase letters, numbers, hyphens, and underscores (max 64).',
      );
    }
    if (description is! String || description.trim().isEmpty) {
      throw const SkillMdException('Skill description is required.');
    }
    if (description.length > 1024) {
      throw const SkillMdException('Description exceeds 1024 characters.');
    }
    if (doc.body.trim().isEmpty) {
      throw const SkillMdException(
        'SKILL.md must have content after the frontmatter (instructions, procedures, etc.).',
      );
    }
    return SkillPackage(
      name: name,
      category: category,
      frontmatter: doc.frontmatter,
      body: doc.body,
      skillMdSource: source,
      provenance: provenance,
    );
  }

  final String name;
  final String? category;
  final Map<String, Object?> frontmatter;
  final String body;
  final String? skillMdSource;
  final Map<String, SkillFile> files;
  final SkillProvenance provenance;
  final SkillState state;
  final bool pinned;
  final int viewCount;
  final int useCount;
  final int patchCount;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final DateTime? lastViewedAt;
  final DateTime? lastUsedAt;
  final DateTime? lastPatchedAt;

  String get description => frontmatter['description']?.toString().trim() ?? '';

  List<String> get tags {
    final metadata = frontmatter['metadata'];
    final hermes = metadata is Map ? metadata['hermes'] : null;
    final raw = hermes is Map
        ? hermes['tags'] ?? frontmatter['tags']
        : frontmatter['tags'];
    if (raw is List) return raw.map((item) => item.toString()).toList();
    if (raw is String) {
      return raw
          .split(',')
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty)
          .toList();
    }
    return const [];
  }

  List<String> get requiresTools {
    final metadata = frontmatter['metadata'];
    final hermes = metadata is Map ? metadata['hermes'] : null;
    final raw = hermes is Map ? hermes['requires_tools'] : null;
    if (raw is List) return raw.map((item) => item.toString()).toList();
    if (raw is String) return [raw];
    return const [];
  }

  String toSkillMd() =>
      skillMdSource ??
      const SkillMdCodec().serialize(SkillMdDocument(frontmatter, body));

  SkillPackage withSkillMd(String source) {
    final parsed = SkillPackage.fromSkillMd(
      source,
      category: category,
      provenance: provenance,
    );
    if (parsed.name != name) {
      throw const SkillMdException('SKILL.md name cannot change during patch.');
    }
    return copyWith(
      frontmatter: parsed.frontmatter,
      body: parsed.body,
      skillMdSource: source,
    );
  }

  SkillPackage copyWith({
    Map<String, Object?>? frontmatter,
    String? body,
    String? skillMdSource,
    Map<String, SkillFile>? files,
    SkillState? state,
    int? viewCount,
    int? useCount,
    int? patchCount,
    DateTime? updatedAt,
    DateTime? createdAt,
    DateTime? lastViewedAt,
    DateTime? lastUsedAt,
    DateTime? lastPatchedAt,
  }) => SkillPackage(
    name: name,
    category: category,
    frontmatter: frontmatter ?? this.frontmatter,
    body: body ?? this.body,
    skillMdSource:
        skillMdSource ??
        (frontmatter != null || body != null ? null : this.skillMdSource),
    files: files ?? this.files,
    provenance: provenance,
    state: state ?? this.state,
    pinned: pinned,
    viewCount: viewCount ?? this.viewCount,
    useCount: useCount ?? this.useCount,
    patchCount: patchCount ?? this.patchCount,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    lastViewedAt: lastViewedAt ?? this.lastViewedAt,
    lastUsedAt: lastUsedAt ?? this.lastUsedAt,
    lastPatchedAt: lastPatchedAt ?? this.lastPatchedAt,
  );

  SkillPackage markViewed(DateTime now) => copyWith(
    viewCount: viewCount + 1,
    useCount: useCount + 1,
    lastViewedAt: now,
    lastUsedAt: now,
  );

  SkillPackage markUsed(DateTime now) =>
      copyWith(useCount: useCount + 1, lastUsedAt: now);

  SkillPackage markPatched(DateTime now) =>
      copyWith(patchCount: patchCount + 1, lastPatchedAt: now, updatedAt: now);
}

bool isValidSkillName(String name) =>
    name.length <= 64 && RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(name);

String? validateSkillFilePath(String path) {
  if (path.isEmpty) return 'file_path is required.';
  if (path.startsWith('/') ||
      path.startsWith('\\') ||
      RegExp(r'^[A-Za-z]:').hasMatch(path) ||
      path.contains('\\')) {
    return "File must be under one of: assets, references, scripts, templates. Got: '$path'";
  }
  final parts = path.split('/');
  if (parts.contains('..')) return "Path traversal ('..') is not allowed.";
  const roots = {'references', 'templates', 'scripts', 'assets'};
  if (!roots.contains(parts.first)) {
    return "File must be under one of: assets, references, scripts, templates. Got: '$path'";
  }
  if (parts.length < 2 || parts.any((part) => part.isEmpty || part == '.')) {
    return "Provide a file path, not just a directory. Example: '${parts.first}/myfile.md'";
  }
  return null;
}

SkillFileKind kindForPath(String path) =>
    SkillFileKind.values.byName(path.split('/').first);
