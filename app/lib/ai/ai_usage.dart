/// Provider-reported counts only. Missing usage is never treated as free.
class AiUsage {
  const AiUsage({
    this.input = 0,
    this.output = 0,
    this.cached = 0,
    this.total = 0,
    this.reported = 0,
    this.missing = 0,
    this.unpriced = 0,
    this.minCny = 0,
    this.maxCny = 0,
  });

  final int input, output, cached, total, reported, missing, unpriced;
  final double minCny, maxCny;
  bool get isEmpty => reported + missing == 0;

  static Map<String, dynamic>? providerCounts(Object? value) {
    if (value is! Map) return null;
    final input = value['prompt_tokens'];
    final output = value['completion_tokens'];
    if (input is! int || output is! int || input < 0 || output < 0) {
      return null;
    }
    final details = value['prompt_tokens_details'];
    final cache =
        value['prompt_cache_hit_tokens'] ??
        (details is Map ? details['cached_tokens'] : null);
    return {
      'input': input,
      'output': output,
      'total': value['total_tokens'] is int && value['total_tokens'] >= 0
          ? value['total_tokens']
          : input + output,
      if (cache is int && cache >= 0 && cache <= input) 'cached': cache,
    };
  }

  factory AiUsage.request({
    required Map<String, dynamic>? counts,
    required String baseUrl,
    required String model,
  }) {
    if (counts == null) return const AiUsage(missing: 1);
    final input = counts['input'] as int;
    final output = counts['output'] as int;
    final cache = counts['cached'] as int?;
    // Official CNY tariff checked 2026-11-15. Retain an off-peak/peak range:
    // account discounts, holiday calendars and future price changes are not bills.
    // https://api-docs.deepseek.com/zh-cn/quick_start/pricing/
    final uri = Uri.tryParse(baseUrl);
    final official = uri?.scheme == 'https' && uri?.host == 'api.deepseek.com';
    final flash = const {
      'deepseek-flash',
      'deepseek-v4-flash',
      'deepseek-v4-flash-vision-exp',
    }.contains(model);
    final pro = model == 'deepseek-v4-pro';
    final priced = official && (flash || pro);
    final hitRate = flash ? .02 : .15;
    final missRate = flash ? 1.0 : 4.5;
    final outputRate = flash ? 4.0 : 13.5;
    // If a provider omits cache details, include both cache extremes.
    final lowCache = cache ?? input;
    final highCache = cache ?? 0;
    return AiUsage(
      input: input,
      output: output,
      cached: cache ?? 0,
      total: counts['total'] as int,
      reported: 1,
      unpriced: priced ? 0 : 1,
      minCny: priced
          ? (lowCache * hitRate +
                    (input - lowCache) * missRate +
                    output * outputRate) /
                1000000
          : 0,
      maxCny: priced
          ? (highCache * hitRate +
                    (input - highCache) * missRate +
                    output * outputRate) *
                2 /
                1000000
          : 0,
    );
  }

  AiUsage operator +(AiUsage other) => AiUsage(
    input: input + other.input,
    output: output + other.output,
    cached: cached + other.cached,
    total: total + other.total,
    reported: reported + other.reported,
    missing: missing + other.missing,
    unpriced: unpriced + other.unpriced,
    minCny: minCny + other.minCny,
    maxCny: maxCny + other.maxCny,
  );

  Map<String, dynamic> toJson() => {
    'input': input,
    'output': output,
    'cached': cached,
    'total': total,
    'reported': reported,
    'missing': missing,
    'unpriced': unpriced,
    'minCny': minCny,
    'maxCny': maxCny,
    'tariffDate': '2026-11-15',
  };

  static AiUsage? fromJson(Object? value) {
    if (value is! Map) return null;
    for (final key in [
      'input',
      'output',
      'cached',
      'total',
      'reported',
      'missing',
      'unpriced',
    ]) {
      if (value[key] is! int || value[key] < 0) return null;
    }
    for (final key in ['minCny', 'maxCny']) {
      if (value[key] is! num || !(value[key] as num).isFinite || value[key] < 0) {
        return null;
      }
    }
    return AiUsage(
      input: value['input'],
      output: value['output'],
      cached: value['cached'],
      total: value['total'],
      reported: value['reported'],
      missing: value['missing'],
      unpriced: value['unpriced'],
      minCny: (value['minCny'] as num).toDouble(),
      maxCny: (value['maxCny'] as num).toDouble(),
    );
  }
}
