/// Zero-token deterministic semantic tagger & numeric/polarity signature lock
/// shared across FTS5 indexing, Evidence-Based QA, and Chapter Verification.
abstract final class SemanticTagger {
  static final _dosageRe = RegExp(
    r'\b\d+(?:\.\d+)?\s*(?:mg|g|kg|ml|mL|L|μg|ug|mcg|IU|U|mmol/L|mmHg|kPa|bpm|次/日|次/天|mg/kg|mg/d|mL/h|h|小时|分钟|天|周|%|℃)\b|'
    r'\d+(?:\.\d+)?\s*(?:毫克|克|毫升|微克|单位|小时|分钟|次/日|毫米汞柱|%|℃)',
    caseSensitive: false,
  );

  static final _contraindicationRe = RegExp(
    r'(禁忌(?:证|症)?|禁用|严禁|禁止|切勿|不得|不宜|慎用|绝对禁忌|相对禁忌|不可联用|配伍禁忌|禁忌人群|contraindicat\w*|prohibit\w*|do\s+not\s+use|avoid\s+in)',
    caseSensitive: false,
  );

  static final _tableRe = RegExp(
    r'(?:^|\n)\s*(?:表\s*\d+[\-—\.]\d+|Table\s+\d+)|\|.+\|',
    caseSensitive: false,
  );

  static final _negationRe = RegExp(
    r'(禁用|严禁|禁止|禁忌|不可|不得|不宜|切勿|并非|不是|不能|无须|无需|除外|排除|阴性|低于|不超过|不大于|不推荐|避免|not\s+recommended|contraindicated|must\s+not|never|exclude)',
    caseSensitive: false,
  );

  /// Tags a paragraph with zero-cost fast-filter labels (`dosage`, `contraindication`, `table`).
  static List<String> tagParagraph(String text) {
    final tags = <String>[];
    if (_dosageRe.hasMatch(text)) tags.add('dosage');
    if (_contraindicationRe.hasMatch(text)) tags.add('contraindication');
    if (_tableRe.hasMatch(text) || _looksLikeTabularRows(text)) {
      tags.add('table');
    }
    return tags;
  }

  static bool _looksLikeTabularRows(String text) {
    final lines = text.split('\n');
    if (lines.length < 3) return false;
    var multiCol = 0;
    for (final l in lines) {
      if (RegExp(r'\S+\s{2,}\S+\s{2,}\S+').hasMatch(l) || l.contains('\t')) {
        multiCol++;
      }
    }
    return multiCol >= 3;
  }

  /// Extracts exact numeric+unit signatures (`4.5h`, `60mmHg`, `5000 IU`, `<70%`)
  /// so AI answers and quiz options can be locked against numerical drift.
  static List<String> extractNumericSignatures(String text) {
    final norm = text
        .replaceAll('₂', '2')
        .replaceAll('₃', '3')
        .replaceAll('μ', 'u')
        .replaceAll('µ', 'u');
    final re = RegExp(
      r'(?:[<>≤≥]=?\s*)?\d+(?:\.\d+)?(?:\s*[~～\-–—/]\s*\d+(?:\.\d+)?)?\s*(?:mg/kg|mg/d|mL/h|mmol/L|mmHg|kPa|IU|mg|ug|mcg|ml|mL|g/L|g|kg|L|h|hr|min|bpm|%|℃|小时|分钟|天|周|月|年|毫克|毫升|次/日)?',
      caseSensitive: false,
    );
    final seen = <String>{};
    final out = <String>[];
    for (final m in re.allMatches(norm)) {
      final token = m.group(0)!.replaceAll(RegExp(r'\s+'), '').trim();
      // Keep meaningful quantitative tokens (either has unit/operator or decimal/2+ digits)
      if (token.isEmpty) continue;
      final hasUnitOrOp = RegExp(r'[a-zA-Z%℃<>≤≥\u4e00-\u9fff\.]').hasMatch(token);
      if (!hasUnitOrOp && token.length < 2) continue;
      if (seen.add(token)) out.add(token);
      if (out.length >= 32) break;
    }
    return out;
  }

  /// Extracts sentences containing strict negation or contraindication polarity
  /// so the model is explicitly prevented from flipping "禁用/切勿/排除" into "推荐/适用".
  static List<String> extractPolarityClauses(String text) {
    final clauses = text
        .split(RegExp(r'[。；！？\n]+'))
        .map((s) => s.trim())
        .where((s) => s.length >= 6 && _negationRe.hasMatch(s))
        .toList(growable: false);
    return clauses.take(12).toList(growable: false);
  }
}
