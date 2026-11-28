import 'identity.dart';

/// 06 §6.2 的泛称；亲属称谓单独出现可使用 global 别名。
const genericTerms = {
  '男朋友', '女朋友', '同事', '老师', '同学', '室友', '中介', '医生',
  '师傅', '领导', '老板', '朋友', '邻居',
};

const _kinshipTerms = {
  '妈', '爸', '哥', '姐', '弟', '妹',
  '妈妈', '爸爸', '母亲', '父亲', '外婆', '外公', '奶奶', '爷爷',
  '哥哥', '姐姐', '弟弟', '妹妹', '表姐', '表哥', '表弟', '表妹',
  '堂哥', '堂姐', '堂弟', '堂妹', '叔叔', '阿姨', '舅舅', '姑姑',
};

const _modifiers = {
  '新', '老', '前', '原', '现', '大', '小', '男', '女', '某', '该', '这',
  '那', '哪', '一', '两', '几', '我', '你', '他', '她',
};

// 与单字姓一样，复姓紧接称谓时指具体的人；不剥除“小/老”等前缀。
const _compoundSurnames = {
  '欧阳', '司马', '上官', '诸葛', '东方', '皇甫', '尉迟', '公孙',
  '慕容', '司徒', '司空', '夏侯', '令狐', '长孙', '宇文', '轩辕',
  '南宫', '西门', '东郭', '东门', '南门', '呼延', '端木', '赫连',
  '澹台', '闻人', '宗政', '濮阳', '公冶', '太叔', '申屠', '仲孙',
  '钟离', '鲜于', '闾丘', '子车', '亓官', '司寇', '巫马', '公西',
  '颛孙', '壤驷', '公良', '漆雕', '乐正', '宰父', '谷梁', '拓跋',
  '夹谷', '段干', '百里', '梁丘', '左丘', '第五', '万俟', '独孤',
};

bool isGenericPersonTerm(String alias) {
  final norm = normalizePersonText(alias);
  // 06 §6.2：按五步判定；“姓+称谓”包含单字姓与常见复姓。
  if (norm.contains('的')) return true;
  String withoutPrefix(List<String> prefixes) {
    for (final prefix in prefixes) {
      if (norm.startsWith(prefix)) return norm.substring(prefix.length);
    }
    return norm;
  }
  if (_kinshipTerms.contains(withoutPrefix(['我们', '咱们', '我', '咱']))) return false;
  if (genericTerms.contains(withoutPrefix(['我们', '咱们', '我', '咱', '你', '他', '她']))) return true;
  String? suffix;
  for (final term in {...genericTerms, ..._kinshipTerms}) {
    // 优先最长称谓：“王妈妈”按“王+妈妈”判断，不能再被“王妈+妈”误判。
    if (norm.length > term.length && norm.endsWith(term) && (suffix == null || term.length > suffix.length)) suffix = term;
  }
  if (suffix == null) return false;
  final prefix = norm.substring(0, norm.length - suffix.length);
  if (_compoundSurnames.contains(prefix)) return false;
  return prefix.runes.length != 1 || _modifiers.contains(prefix);
}
