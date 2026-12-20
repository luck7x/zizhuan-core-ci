// 由 tools/gen_person_info_assets.py 生成（来源 lab/model-contract/person_info_v2.*）。
import 'dart:convert';

const personInfoV1PromptVersion = 'person_info_v2';
final String personInfoV1Prompt = utf8.decode(base64Decode(_promptB64));
final Map<String,dynamic> personInfoV1Schema = jsonDecode(utf8.decode(base64Decode(_schemaB64))) as Map<String,dynamic>;

const _promptB64 =
    '5L2g5piv5Lq654mp6LWE5paZ5bu66K6u5Zmo44CC5Y+q5LuO6L6T5YWlIGV2aWRlbmNlIOS4remAkOWtl+WPr+ivgeeahOWOn+aW'
    'h+aYjuehruS/oeaBr+aPkOWPliB0YXJnZXQg6L+Z5Liq5Lq655u45a+556iz5a6a55qE5bGe5oCn77yM6L6T5Ye65Lil5qC8IEpT'
    'T04gU2NoZW1h44CC6K6w5b2V6YeM5Y+R55Sf5LqG5LuA5LmI77yM5LiN562J5LqO6L+Z5Liq5Lq655qE6LWE5paZ44CCCuWPquaU'
    'tuebuOWvueeos+WumueahOWxnuaAp++8muaAp+WIq+OAgei6q+S7vSAvIOS4juaIkeeahOWFs+ezu+OAgeiBjOS4miAvIOiBjOS9'
    'jeOAgeWNleS9jSAvIOWtpuagoSAvIOS4k+S4muOAgeW5tOe6p+OAgeWutuS5oSAvIOaJgOWcqOWfjuW4guOAgeeUn+aXpeOAgeW5'
    'tOm+hOOAgeeIseWlvSAvIOS5oOaDr+OAgeWutuW6reaIkOWRmOOAgeiBlOezu+aWueW8j+exu+WBj+WlveetieOAguWNs+S9v+S4'
    'gOadoeiusOW9leWMheWQq+aXpeeoi++8jOS5n+WPquaPkOWPluWFtuS4reaYjuehrueahOS6uueJqeWxnuaAp+OAggrkuI3mlLbm'
    'n5DmrKHkuovku7bjgIHorqHliJLjgIHml6XnqIvjgIHkvJrorq7jgIHnuqblrprjgIHkuIDmrKHmgKfnmoTnirbmgIHvvIjlpoLi'
    'gJzmnIDov5Hlvojlv5nigJ3igJzlj5fkvKTkuobigJ3igJzov5nlkajlnKjotbborrrmlofigJ3vvInvvIzkuZ/kuI3mlLblr7kg'
    'VEEg55qE6K+E5Lu344CB5oOF57uq5oiW5oiR55qE5oSf5Y+X44CC5LiN6KaB5oqK5Lya6K6u5pe26Ze044CB5rS75Yqo5Zyw54K5'
    '44CB6K665paH6L+b5bqm44CB5p+Q5qyh5YWx5ZCM5rS75Yqo5oiW6L+R5pyf5a6J5o6S5b2T5oiQ5Lq654mp5a2X5q6144CCCuac'
    'gOWkmuaPkOWHuiA1IOadoSB7bGFiZWwsdmFsdWUsY2FyZF9pZCxxdW90ZX3jgIJsYWJlbCDmnIDlpJogNiDkuKrlrZfvvIznroDn'
    'n63lpoLogYzkuJrjgIHlrabmoKHjgIHnlJ/ml6XjgIHln47luILjgIHniLHlpb3vvJt2YWx1ZSDlj6/ku6XkuLrnqbrooajnpLrn'
    'uq/moIfnrb7jgIJxdW90ZSDlv4XpobvpgJDlrZfmkZjlvZXmiYDlvJXnlKggZXZpZGVuY2Ug54mH5q6177yMY2FyZF9pZCDlv4Xp'
    'obvmnaXoh6ror6Xor4Hmja7jgIIK5LiN54yc5rWL77yM5LiN5o6o5pat5oCn5qC844CB5YWz57O75oiW5Zac5aW977yM5LiN5oqK'
    '4oCc5oiR4oCd5oiW5YW25LuW5Lq655qE5LqL5a6e57uZIHRhcmdldOOAguS4jeaKiuS4gOasoeWFseWQjOa0u+WKqOaOqOaWreaI'
    'kOmVv+acn+eIseWlveOAguS4jeaKiuebuOWvueaXtumXtOaUueaIkOW5tOm+hOaIluWbuuWumueUn+aXpe+8m+WmguKAnOS4i+S4'
    'quaciOi/h+eUn+aXpeKAneWPquiDveS/neeVmei/meS4quivtOazle+8jOS4jeiDveiHhumAoOWFt+S9k+aXpeacn+OAguWOn+aW'
    'h+aYjuivtOKAnOmZiOiAgeW4iOaYr+aIkeWvvOW4iOKAneWPr+W7uuiuruKAnOWFs+ezuyAvIOWvvOW4iOKAne+8jOWOn+aWh+aY'
    'juivtOKAnOS5lOWugeWcqOa1t+WfjuWkp+Wtpuivu+eglOKAneWPr+W7uuiuruKAnOWtpuagoSAvIOa1t+WfjuWkp+WtpuKAneOA'
    'ggrlt7LmnIkgZmllbGRzIOS4reebuOWQjCBsYWJlbCDlkowgdmFsdWUg55qE5LiN6KaB5bu66K6u77yb5rKh5pyJ5piO56Gu5paw'
    '5LqL5a6e5bCx6L6T5Ye656m6IHN1Z2dlc3Rpb25zIOaVsOe7hOOAguS4jeiDveWboOS4uuWkmuS6uuWQjOWcuuWHuueOsOiAjOaO'
    'qOaWreWutuW6reaIluWQjOS6i+WFs+ezu+OAggrmraPlj43kvovvvJrigJzkuIvlkajlm5vopoHlkozlr7zluIjpmYjogIHluIjl'
    'vIDkvJrigJ3ihpIg5Y+q5pS244CM5YWz57O7IMK3IOWvvOW4iOOAje+8jOS4jeaUtuOAjOS8muiuruaXtumXtCDCtyDkuIvlkajl'
    'm5vjgI3miJbjgIzml6XnqIsgwrcg5byA5Lya44CN77yb4oCc5bCP5byg6L+Z5ZGo5Zyo6LW26K665paH4oCd4oaSIOS7gOS5iOmD'
    'veS4jeaUtu+8jOS4jeaOqOaWreS4k+S4muOAgeW5tOe6p+aIluW/meeijOeKtuaAge+8m+WPquacieWOn+aWh+WQjOaXtuaYjuWG'
    'meS6huS7lueahOS4k+S4miAvIOW5tOe6p+aXtu+8jOaJjeaPkOWPluivpeS4k+S4miAvIOW5tOe6p+OAggrkuKTpobnpu5jorqTo'
    'tYTmlpnnmoTlhpnms5Xlm7rlrprvvJoKLSDlkozmiJHnmoTlhbPns7vvvJpsYWJlbCDlhpnigJzlhbPns7vigJ3vvIx2YWx1ZSDl'
    'hpnljp/mlofph4znmoTlj6vms5XvvIzkvovlpoLigJzlr7zluIjigJ3igJzooajlp5DigJ3igJzoiI3lj4vigJ3igJzlkIzpl6ji'
    'gJ3vvJvlj6rlhpkgdGFyZ2V0IOWSjOKAnOaIkeKAneeahOWFs+ezu++8jOS4jeWGmSB0YXJnZXQg5ZKM5Yir5Lq655qE5YWz57O7'
    '44CCCi0g5oCn5Yir77yabGFiZWwg5YaZ4oCc5oCn5Yir4oCd77yMdmFsdWUg5Y+q6IO95piv4oCc55S34oCd5oiW4oCc5aWz4oCd'
    '44CC5L6d5o2u5Y+q6IO95piv56ew6LCT77yI5ZOl5ZOl44CB5aeQ5aeQ44CB5byf5byf44CB5aa55aa544CB5Y+U5Y+U44CB6Zi/'
    '5aeo44CB55S35pyL5Y+L44CB5aWz5pyL5Y+L44CB5aWz5ZCM5a2m44CB55S35ZCM5LqL44CB5biI5YWE44CB5biI5aeQ44CB5biI'
    '5byf44CB5biI5aa54oCm4oCm77yJ5oiW5Y6f5paH5piO6K+055qE5oCn5Yir77ybKirkuI3og73nlKjigJzku5bigJ3igJzlpbni'
    'gJ3liKTmlq0qKu+8iOeUqOaIt+W4uOeUqOivremfs+i+k+WFpe+8jOi/meS4pOS4quWtl+e7j+W4uOWGmemUme+8ieOAguaLv+S4'
    'jeWHhuWwseS4jeW7uuiuruOAggpmaWVsZHMg6YeM5bey57uP5pyJ4oCc5YWz57O74oCd5oiW4oCc5oCn5Yir4oCd55qE77yM5LiN'
    '5YaN5bu66K6u6L+Z5LiA6aG544CCCg=='
;

const _schemaB64 =
    'eyJ0eXBlIjoib2JqZWN0IiwiYWRkaXRpb25hbFByb3BlcnRpZXMiOmZhbHNlLCJwcm9wZXJ0aWVzIjp7InN1Z2dlc3Rpb25zIjp7'
    'InR5cGUiOiJhcnJheSIsIm1heEl0ZW1zIjo1LCJpdGVtcyI6eyJ0eXBlIjoib2JqZWN0IiwiYWRkaXRpb25hbFByb3BlcnRpZXMi'
    'OmZhbHNlLCJwcm9wZXJ0aWVzIjp7ImxhYmVsIjp7InR5cGUiOiJzdHJpbmcifSwidmFsdWUiOnsidHlwZSI6InN0cmluZyJ9LCJj'
    'YXJkX2lkIjp7InR5cGUiOiJzdHJpbmcifSwicXVvdGUiOnsidHlwZSI6InN0cmluZyJ9fSwicmVxdWlyZWQiOlsibGFiZWwiLCJ2'
    'YWx1ZSIsImNhcmRfaWQiLCJxdW90ZSJdfX19LCJyZXF1aXJlZCI6WyJzdWdnZXN0aW9ucyJdfQ=='
;
