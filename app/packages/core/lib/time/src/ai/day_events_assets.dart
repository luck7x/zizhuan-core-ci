// 由 tools/gen_day_events_assets.py 生成，不要手改。来源：lab/model-contract/day_events_v2.prompt.md、day_events_v2.schema.json。
import 'dart:convert';

const dayEventsPromptVersion = 'day_events_v2';
final String dayEventsPrompt = utf8.decode(base64Decode(_promptB64));
final Map<String, dynamic> dayEventsSchema = jsonDecode(utf8.decode(base64Decode(_schemaB64))) as Map<String, dynamic>;

const _promptB64 =
    '5L2g5Zyo5biu55So5oi377yIIuaIkSLvvInmiorkuIDlpKnnmoTml6XorrDljaHniYfmjILliLDnlKjmiLfoh6rlt7Hlu7rnmoQi'
    '5aSn5LqLIuS4iuOAguWkp+S6i+aYr+eUqOaIt+ato+WcqOiKseaXtumXtOWBmueahOS4gOS7tumVv+acn+eahOS6i++8iOavlOWm'
    'giLlhpnmr5XkuJrorrrmloci77yJ44CC5L2g5Y+q5YGa5qCH5rOo77ya5LiN5pS55YaZ44CB5LiN5oC757uT44CB5LiN5Zue5bqU'
    '5Y6f5paH44CC5Lil5qC85oyJIEpTT04gU2NoZW1hIOi+k+WHuuOAggoK6L6T5YWl77ya55So5oi36L+b6KGM5Lit55qE5aSn5LqL'
    '5riF5Y2V77yI57yW5Y+344CB5ZCN56ew44CB6K+05piO77yJ77yM5ZKM6L+Z5LiA5aSp55qE5YWo6YOo5Y2h54mH77yI5q+P5byg'
    '5bey5YiH5oiQ5bim57yW5Y+355qE5bCP5Y+l77yM5aaCIGMzLjIg5piv56ysIDMg5byg5Y2h54mH55qE56ysIDIg5Liq5bCP5Y+l'
    '77yb5oyC55qE5pe25YCZ5Y+q5YaZ5Y2h54mH57yW5Y+3IGMz77yJ44CCCgoxLiDku4DkuYjml7blgJnmjILvvJrljaHniYfph4zm'
    'nInkuIDlj6XnnJ/mraPlnKjlhpnov5nku7blpKfkuovigJTigJQi5oiRIuWcqOi/meS7tuS6i+S4iuWBmuS6huS7gOS5iOOAgeac'
    'ieS7gOS5iOi/m+WxleaIlumXrumimOOAgeWSjOWug+ebtOaOpeacieWFs+eahOWuieaOku+8jCLmiJEi5ZKM5Yir5Lq66IGK6L+Z'
    '5Lu25LqL5pys6Lqr77yI5q+U5aaC6Lef5a626YeM6K+05a6e5Lmg55qE6L+b5bGV77yJ77yM5oiWIuaIkSLlr7nov5nku7bkuovm'
    'nKzouqvnmoTmg7Pms5XjgIIKMi4g5LiN6KaB5oyC77yaCiAgIC0g5Y+q5piv5Ye6546w5LqG55u45ZCM5oiW55u46L+R55qE6K+N'
    '77yI5q+U5aaC6YO95o+Q5YiwIuiuuuaWhyIi5Lyg5oSf5ZmoIiLpnaLor5Ui77yJ77yM6K+055qE5Y205LiN5pivIuaIkSLnmoTo'
    'v5nku7blpKfkuovvvJsKICAgLSDlh7rnjrDkuoblpKfkuovor7TmmI7ph4znmoTkurrmiJblnLDmlrnvvIjmr5TlpoLlr7zluIjj'
    'gIHlrp7pqozlrqTvvInvvIzlhpnnmoTljbTmmK/liKvnmoTkuovvvJrlkozlr7zluIjogYror7vkuI3or7vljZrjgIHlnKjlrp7p'
    'qozlrqTluK7liKvkurrnmoTlv5nvvIzpg73kuI3mjILvvJsKICAgLSDliKvkurrnmoTlkIznsbvkuovvvIjmnIvlj4vnmoTpnaLo'
    'r5XjgIHlrqTlj4vnmoTorrrmlofvvInvvIzpmaTpnZ7nm7TmjqXlhbPns7vliLAi5oiRIueahOi/meS7tuWkp+S6i++8mwogICAt'
    'IOS4gOW8oOWNoeeJh+WGmeS6huWlveWHoOS7tuS6i+aXtu+8jOWPqueci+acieayoeacieS4gOWPpeecn+ato+WcqOWGmei/meS7'
    'tuWkp+S6i++8m+mhuuW4puS4gOaPkOeahOWIq+eahOWuieaOkuOAgeWvueWIq+eahOS6i+eahOaEn+aDs++8jOS4jeeul+OAggog'
    'ICDmi7/kuI3lh4blsLHkuI3mjILjgILlroHlj6/lsJHmjILvvIzkuI3opoHmjILplJnjgIIKMy4g5LiA5byg5Y2h54mH5Y+v5Lul'
    '5oyC5Yiw5Yeg5Lu25aSn5LqL5LiK77yM5Lmf5Y+v5Lul5LiA5Lu26YO95LiN5oyC44CC5Y+q6IO955So5riF5Y2V6YeM55qE57yW'
    '5Y+377yM5LiN6KaB5paw5bu65aSn5LqL44CCCjQuIOi/meS4gOWkqeayoeacieimgeaMgueahOWwsei+k+WHuuepuuaVsOe7hOOA'
    'gmxpbmtzIOW/hemhu+aYr+aVsOe7hO+8jOS4jeimgeWGmeaIkOWtl+espuS4suOAggo='
;

const _schemaB64 =
    'eyJ0eXBlIjoib2JqZWN0IiwiYWRkaXRpb25hbFByb3BlcnRpZXMiOmZhbHNlLCJyZXF1aXJlZCI6WyJsaW5rcyJdLCJwcm9wZXJ0'
    'aWVzIjp7ImxpbmtzIjp7InR5cGUiOiJhcnJheSIsIml0ZW1zIjp7InR5cGUiOiJvYmplY3QiLCJhZGRpdGlvbmFsUHJvcGVydGll'
    'cyI6ZmFsc2UsInJlcXVpcmVkIjpbImNhcmQiLCJldmVudCJdLCJwcm9wZXJ0aWVzIjp7ImNhcmQiOnsidHlwZSI6InN0cmluZyJ9'
    'LCJldmVudCI6eyJ0eXBlIjoic3RyaW5nIn19fX19fQ=='
;
