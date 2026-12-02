import 'dart:async';

import '../deepseek_client.dart';
import '../sse.dart';
import 'llm_model_registry.dart';
import 'local_llm_output_sanitizer.dart';
import 'local_llm_runtime_manager.dart';
import 'local_model_manager.dart';

/// Unified inference router abstracting cloud DeepSeek API and local on-device
/// Qwen GGUF models behind one consistent streaming/text interface.
class LlmProviderRouter {
  LlmProviderRouter({
    LocalModelManager? modelManager,
    LocalLlmRuntimeManager? runtimeManager,
    this.cloudClientFactory,
  }) : modelManager = modelManager ?? LocalModelManager.instance,
       runtimeManager = runtimeManager ?? LocalLlmRuntimeManager.instance;

  final LocalModelManager modelManager;
  final LocalLlmRuntimeManager runtimeManager;
  final DeepSeekClient Function()? cloudClientFactory;

  List<ResolvedLlmModel> availableModels({
    required bool hasCloudApiKey,
    required String cloudModelName,
    String cloudBaseUrl = LlmModelRegistry.officialDeepSeekBaseUrl,
    List<String> customCloudModels = const [],
  }) => LlmModelRegistry.availableForQuickSwitch(
    hasCloudApiKey: hasCloudApiKey,
    downloadedLocalIds: modelManager.downloadedModelIds,
    cloudModelName: cloudModelName,
    cloudBaseUrl: cloudBaseUrl,
    customCloudModels: customCloudModels,
  );

  ResolvedLlmModel? resolveActive({
    required String? preferredId,
    required bool hasCloudApiKey,
    required String cloudModelName,
    String cloudBaseUrl = LlmModelRegistry.officialDeepSeekBaseUrl,
    List<String> customCloudModels = const [],
  }) => LlmModelRegistry.resolveActive(
    preferredId: preferredId,
    hasCloudApiKey: hasCloudApiKey,
    downloadedLocalIds: modelManager.downloadedModelIds,
    cloudModelName: cloudModelName,
    cloudBaseUrl: cloudBaseUrl,
    customCloudModels: customCloudModels,
  );

  /// 拉取云端 OpenAI 兼容服务端可用模型列表（复用 [cloudClientFactory] 以便测试隔离）。
  Future<List<String>> fetchCloudModels({
    required String baseUrl,
    required String apiKey,
  }) async {
    final client = cloudClientFactory?.call() ?? DeepSeekClient();
    try {
      return await client.fetchAvailableModels(
        baseUrl: baseUrl,
        apiKey: apiKey,
      );
    } finally {
      client.close();
    }
  }

  /// Notifies the runtime when the user changes active model selection.
  /// Switching back to cloud DeepSeek releases local RAM immediately.
  Future<void> onModelSelected(String modelId) async {
    if (!LlmModelRegistry.isLocalId(modelId)) {
      await runtimeManager.onSwitchedToCloud();
    }
  }

  /// Creates a [DeepSeekClient]-compatible client that routes calls to either
  /// cloud DeepSeek or local Qwen based on [providerModelId].
  DeepSeekClient createClientFor(
    String providerModelId, {
    LocalLlmInferenceOptions? localOptions,
  }) {
    if (LlmModelRegistry.isLocalId(providerModelId)) {
      return RoutedLocalLlmClient(
        modelId: providerModelId,
        runtimeManager: runtimeManager,
        options: localOptions,
      );
    }
    return cloudClientFactory?.call() ?? DeepSeekClient();
  }

  /// 判断当前选择的模型是否可能支持视觉/图像理解（用于 UI 提前轻提示；
  /// 云端自定义模型实际发请求时仍会先按多模态协议尝试，遇拒收再自动降级）。
  static bool likelySupportsVision({
    required String providerModelId,
    String cloudModelName = '',
  }) {
    if (LlmModelRegistry.isLocalId(providerModelId)) {
      // 当前内置本地 Qwen3 0.6B / 4B GGUF 均为纯文本权重，不支持直接识图
      return false;
    }
    final name = LlmModelRegistry.resolveCloudApiModelName(
      providerModelId,
      configuredModelName: cloudModelName,
    ).trim().toLowerCase();
    if (name.isEmpty) return false;
    // DeepSeek V4 Flash 系列（deepseek-flash / deepseek-v4-flash / deepseek-v4.1-flash）原生支持多模态识图
    if (name == 'deepseek-flash' ||
        name.startsWith('deepseek-v4-flash') ||
        name.startsWith('deepseek-v4.1-flash') ||
        RegExp(r'^deepseek-v\d+(?:\.\d+)?-flash').hasMatch(name)) {
      return true;
    }
    // 明确已知的纯文本云端模型（DeepSeek V4 Pro 旗舰纯文本推理及已退役旧版 V3/R1）
    if (name == 'deepseek-v4-pro' ||
        name.startsWith('deepseek-v4-pro') ||
        name == 'deepseek-chat' ||
        name == 'deepseek-reasoner' ||
        name.startsWith('deepseek-r1') ||
        name.startsWith('deepseek-v3')) {
      return false;
    }
    // 常见视觉 / 多模态模型特征
    if (RegExp(
      r'vl|vision|gpt-4o|gpt-4\.1|gpt-5|o1|o3|o4|gemini|claude-3|claude-4|sonnet|opus|qvq|glm-4v|minicpm-v|pixtral|llava|omni',
    ).hasMatch(name)) {
      return true;
    }
    // 其余自定义云端模型默认允许尝试多模态，若服务端拒收则自动降级
    return true;
  }

  /// 将消息列表中的图像字段剥离，并在最后一条含图用户消息末尾追加说明，
  /// 用于纯文本模型降级推理。
  static List<AiMessage> stripImagesForTextOnly(
    List<AiMessage> messages, {
    String? downgradeNote,
  }) {
    final lastImageIdx = messages.lastIndexWhere((m) => m.hasImages);
    final result = <AiMessage>[];
    for (var i = 0; i < messages.length; i++) {
      final msg = messages[i];
      if (!msg.hasImages) {
        result.add(msg);
      } else {
        result.add(
          msg.withoutImages(
            appendText: i == lastImageIdx ? downgradeNote : null,
          ),
        );
      }
    }
    return result;
  }

  /// 统一流式对话/生成入口。
  /// 若消息包含图片：
  /// - 云端模型先按 OpenAI vision content blocks 发送；若服务端报错不支持识图
  ///   （[AiVisionUnsupportedError]），回调 [onVisionDowngraded] 并按
  ///   [retryAsTextOnVisionUnsupported] 决定是否降级纯文本重发。
  /// - 本地纯文本 GGUF 模型直接回调 [onVisionDowngraded]，不静默丢图、不崩溃，
  ///   按 [retryAsTextOnVisionUnsupported] 决定是否剥离图片后以纯文本继续推理。
  Future<void> streamChat({
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    required List<AiMessage> messages,
    required void Function(ChatDelta delta) onDelta,
    String? systemPrompt,
    List<Map<String, dynamic>>? tools,
    AiCancelToken? cancelToken,
    LocalLlmInferenceOptions? localOptions,
    int? maxTokens,
    double? temperature,
    bool jsonMode = false,
    void Function(String notice)? onVisionDowngraded,
    bool retryAsTextOnVisionUnsupported = true,
  }) async {
    final hasImages = messages.any((m) => m.hasImages);

    if (LlmModelRegistry.isLocalId(providerModelId)) {
      var effectiveMessages = messages;
      if (hasImages) {
        final localName = LlmModelRegistry.displayLabelFor(providerModelId);
        final notice =
            '当前离线模型（$localName）仅支持纯文本理解，暂无法直接识别图片内容；如需识图请在设置中切换支持视觉理解的云端模型。';
        onVisionDowngraded?.call(notice);
        if (!retryAsTextOnVisionUnsupported) {
          return;
        }
        effectiveMessages = stripImagesForTextOnly(
          messages,
          downgradeNote: '（注：用户附带了图片，但当前本地纯文本模型无法查看图像，请仅基于已提供的文字与文库/文件依据作答，切勿猜测图片内容。）',
        );
      }
      await runtimeManager.streamGenerate(
        modelId: providerModelId,
        messages: effectiveMessages,
        onDelta: onDelta,
        systemPrompt: systemPrompt,
        cancelToken: cancelToken,
        options: localOptions,
      );
      return;
    }

    final client = cloudClientFactory?.call() ?? DeepSeekClient();
    final effectiveCloudModelName = LlmModelRegistry.resolveCloudApiModelName(
      providerModelId,
      configuredModelName: cloudModelName,
    );
    final responseFormat = jsonMode ? const {'type': 'json_object'} : null;
    var emittedOutput = false;
    final thinkFilter = ThinkTagStreamFilter();

    void forwardDelta(ChatDelta delta) {
      if (delta.content.isNotEmpty ||
          delta.reasoning.isNotEmpty ||
          delta.toolCalls.isNotEmpty) {
        emittedOutput = true;
      }
      final cleanContent = delta.content.isNotEmpty
          ? thinkFilter.add(delta.content)
          : '';
      if (delta.done) {
        final tail = thinkFilter.flush();
        final combined = '$cleanContent$tail';
        if (combined.isNotEmpty) {
          onDelta(ChatDelta(content: combined));
        }
        onDelta(
          ChatDelta(
            done: true,
            error: delta.error,
            usage: delta.usage,
            toolCalls: delta.toolCalls,
            finishReason: delta.finishReason,
          ),
        );
        return;
      }
      if (cleanContent.isNotEmpty ||
          delta.toolCalls.isNotEmpty ||
          delta.finishReason != null ||
          delta.usage != null ||
          delta.error != null) {
        onDelta(
          ChatDelta(
            content: cleanContent,
            done: false,
            error: delta.error,
            usage: delta.usage,
            toolCalls: delta.toolCalls,
            finishReason: delta.finishReason,
          ),
        );
      }
    }

    Future<void> sendCloud(List<AiMessage> payload) async {
      if (tools != null && tools.isNotEmpty) {
        await client.streamWithTools(
          baseUrl: cloudBaseUrl,
          apiKey: cloudApiKey,
          model: effectiveCloudModelName,
          messages: payload,
          tools: tools,
          systemPrompt: systemPrompt,
          cancelToken: cancelToken,
          maxTokens: maxTokens,
          temperature: temperature,
          responseFormat: responseFormat,
          onDelta: forwardDelta,
        );
      } else {
        await client.stream(
          baseUrl: cloudBaseUrl,
          apiKey: cloudApiKey,
          model: effectiveCloudModelName,
          messages: payload,
          systemPrompt: systemPrompt,
          cancelToken: cancelToken,
          maxTokens: maxTokens,
          temperature: temperature,
          responseFormat: responseFormat,
          onDelta: forwardDelta,
        );
      }
    }

    try {
      await sendCloud(messages);
    } on AiVisionUnsupportedError {
      if (!hasImages || emittedOutput) rethrow;
      final label = LlmModelRegistry.displayLabelFor(
        providerModelId,
        cloudModelName: effectiveCloudModelName,
      );
      final notice =
          '当前云端模型（$label）不支持直接读取图片内容；如需识图请在设置中更换支持视觉理解的模型（如 gpt-4o / qwen-vl / gemini 等）。';
      onVisionDowngraded?.call(notice);
      if (!retryAsTextOnVisionUnsupported) {
        return;
      }
      final downgraded = stripImagesForTextOnly(
        messages,
        downgradeNote: '（注：用户附带了图片，但当前云端模型不支持图像输入，请仅基于已提供的文字与文库/文件依据作答，切勿编造图片细节。）',
      );
      await sendCloud(downgraded);
    } finally {
      client.close();
    }
  }

  /// Unified non-streaming convenience helper returning the final clean text.
  Future<String> completeText({
    required String providerModelId,
    required String cloudBaseUrl,
    required String cloudApiKey,
    required String cloudModelName,
    required List<AiMessage> messages,
    String? systemPrompt,
    AiCancelToken? cancelToken,
    LocalLlmInferenceOptions? localOptions,
    int? maxTokens,
    double? temperature,
    bool jsonMode = false,
    void Function(String notice)? onVisionDowngraded,
    bool retryAsTextOnVisionUnsupported = true,
  }) async {
    final buffer = StringBuffer();
    await streamChat(
      providerModelId: providerModelId,
      cloudBaseUrl: cloudBaseUrl,
      cloudApiKey: cloudApiKey,
      cloudModelName: cloudModelName,
      messages: messages,
      systemPrompt: systemPrompt,
      cancelToken: cancelToken,
      localOptions: localOptions,
      maxTokens: maxTokens,
      temperature: temperature,
      jsonMode: jsonMode,
      onVisionDowngraded: onVisionDowngraded,
      retryAsTextOnVisionUnsupported: retryAsTextOnVisionUnsupported,
      onDelta: (delta) {
        if (delta.content.isNotEmpty) buffer.write(delta.content);
      },
    );
    return buffer.toString();
  }
}

/// Drop-in [DeepSeekClient] adapter for local Qwen GGUF models so existing
/// Knowledge Base pipelines (`AiKbExtractor`, `ChapterFeynmanAssessor`,
/// `ChapterQuizGenerator`) work seamlessly with zero breaking changes.
class RoutedLocalLlmClient extends DeepSeekClient {
  RoutedLocalLlmClient({
    required this.modelId,
    LocalLlmRuntimeManager? runtimeManager,
    this.options,
  }) : _runtime = runtimeManager ?? LocalLlmRuntimeManager.instance;

  final String modelId;
  final LocalLlmRuntimeManager _runtime;
  final LocalLlmInferenceOptions? options;
  final Set<AiCancelToken> _activeTokens = {};

  @override
  Future<void> stream({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<AiMessage> messages,
    required void Function(ChatDelta delta) onDelta,
    String? systemPrompt,
    AiCancelToken? cancelToken,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? responseFormat,
  }) async {
    final token = cancelToken ?? AiCancelToken();
    _activeTokens.add(token);
    try {
      final safeMessages = messages.any((m) => m.hasImages)
          ? LlmProviderRouter.stripImagesForTextOnly(messages)
          : messages;
      await _runtime.streamGenerate(
        modelId: modelId,
        messages: safeMessages,
        onDelta: onDelta,
        systemPrompt: systemPrompt,
        cancelToken: token,
        options: options,
      );
    } finally {
      _activeTokens.remove(token);
    }
  }

  @override
  Future<void> streamWithTools({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<AiMessage> messages,
    required void Function(ChatDelta delta) onDelta,
    List<Map<String, dynamic>>? tools,
    String? systemPrompt,
    AiCancelToken? cancelToken,
    int? maxTokens,
    double? temperature,
    Map<String, dynamic>? responseFormat,
  }) => stream(
    baseUrl: baseUrl,
    apiKey: apiKey,
    model: model,
    messages: messages,
    onDelta: onDelta,
    systemPrompt: systemPrompt,
    cancelToken: cancelToken,
    maxTokens: maxTokens,
    temperature: temperature,
    responseFormat: responseFormat,
  );

  @override
  void stop() {
    for (final token in _activeTokens.toList()) {
      token.cancel();
    }
    super.stop();
  }
}
