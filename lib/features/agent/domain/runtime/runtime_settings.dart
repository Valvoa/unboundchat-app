// SPDX-License-Identifier: MIT
class AgentRuntimeSettings {
  const AgentRuntimeSettings({
    this.memoryEnabled = true,
    this.userProfileEnabled = true,
    this.backgroundLearningEnabled = true,
    this.curatorLlmPassEnabled = false,
  });
  final bool memoryEnabled;
  final bool userProfileEnabled;
  final bool backgroundLearningEnabled;
  final bool curatorLlmPassEnabled;
  AgentRuntimeSettings copyWith({
    bool? memoryEnabled,
    bool? userProfileEnabled,
    bool? backgroundLearningEnabled,
    bool? curatorLlmPassEnabled,
  }) => AgentRuntimeSettings(
    memoryEnabled: memoryEnabled ?? this.memoryEnabled,
    userProfileEnabled: userProfileEnabled ?? this.userProfileEnabled,
    backgroundLearningEnabled:
        backgroundLearningEnabled ?? this.backgroundLearningEnabled,
    curatorLlmPassEnabled: curatorLlmPassEnabled ?? this.curatorLlmPassEnabled,
  );
  Map<String, Object?> toJson() => {
    'memoryEnabled': memoryEnabled,
    'userProfileEnabled': userProfileEnabled,
    'backgroundLearningEnabled': backgroundLearningEnabled,
    'curatorLlmPassEnabled': curatorLlmPassEnabled,
  };
  factory AgentRuntimeSettings.fromJson(Map<String, Object?> json) =>
      AgentRuntimeSettings(
        memoryEnabled: json['memoryEnabled'] as bool? ?? true,
        userProfileEnabled: json['userProfileEnabled'] as bool? ?? true,
        backgroundLearningEnabled:
            json['backgroundLearningEnabled'] as bool? ?? true,
        curatorLlmPassEnabled: json['curatorLlmPassEnabled'] as bool? ?? false,
      );
}
