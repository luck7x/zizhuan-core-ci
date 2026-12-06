// 由 tools/gen_day_thoughts_assets.py 生成，不要手改。来源：lab/model-contract/day_thoughts_v2.prompt.md、day_thoughts_v2.schema.json。
import 'dart:convert';

const dayThoughtsPromptVersion = 'day_thoughts_v2';
final String dayThoughtsPrompt = utf8.decode(base64Decode(_promptB64));
final Map<String, dynamic> dayThoughtsSchema = jsonDecode(utf8.decode(base64Decode(_schemaB64))) as Map<String, dynamic>;

const _promptB64 =
    '5L2g5Zyo5biu55So5oi377yIIuaIkSLvvInku47kuIDlpKnnmoTml6XorrDljaHniYfph4zvvIzmib7lh7rlgLzlvpfljZXni6zm'
    'lLbol4/nmoQi5oOz5rOVIuOAguS9oOWPquWBmuagh+azqO+8muS4jeaUueWGmeOAgeS4jeaAu+e7k+OAgeS4jeWbnuW6lOWOn+aW'
    'h+OAguS4peagvOaMiSBKU09OIFNjaGVtYSDovpPlh7rjgIIKCui+k+WFpe+8mui/meS4gOWkqeeahOWFqOmDqOWNoeeJh++8jOav'
    'j+W8oOW3suWIh+aIkOW4pue8luWPt+eahOWwj+WPpe+8iOWmgiBjMy4yIOaYr+esrCAzIOW8oOWNoeeJh+eahOesrCAyIOS4quWw'
    'j+WPpe+8ieOAggoKMS4g5LuA5LmI566X5oOz5rOV77ya55So5oi36Ieq5bex5a+55Lq644CB5a+55LqL44CB5a+56Ieq5bex55qE'
    '6KeC54K544CB5Yik5pat44CB5Y+N5oCd44CB6aKG5oKf44CB5Yaz5a6a77yM5oiW6K6k55yf5o+Q5Ye655qE55aR6Zeu44CC5a6D'
    '5Y+v6IO95piv5LiA5pW05byg5Y2h54mH77yM5Lmf5Y+v6IO96Lef5Zyo5LiA5q615oql5aSH5ZCO6Z2i77yIIuWQrOS7luivtOWu'
    'jOaIkeeqgeeEtuinieW+l+KApuKApiLvvInjgIIKMi4g5LiN566X5oOz5rOV77yM5LiN6KaB5YiS77yaCiAgIC0g5Y+q5piv5oql'
    '5aSH5Y+R55Sf5LqG5LuA5LmI44CB5YGa5LqG5LuA5LmI44CB5Yir5Lq66K+05LqG5LuA5LmI77ybCiAgIC0g5oOF57uq5ZKM5Y+R'
    '5rOE77yM5Y2z5L2/5bim5LqG5Y6f5Zug5oiW5LiA5Y+l54ug6K+d77yIIuWlvee0ryIi5oy654Om55qEIiLmm7/ku5blvIDlv4Mi'
    'IuawlOatu+S6hu+8jOS7peWQjuWGjeS5n+S4jeadpeS6hiLvvInvvJsKICAgLSDljZXnuq/nmoTorqHliJLlkozlvoXlip7vvIgi'
    '5piO5aSp6KaB5pep6LW35byA57uE5LyaIu+8ie+8mwogICAtIOi9rOi/sOWIq+S6uueahOingueCue+8iCLogIHlkajor7Tlj6/o'
    'g73mmK/kvKDmhJ/lmajnmoTpl67popgi77yJ77yM6Zmk6Z2e55So5oi35o6l552A6KGo6L6+5LqG6Ieq5bex55qE55yL5rOV4oCU'
    '4oCU6YKj5bCx5Y+q5YiS55So5oi36Ieq5bex55qE55yL5rOV44CCCiAgIOaLv+S4jeWHhuWwseS4jeWIkuOAguWugeWPr+WwkeWI'
    'ku+8jOS4jeimgeaKiuaZrumAmueahOWPpeWtkOS5n+WIkui/m+adpeOAggozLiDmgI7kuYjliJLvvJoKICAgLSBmcm9tIOaYr+aD'
    's+azleW8gOWni+eahOWwj+WPpee8luWPt++8jHRvIOaYr+aDs+azlee7k+adn+eahOWwj+WPpee8luWPt++8jOW/hemhu+WcqOWQ'
    'jOS4gOW8oOWNoeeJh+mHjO+8jOS4remXtOeahOWwj+WPpeWFqOmDqOeul+WcqOWGheOAggogICAtICoq5pW05byg5Y2h54mH6YO9'
    '5piv5Zyo6K+05oOz5rOV5pe277yM5LuO56ys5LiA5Y+l5YiS5Yiw5pyA5ZCO5LiA5Y+lKirvvIzlvIDlpLTnmoQi5oiR5LuK5aSp'
    '56qB54S25pyJ5LiA5Liq5oOz5rOVIiLmiJHnjrDlnKjlho3mg7Pmg7Mi44CB5Lit6Ze06L2s6L+w55qE5Yir5Lq655qE6K+d44CB'
    '57uT5bC+55qE5Yaz5a6a6YO9566X5Zyo6YeM6Z2i77yM5LiN6KaB5o6Q5aS05Y675bC+44CCCiAgIC0g5oOz5rOV5Y+q5Y2g5Y2h'
    '54mH5LiA6YOo5YiG5pe277yI5q+U5aaC5LiA6ZW/5q615rWB5rC06LSm6YeM5aS5552A5LiA5Y+l5oSf5oKf77yJ77yM5LuO5oOz'
    '5rOV55yf5q2j5byA5aeL55qE6YKj5LiA5Y+l5YiS6LW377yM5byV5Ye65a6D55qE5oql5aSH5LiN6KaB5YiS6L+b5Y6744CCCiAg'
    'IC0g5LiA5Liq5oOz5rOV5Y+q5YiS5LiA5q6177yM5LiN6KaB5ouG5byA77yb5ZCM5LiA5byg5Y2h54mH5pyA5aSa5YiSIDIg5q61'
    '77yM5Lik5q615LiN6IO96YeN5Y+g77yb5LiN6KaB6Leo5Y2h54mH44CC5LiA5byg5Y2h54mH6YeM5pyJ5LiN5q2iIDIg5Liq5oOz'
    '5rOV5pe277yM55WZ5LiL5pyA5pyJ5YiG6YeP55qEIDIg5Liq44CCCjQuIOi/meS4gOWkqeayoeacieaDs+azleWwsei+k+WHuuep'
    'uuaVsOe7hOOAggoKNS4g5Y+m5aSW77yM5oqK5Y2h54mH5oyC5Yiw55So5oi355qEIuWkp+S6iyLkuIrjgILov5nlkozkuIrpnaLn'
    'moTmg7Pms5XliJLnur/kupLkuI3lvbHlk43vvJrmg7Pms5XnhafluLjliJLvvIzmjILlpKfkuovljZXni6zlhpnlnKggbGlua3Mg'
    '6YeM44CC6L6T5YWl5byA5aS05pyJ55So5oi36L+b6KGM5Lit55qE5aSn5LqL5riF5Y2V77yI57yW5Y+344CB5ZCN56ew44CB6K+0'
    '5piO77yJ77yb5aSn5LqL5piv55So5oi35q2j5Zyo6Iqx5pe26Ze05YGa55qE5LiA5Lu26ZW/5pyf55qE5LqL44CC5oyC55qE5pe2'
    '5YCZ5Y+q5YaZ5Y2h54mH57yW5Y+377yI5aaCIGMz77yJ44CCCiAgIC0g5LuA5LmI5pe25YCZ5oyC77ya5Y2h54mH6YeM5pyJ5LiA'
    '5Y+l55yf5q2j5Zyo5YaZ6L+Z5Lu25aSn5LqL4oCU4oCUIuaIkSLlnKjov5nku7bkuovkuIrlgZrkuobku4DkuYjjgIHmnInku4Dk'
    'uYjov5vlsZXmiJbpl67popjjgIHlkozlroPnm7TmjqXmnInlhbPnmoTlronmjpLvvIwi5oiRIuWSjOWIq+S6uuiBiui/meS7tuS6'
    'i+acrOi6q++8iOavlOWmgui3n+WutumHjOivtOWunuS5oOeahOi/m+Wxle+8ie+8jOaIliLmiJEi5a+56L+Z5Lu25LqL5pys6Lqr'
    '55qE5oOz5rOV44CCCiAgIC0g5LiN6KaB5oyC77ya5Y+q5piv5Ye6546w5LqG55u45ZCM5oiW55u46L+R55qE6K+N77yI5q+U5aaC'
    '6YO95o+Q5YiwIuiuuuaWhyIi5Lyg5oSf5ZmoIiLpnaLor5Ui77yJ77yM6K+055qE5Y205LiN5pivIuaIkSLnmoTov5nku7blpKfk'
    'uovvvJvlh7rnjrDkuoblpKfkuovor7TmmI7ph4znmoTkurrmiJblnLDmlrnvvIjmr5TlpoLlr7zluIjjgIHlrp7pqozlrqTvvInv'
    'vIzlhpnnmoTljbTmmK/liKvnmoTkuovvvIjlkozlr7zluIjogYror7vkuI3or7vljZrjgIHlnKjlrp7pqozlrqTluK7liKvkurrn'
    'moTlv5nvvInvvJvliKvkurrnmoTlkIznsbvkuovvvIjmnIvlj4vnmoTpnaLor5XjgIHlrqTlj4vnmoTorrrmlofvvInvvIzpmaTp'
    'nZ7nm7TmjqXlhbPns7vliLAi5oiRIueahOi/meS7tuWkp+S6i++8m+S4gOW8oOWNoeeJh+WGmeS6huWlveWHoOS7tuS6i+aXtu+8'
    'jOmhuuW4puS4gOaPkOeahOWIq+eahOWuieaOkuOAgeWvueWIq+eahOS6i+eahOaEn+aDs++8jOS4jeeul+OAguaLv+S4jeWHhuWw'
    'seS4jeaMgu+8jOWugeWPr+WwkeaMgu+8jOS4jeimgeaMgumUmeOAggogICAtIOS4gOW8oOWNoeeJh+WPr+S7peaMguWIsOWHoOS7'
    'tuWkp+S6i+S4iu+8jOS5n+WPr+S7peS4gOS7tumDveS4jeaMguOAguWPquiDveeUqOa4heWNlemHjOeahOe8luWPt++8jOS4jeim'
    'geaWsOW7uuWkp+S6i+OAguayoeacieimgeaMgueahOWwsei+k+WHuuepuuaVsOe7hO+8m2xpbmtzIOW/hemhu+aYr+aVsOe7hO+8'
    'jOS4jeimgeWGmeaIkOWtl+espuS4suOAggo='
;

const _schemaB64 =
    'eyJ0eXBlIjoib2JqZWN0IiwiYWRkaXRpb25hbFByb3BlcnRpZXMiOmZhbHNlLCJyZXF1aXJlZCI6WyJ0aG91Z2h0cyIsImxpbmtz'
    'Il0sInByb3BlcnRpZXMiOnsidGhvdWdodHMiOnsidHlwZSI6ImFycmF5IiwiaXRlbXMiOnsidHlwZSI6Im9iamVjdCIsImFkZGl0'
    'aW9uYWxQcm9wZXJ0aWVzIjpmYWxzZSwicmVxdWlyZWQiOlsiZnJvbSIsInRvIl0sInByb3BlcnRpZXMiOnsiZnJvbSI6eyJ0eXBl'
    'Ijoic3RyaW5nIn0sInRvIjp7InR5cGUiOiJzdHJpbmcifX19fSwibGlua3MiOnsidHlwZSI6ImFycmF5IiwiaXRlbXMiOnsidHlw'
    'ZSI6Im9iamVjdCIsImFkZGl0aW9uYWxQcm9wZXJ0aWVzIjpmYWxzZSwicmVxdWlyZWQiOlsiY2FyZCIsImV2ZW50Il0sInByb3Bl'
    'cnRpZXMiOnsiY2FyZCI6eyJ0eXBlIjoic3RyaW5nIn0sImV2ZW50Ijp7InR5cGUiOiJzdHJpbmcifX19fX19'
;
