// SPDX-License-Identifier: MIT
/// Stable widget keys of the runtime v2 Assistant hub, for tests.
abstract final class RuntimeHubKeys {
  /// The whole flag-on hub.
  static const screen = 'runtimeHub.screen';

  /// The tab strip.
  static const tabs = 'runtimeHub.tabs';

  /// The rounded panel that holds the selected tab.
  static const panel = 'runtimeHub.panel';

  /// The identity card on the first tab.
  static const identityCard = 'runtimeHub.identity.card';

  /// "Edit" on the identity card.
  static const identityEdit = 'runtimeHub.identity.edit';

  /// The app safety instruction disclosure row.
  static const safetyInstruction = 'runtimeHub.identity.safety';

  /// "New" personality action.
  static const personalityNew = 'runtimeHub.personality.new';

  /// The "no personality" card.
  static const personalityNone = 'runtimeHub.personality.none';

  /// One personality card.
  static String personality(int id) => 'runtimeHub.personality.$id';

  /// The menu button of one personality card.
  static String personalityMenu(int id) => 'runtimeHub.personality.$id.menu';

  /// The "workflow personas are skills now" note.
  static const retiredNote = 'runtimeHub.personality.retiredNote';

  /// Its "Open Skills" link.
  static const retiredOpenSkills = 'runtimeHub.personality.openSkills';

  /// Skill search field.
  static const skillSearch = 'runtimeHub.skills.search';

  /// One skill filter pill.
  static String skillFilter(String name) => 'runtimeHub.skills.filter.$name';

  /// "Import" action on the skills tab.
  static const skillImport = 'runtimeHub.skills.import';

  /// One skill row.
  static String skill(String name) => 'runtimeHub.skills.row.$name';

  /// Skill detail page.
  static const skillDetail = 'runtimeHub.skill.detail';

  /// Pin or unpin on the detail page.
  static const skillPin = 'runtimeHub.skill.pin';

  /// Adopt on the detail page.
  static const skillAdopt = 'runtimeHub.skill.adopt';

  /// Export on the detail page.
  static const skillExport = 'runtimeHub.skill.export';

  /// Archive or restore on the detail page.
  static const skillArchive = 'runtimeHub.skill.archive';

  /// Undo last change on the detail page.
  static const skillUndo = 'runtimeHub.skill.undo';

  /// One version row in the history.
  static String skillVersion(int number) => 'runtimeHub.skill.version.$number';

  /// "Restore this version" in the version sheet.
  static const skillVersionRestore = 'runtimeHub.skill.version.restore';

  /// One support file row.
  static String skillFile(String path) => 'runtimeHub.skill.file.$path';

  /// Import option: file.
  static const importFile = 'runtimeHub.import.file';

  /// Import option: folder.
  static const importFolder = 'runtimeHub.import.folder';

  /// Import option: address.
  static const importUrl = 'runtimeHub.import.url';

  /// Address field of the URL import.
  static const importUrlField = 'runtimeHub.import.url.field';

  /// Confirm button of the import preview.
  static const importConfirm = 'runtimeHub.import.confirm';

  /// One memory store section (`memory` or `user`).
  static String store(String target) => 'runtimeHub.memory.store.$target';

  /// Budget bar of one store.
  static String budget(String target) => 'runtimeHub.memory.budget.$target';

  /// "Add" on one store.
  static String storeAdd(String target) => 'runtimeHub.memory.add.$target';

  /// One entry row.
  static String entry(String target, int index) =>
      'runtimeHub.memory.entry.$target.$index';

  /// Edit button of one entry.
  static String entryEdit(String target, int index) =>
      'runtimeHub.memory.entry.$target.$index.edit';

  /// Remove button of one entry.
  static String entryRemove(String target, int index) =>
      'runtimeHub.memory.entry.$target.$index.remove';

  /// Text field of the entry editor.
  static const entryField = 'runtimeHub.memory.editor.field';

  /// Save button of the entry editor.
  static const entrySave = 'runtimeHub.memory.editor.save';

  /// The pending proposals block.
  static const pending = 'runtimeHub.memory.pending';

  /// Approve on one proposal.
  static String proposalApprove(String job, int index) =>
      'runtimeHub.memory.pending.$job.$index.approve';

  /// Discard on one proposal.
  static String proposalDiscard(String job, int index) =>
      'runtimeHub.memory.pending.$job.$index.discard';

  /// The archived facts block.
  static const archive = 'runtimeHub.memory.archive';

  /// The menu of the archived facts block ("Delete old memories").
  static const archiveMenu = 'runtimeHub.memory.archive.menu';

  /// One archived fact.
  static String archived(int index) => 'runtimeHub.memory.archive.$index';

  /// "Add to memory" on one archived fact.
  static String archivedAdd(int index) =>
      'runtimeHub.memory.archive.$index.add';

  /// The menu of one archived fact (add to profile instead, or delete).
  static String archivedMenu(int index) =>
      'runtimeHub.memory.archive.$index.menu';

  /// "Show all" of the archive list.
  static const archiveShowAll = 'runtimeHub.memory.archive.showAll';
}
