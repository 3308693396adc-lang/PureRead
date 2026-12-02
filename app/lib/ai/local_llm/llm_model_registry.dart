import 'package:flutter/foundation.dart';

/// Built-in model identifiers.
/// [deepseekCloudModelId] is preserved for backward compatibility with legacy
/// settings, custom OpenAI-compatible endpoints, and historical DB records.
const String deepseekCloudModelId = 'deepseek_cloud';
const String deepseekFlashCloudModelId = 'deepseek_flash';
const String deepseekV4ProCloudModelId = 'deepseek_v4_pro';
const String customCloudModelIdPrefix = 'custom_cloud:';
const String qwen306bLocalModelId = 'qwen3_0_6b_local';
const String qwen34bLocalModelId = 'qwen3_4b_local';

/// 退役的旧版官方预设 ID（仅用于兼容读取历史 settings JSON / 数据库记录）。
const String _legacyDeepseekChatCloudModelId = 'deepseek_chat';
const String _legacyDeepseekReasonerCloudModelId = 'deepseek_reasoner';

enum LlmProviderKind {
  cloudDeepSeek,
  localLlamaCpp,
}

/// Official cloud model preset descriptor (transparent model ID + friendly label).
@immutable
class CloudModelPreset {
  const CloudModelPreset({
    required this.id,
    required this.apiModelName,
    required this.displayName,
    required this.subtitle,
    required this.badge,
  });

  final String id;
  final String apiModelName;
  final String displayName;
  final String subtitle;
  final String badge;
}

/// Structured specification for a cloud or local LLM option.
/// Designed so additional fine-tuned Qwen variants can be appended cleanly
/// without changing UI or routing code.
@immutable
class LlmModelSpec {
  const LlmModelSpec({
    required this.id,
    required this.displayName,
    required this.shortBadge,
    required this.providerKind,
    required this.description,
    this.fileName = '',
    this.expectedBytes = 0,
    this.expectedSha256 = '',
    this.primaryUrl = '',
    this.fallbackUrls = const [],
    this.requiresNoThinkDirective = false,
    this.defaultContextSize = 4096,
    this.recommendedRamGb = 0,
  });

  final String id;
  final String displayName;
  final String shortBadge;
  final LlmProviderKind providerKind;
  final String description;

  /// Local GGUF file name under the app's external/support `models/` directory.
  final String fileName;

  /// Exact byte length of the GGUF artifact (verified after download).
  final int expectedBytes;

  /// Optional lowercase hex SHA-256 checksum for integrity verification.
  final String expectedSha256;

  /// Primary direct download URL (ModelScope China CDN, no proxy required).
  final String primaryUrl;

  /// Fallback direct download URLs (e.g. hf-mirror.com) used automatically
  /// when the primary source fails.
  final List<String> fallbackUrls;

  /// Whether this model has hybrid thinking that must be explicitly disabled
  /// via `/no_think` + prefilled empty `<think></think>` block.
  final bool requiresNoThinkDirective;

  /// Default KV-cache context length (`n_ctx`).
  final int defaultContextSize;

  /// Advisory device RAM hint in GB for UI display.
  final int recommendedRamGb;

  bool get isLocal => providerKind == LlmProviderKind.localLlamaCpp;
  bool get isCloud => providerKind == LlmProviderKind.cloudDeepSeek;

  List<String> get allDownloadUrls => [
    if (primaryUrl.isNotEmpty) primaryUrl,
    ...fallbackUrls.where((u) => u.isNotEmpty),
  ];

  String get sizeLabel {
    if (expectedBytes <= 0) return '云端';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    if (expectedBytes >= gb) {
      return '${(expectedBytes / gb).toStringAsFixed(2)} GB';
    }
    return '${(expectedBytes / mb).round()} MB';
  }
}

/// Active resolved model descriptor used for routing and provenance tagging.
@immutable
class ResolvedLlmModel {
  const ResolvedLlmModel({
    required this.id,
    required this.label,
    required this.spec,
    this.cloudApiModelName = '',
    this.subtitle = '',
    this.badge = '',
  });

  final String id;
  final String label;
  final LlmModelSpec spec;
  final String cloudApiModelName;
  final String subtitle;
  final String badge;

  bool get isLocal => spec.isLocal;
  bool get isCloud => spec.isCloud;
}

/// Registry containing strictly 1 cloud channel (DeepSeek / OpenAI-compatible) +
/// 2 on-demand local Qwen GGUF models. No Gemma models and no placeholder slots.
abstract final class LlmModelRegistry {
  static const String officialDeepSeekBaseUrl = 'https://api.deepseek.com/v1';
  static const String defaultCloudModelName = 'deepseek-flash';

  /// DeepSeek 官方已正式退役的旧版模型集合（不可再作为官方主力选项，用于识别并引导老用户平滑升级）。
  static const Set<String> legacyRetiredDeepSeekModels = {
    'deepseek-chat',
    'deepseek-reasoner',
  };

  static const Set<String> _legacyRetiredOfficialIds = {
    _legacyDeepseekChatCloudModelId,
    _legacyDeepseekReasonerCloudModelId,
  };

  static const CloudModelPreset deepSeekFlashPreset = CloudModelPreset(
    id: deepseekFlashCloudModelId,
    apiModelName: 'deepseek-flash',
    displayName: 'DeepSeek Flash',
    subtitle: 'deepseek-flash · V4.1-Flash-1017 · 支持识图',
    badge: '主力',
  );

  static const CloudModelPreset deepSeekV4ProPreset = CloudModelPreset(
    id: deepseekV4ProCloudModelId,
    apiModelName: 'deepseek-v4-pro',
    displayName: 'DeepSeek V4 Pro',
    subtitle: 'deepseek-v4-pro · V4-Pro-0813 · 深度推理',
    badge: '旗舰',
  );

  static const List<CloudModelPreset> officialDeepSeekPresets = [
    deepSeekFlashPreset,
    deepSeekV4ProPreset,
  ];

  static const LlmModelSpec deepSeekCloud = LlmModelSpec(
    id: deepseekCloudModelId,
    displayName: 'DeepSeek',
    shortBadge: '云端',
    providerKind: LlmProviderKind.cloudDeepSeek,
    description: '云端模型',
  );

  /// Verified 200 OK / 206 Partial Content via ModelScope CN CDN & hf-mirror.
  static const LlmModelSpec qwen306bLocal = LlmModelSpec(
    id: qwen306bLocalModelId,
    displayName: 'Qwen3 0.6B',
    shortBadge: '轻量',
    providerKind: LlmProviderKind.localLlamaCpp,
    description: '轻量离线，响应快',
    fileName: 'Qwen3-0.6B-Q8_0.gguf',
    expectedBytes: 639446688,
    expectedSha256:
        '9465e63a22add5354d9bb4b99e90117043c7124007664907259bd16d043bb031',
    primaryUrl:
        'https://www.modelscope.cn/api/v1/models/Qwen/Qwen3-0.6B-GGUF/repo?Revision=master&FilePath=Qwen3-0.6B-Q8_0.gguf',
    fallbackUrls: [
      'https://hf-mirror.com/Qwen/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf',
    ],
    requiresNoThinkDirective: true,
    defaultContextSize: 4096,
    recommendedRamGb: 4,
  );

  /// Verified 200 OK / 206 Partial Content via ModelScope CN CDN & hf-mirror.
  /// Native non-thinking Instruct-2507 release for fast direct output.
  static const LlmModelSpec qwen34bLocal = LlmModelSpec(
    id: qwen34bLocalModelId,
    displayName: 'Qwen3 4B',
    shortBadge: '主力',
    providerKind: LlmProviderKind.localLlamaCpp,
    description: '主力离线，质量更高（建议 12G+ 内存）',
    fileName: 'Qwen3-4B-Instruct-2507-Q4_K_M.gguf',
    expectedBytes: 2497281120,
    expectedSha256:
        '3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597',
    primaryUrl:
        'https://www.modelscope.cn/api/v1/models/unsloth/Qwen3-4B-Instruct-2507-GGUF/repo?Revision=master&FilePath=Qwen3-4B-Instruct-2507-Q4_K_M.gguf',
    fallbackUrls: [
      'https://hf-mirror.com/unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/main/Qwen3-4B-Instruct-2507-Q4_K_M.gguf',
    ],
    requiresNoThinkDirective: false,
    defaultContextSize: 4096,
    recommendedRamGb: 12,
  );

  static const List<LlmModelSpec> all = [
    deepSeekCloud,
    qwen306bLocal,
    qwen34bLocal,
  ];

  static const List<LlmModelSpec> localModels = [
    qwen306bLocal,
    qwen34bLocal,
  ];

  static LlmModelSpec? byId(String? id) {
    if (id == null || id.trim().isEmpty) return null;
    final clean = id.trim();
    for (final spec in all) {
      if (spec.id == clean) return spec;
    }
    return null;
  }

  static bool isLocalId(String? id) => byId(id)?.isLocal ?? false;

  /// 判断 API 地址是否为 DeepSeek 官方端点（空地址默认指向官方端点）。
  static bool isOfficialDeepSeekBaseUrl(String baseUrl) {
    final clean = baseUrl.trim();
    if (clean.isEmpty) return true;
    final normalized = clean.contains('://') ? clean : 'https://$clean';
    final uri = Uri.tryParse(normalized);
    final host = (uri?.host ?? '').trim().toLowerCase();
    if (host.isEmpty) return false;
    return host == 'deepseek.com' || host.endsWith('.deepseek.com');
  }

  /// 提取 API 地址的主机名用于透明展示（不含路径或凭据）。
  static String extractBaseUrlHost(String baseUrl) {
    final clean = baseUrl.trim();
    if (clean.isEmpty) return 'api.deepseek.com';
    final normalized = clean.contains('://') ? clean : 'https://$clean';
    final uri = Uri.tryParse(normalized);
    final host = (uri?.host ?? '').trim();
    if (host.isNotEmpty) {
      return uri != null && uri.hasPort ? '$host:${uri.port}' : host;
    }
    return clean;
  }

  static CloudModelPreset? officialPresetByApiName(String? modelName) {
    final clean = (modelName ?? '').trim().toLowerCase();
    if (clean.isEmpty) return null;
    for (final preset in officialDeepSeekPresets) {
      if (preset.apiModelName.toLowerCase() == clean) return preset;
    }
    return null;
  }

  static CloudModelPreset? officialPresetById(String? id) {
    final clean = (id ?? '').trim();
    if (clean.isEmpty) return null;
    for (final preset in officialDeepSeekPresets) {
      if (preset.id == clean) return preset;
    }
    return null;
  }

  /// 判断模型名（或历史旧预设 ID）是否为 DeepSeek 官方已正式退役的模型。
  static bool isLegacyRetiredDeepSeekModel(String? modelName) {
    final clean = (modelName ?? '').trim().toLowerCase();
    if (clean.isEmpty) return false;
    return legacyRetiredDeepSeekModels.contains(clean) ||
        _legacyRetiredOfficialIds.contains(clean);
  }

  /// 只要模型名属于内置官方现役预设（`deepseek-flash` / `deepseek-v4-pro`），
  /// 或存在于官方接口动态拉取到的 [fetchedOfficialModels] 中（且不在官方已退役集合内），
  /// 即视为合法官方模型。
  static bool isValidOfficialDeepSeekModel(
    String? modelName, {
    List<String> fetchedOfficialModels = const [],
  }) {
    final clean = (modelName ?? '').trim();
    if (clean.isEmpty || isLegacyRetiredDeepSeekModel(clean)) return false;
    if (officialPresetByApiName(clean) != null) return true;
    final lower = clean.toLowerCase();
    for (final item in fetchedOfficialModels) {
      final candidate = item.trim();
      if (candidate.isEmpty || isLegacyRetiredDeepSeekModel(candidate)) {
        continue;
      }
      if (candidate.toLowerCase() == lower) return true;
    }
    return false;
  }

  /// 将官方模型 API 名称映射为内部路由/切换 ID：
  /// - 命中内置现役预设返回对应预设 ID（`deepseek_flash` / `deepseek_v4_pro`）；
  /// - 官方接口动态拉取到的新增扩展模型（如未来的 `deepseek-v5`）返回 `custom_cloud:<apiModelName>`。
  static String officialCloudModelIdFor(String apiModelName) {
    final clean = apiModelName.trim();
    if (clean.isEmpty) return deepseekFlashCloudModelId;
    final preset = officialPresetByApiName(clean);
    if (preset != null) return preset.id;
    return customCloudModelIdFor(clean);
  }

  static bool isCustomCloudModelId(String? modelId) {
    final clean = (modelId ?? '').trim();
    return clean.startsWith(customCloudModelIdPrefix) &&
        clean.length > customCloudModelIdPrefix.length;
  }

  static String customCloudModelIdFor(String apiModelName) =>
      '$customCloudModelIdPrefix${apiModelName.trim()}';

  static String? parseCustomCloudModelName(String? modelId) {
    if (!isCustomCloudModelId(modelId)) return null;
    final name = modelId!.trim().substring(customCloudModelIdPrefix.length).trim();
    return name.isEmpty ? null : name;
  }

  /// 将内部模型 ID 与已配置的云端模型名解析为实际发给云端 API 的 `model` 字段。
  static String resolveCloudApiModelName(
    String? modelId, {
    String? configuredModelName,
  }) {
    final idPreset = officialPresetById(modelId);
    if (idPreset != null) return idPreset.apiModelName;

    final customName = parseCustomCloudModelName(modelId);
    if (customName != null && customName.isNotEmpty) return customName;

    final configured = (configuredModelName ?? '').trim();
    if (configured.isNotEmpty) return configured;
    return defaultCloudModelName;
  }

  /// 透明的模型展示名（用于主页切换胶囊、对话气泡与章节知识点溯源标签）：
  /// - 本地模型 -> `Qwen3 0.6B` / `Qwen3 4B`；
  /// - 官方现役 DeepSeek V4 预设 -> `DeepSeek Flash` / `DeepSeek V4 Pro`；
  /// - 退役旧版 `deepseek-chat` / `deepseek-reasoner` 及其他自定义/官方扩展新模型
  ///   一律透明原样展示真实名称，绝不伪装或隐藏成模糊的 `"DeepSeek"`。
  static String displayLabelFor(
    String? modelId, {
    String? cloudModelName,
    String? fallbackLabel,
  }) {
    final spec = byId(modelId);
    if (spec != null && spec.isLocal) {
      return spec.displayName;
    }

    final idPreset = officialPresetById(modelId);
    if (idPreset != null) {
      return idPreset.displayName;
    }

    final customFromId = parseCustomCloudModelName(modelId);
    if (customFromId != null) {
      final preset = officialPresetByApiName(customFromId);
      if (preset != null) return preset.displayName;
      return customFromId;
    }

    final cleanId = (modelId ?? '').trim();
    if (cleanId == _legacyDeepseekChatCloudModelId) {
      return 'deepseek-chat';
    }
    if (cleanId == _legacyDeepseekReasonerCloudModelId) {
      return 'deepseek-reasoner';
    }

    final cloud = (cloudModelName ?? '').trim();
    if (cleanId.isEmpty || cleanId == deepseekCloudModelId) {
      if (cloud.isNotEmpty) {
        final preset = officialPresetByApiName(cloud);
        if (preset != null) return preset.displayName;
        return cloud;
      }
      final fallback = (fallbackLabel ?? '').trim();
      if (fallback.isNotEmpty) return fallback;
      return deepSeekCloud.displayName;
    }

    final presetByRaw = officialPresetByApiName(cleanId);
    if (presetByRaw != null) {
      return presetByRaw.displayName;
    }

    final fallback = (fallbackLabel ?? '').trim();
    if (fallback.isNotEmpty) return fallback;
    return cleanId;
  }

  /// Returns strictly the models ready for daily quick-switching in AI Assistant
  /// and Knowledge Base:
  /// - Official DeepSeek endpoint (`hasCloudApiKey == true`): exposes official
  ///   V4 presets (`DeepSeek Flash` / `DeepSeek V4 Pro`) plus any newly fetched
  ///   non-retired official models passed via [customCloudModels].
  /// - Custom OpenAI-compatible endpoint (`hasCloudApiKey == true`): exposes the
  ///   configured custom model (under [deepseekCloudModelId]) plus any additional
  ///   remote/saved custom models (`custom_cloud:<modelName>`).
  /// - Local Qwen models ONLY when fully downloaded (`downloadedLocalIds`).
  static List<ResolvedLlmModel> availableForQuickSwitch({
    required bool hasCloudApiKey,
    required Set<String> downloadedLocalIds,
    String? cloudModelName,
    String cloudBaseUrl = officialDeepSeekBaseUrl,
    List<String> customCloudModels = const [],
  }) {
    final items = <ResolvedLlmModel>[];
    if (hasCloudApiKey) {
      if (isOfficialDeepSeekBaseUrl(cloudBaseUrl)) {
        final seenOfficialLower = <String>{};
        for (final preset in officialDeepSeekPresets) {
          seenOfficialLower.add(preset.apiModelName.toLowerCase());
          items.add(
            ResolvedLlmModel(
              id: preset.id,
              label: preset.displayName,
              spec: deepSeekCloud,
              cloudApiModelName: preset.apiModelName,
              subtitle: preset.subtitle,
              badge: preset.badge,
            ),
          );
        }
        // 将官方 `/models` 动态拉取到的非退役新增模型合并纳入快捷切换列表
        for (final raw in customCloudModels) {
          final clean = raw.trim();
          if (clean.isEmpty || isLegacyRetiredDeepSeekModel(clean)) continue;
          if (!seenOfficialLower.add(clean.toLowerCase())) continue;
          items.add(
            ResolvedLlmModel(
              id: officialCloudModelIdFor(clean),
              label: clean,
              spec: deepSeekCloud,
              cloudApiModelName: clean,
              subtitle: 'DeepSeek 官方新增模型',
              badge: '官方',
            ),
          );
        }
      } else {
        final configured = (cloudModelName ?? '').trim();
        final currentApiModel = configured.isNotEmpty
            ? configured
            : defaultCloudModelName;
        final host = extractBaseUrlHost(cloudBaseUrl);
        items.add(
          ResolvedLlmModel(
            id: deepseekCloudModelId,
            label: currentApiModel,
            spec: deepSeekCloud,
            cloudApiModelName: currentApiModel,
            subtitle: host.isNotEmpty ? host : '自定义接口',
            badge: '自定义',
          ),
        );

        final seen = <String>{currentApiModel};
        for (final raw in customCloudModels) {
          final clean = raw.trim();
          if (clean.isEmpty || !seen.add(clean)) continue;
          items.add(
            ResolvedLlmModel(
              id: customCloudModelIdFor(clean),
              label: clean,
              spec: deepSeekCloud,
              cloudApiModelName: clean,
              subtitle: host.isNotEmpty ? host : '自定义接口',
              badge: '自定义',
            ),
          );
        }
      }
    }
    for (final spec in localModels) {
      if (downloadedLocalIds.contains(spec.id)) {
        items.add(
          ResolvedLlmModel(
            id: spec.id,
            label: spec.displayName,
            spec: spec,
            subtitle: spec.description,
            badge: spec.shortBadge,
          ),
        );
      }
    }
    return items;
  }

  /// Resolves the best active model from [preferredId] given current cloud key,
  /// cloud endpoint, and downloaded local models. Transparently migrates legacy
  /// `deepseek_cloud` / `deepseek_chat` / `deepseek_reasoner` selections to the
  /// matching official V4 preset or fetched official model, and falls back safely
  /// to `deepseek_flash` if a retired or invalid model name was stored.
  static ResolvedLlmModel? resolveActive({
    required String? preferredId,
    required bool hasCloudApiKey,
    required Set<String> downloadedLocalIds,
    String? cloudModelName,
    String cloudBaseUrl = officialDeepSeekBaseUrl,
    List<String> customCloudModels = const [],
  }) {
    final available = availableForQuickSwitch(
      hasCloudApiKey: hasCloudApiKey,
      downloadedLocalIds: downloadedLocalIds,
      cloudModelName: cloudModelName,
      cloudBaseUrl: cloudBaseUrl,
      customCloudModels: customCloudModels,
    );
    if (available.isEmpty) return null;

    final cleanPreferred = (preferredId ?? '').trim();
    for (final item in available) {
      if (item.id == cleanPreferred) return item;
    }

    if (hasCloudApiKey) {
      if (isOfficialDeepSeekBaseUrl(cloudBaseUrl)) {
        final preferredCustomName = parseCustomCloudModelName(cleanPreferred);
        if (preferredCustomName != null) {
          final targetLower = preferredCustomName.toLowerCase();
          for (final item in available) {
            if (item.isCloud &&
                item.cloudApiModelName.toLowerCase() == targetLower) {
              return item;
            }
          }
        }
        // 兼容旧配置 `deepseek_cloud`、`deepseek_chat`、`deepseek_reasoner` 或失效扩展 ID：
        // 按当前 cloudModelName 匹配现役官方预设或已缓存的官方新模型；
        // 若为已退役旧值（deepseek-chat / deepseek-reasoner）或无效名，安全回退到 DeepSeek Flash。
        if (cleanPreferred.isEmpty ||
            cleanPreferred == deepseekCloudModelId ||
            _legacyRetiredOfficialIds.contains(cleanPreferred) ||
            isCustomCloudModelId(cleanPreferred)) {
          final cleanCloud = (cloudModelName ?? '').trim();
          final preset = officialPresetByApiName(cleanCloud);
          if (preset != null) {
            for (final item in available) {
              if (item.id == preset.id) return item;
            }
          }
          if (cleanCloud.isNotEmpty && !isLegacyRetiredDeepSeekModel(cleanCloud)) {
            final lowerCloud = cleanCloud.toLowerCase();
            for (final item in available) {
              if (item.isCloud &&
                  item.cloudApiModelName.toLowerCase() == lowerCloud) {
                return item;
              }
            }
          }
          for (final item in available) {
            if (item.id == deepseekFlashCloudModelId) return item;
          }
        }
      } else {
        // 自定义兼容接口：支持匹配 `custom_cloud:<name>` 或兼容官方现役/历史预设 ID
        final customName = parseCustomCloudModelName(cleanPreferred);
        if (customName != null) {
          for (final item in available) {
            if (item.isCloud && item.cloudApiModelName == customName) {
              return item;
            }
          }
        }
        if (officialPresetById(cleanPreferred) != null ||
            _legacyRetiredOfficialIds.contains(cleanPreferred) ||
            cleanPreferred == deepseekCloudModelId) {
          for (final item in available) {
            if (item.id == deepseekCloudModelId) return item;
          }
        }
      }
    }

    return available.first;
  }
}
