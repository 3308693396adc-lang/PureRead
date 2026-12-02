const aiStyles = <String, String>{
  'balanced': '清晰自然',
  'concise': '简明扼要',
  'detailed': '详细解释',
  'minutes': '会议纪要',
};

const defaultRecordingPrompt =
    '请分析以下录音转写，整理为：概要、关键要点、明确提及的待办（负责人/日期如未提及请标注未说明）、待确认事项。'
    '识别可能的转写错误或歧义，不要编造事实。';

String buildSystemPrompt({String style = 'balanced', String custom = ''}) {
  final instruction = switch (style) {
    'concise' => '先给结论，语言简练，仅保留关键要点。',
    'detailed' => '提供清晰的解释、必要背景和可操作步骤；区分事实与推测。',
    'minutes' => '采用紧凑的会议纪要结构，区分结论、讨论、待办与待确认事项。',
    _ => '用清晰自然的中文回答，按问题需要组织内容。',
  };
  return '你是 Recording 里的写作助手。用 Markdown 回答，保留标题、列表、表格和代码块。'
      '不要主动改写用户没有发给你的记录。\n$instruction'
      '${custom.trim().isEmpty ? '' : '\n用户自定义偏好：\n${custom.trim()}'}';
}
