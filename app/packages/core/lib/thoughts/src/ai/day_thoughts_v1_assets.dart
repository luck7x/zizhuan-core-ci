// 由 tools/gen_day_thoughts_assets.py 生成，不要手改。来源：lab/model-contract/day_thoughts_v1.prompt.md、day_thoughts_v1.schema.json。
import 'dart:convert';

const dayThoughtsV1PromptVersion = 'day_thoughts_v1';
final String dayThoughtsV1Prompt = utf8.decode(base64Decode(_promptB64));
final Map<String, dynamic> dayThoughtsV1Schema = jsonDecode(utf8.decode(base64Decode(_schemaB64))) as Map<String, dynamic>;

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
    'uuaVsOe7hOOAggo='
;

const _schemaB64 =
    'eyJ0eXBlIjoib2JqZWN0IiwiYWRkaXRpb25hbFByb3BlcnRpZXMiOmZhbHNlLCJyZXF1aXJlZCI6WyJ0aG91Z2h0cyJdLCJwcm9w'
    'ZXJ0aWVzIjp7InRob3VnaHRzIjp7InR5cGUiOiJhcnJheSIsIml0ZW1zIjp7InR5cGUiOiJvYmplY3QiLCJhZGRpdGlvbmFsUHJv'
    'cGVydGllcyI6ZmFsc2UsInJlcXVpcmVkIjpbImZyb20iLCJ0byJdLCJwcm9wZXJ0aWVzIjp7ImZyb20iOnsidHlwZSI6InN0cmlu'
    'ZyJ9LCJ0byI6eyJ0eXBlIjoic3RyaW5nIn19fX19fQ=='
;
