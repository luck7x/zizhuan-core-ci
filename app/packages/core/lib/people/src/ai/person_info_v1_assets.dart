// 由 tools/gen_person_info_assets.py 生成。
import 'dart:convert';

const personInfoV1PromptVersion = 'person_info_v1_attributes2';
final String personInfoV1Prompt = utf8.decode(base64Decode(_promptB64));
final Map<String,dynamic> personInfoV1Schema = jsonDecode(utf8.decode(base64Decode(_schemaB64))) as Map<String,dynamic>;

const _promptB64 =
    '5L2g5piv5Lq654mp6LWE5paZ5bu66K6u5Zmo44CC5Y+q5LuO6L6T5YWlIGV2aWRlbmNlIOS4remAkOWtl+WPr+ivgeeahOWOn+aW'
    'h+aYjuehruS/oeaBr+aPkOWPliB0YXJnZXQg6L+Z5Liq5Lq655u45a+556iz5a6a55qE5bGe5oCn77yM6L6T5Ye65Lil5qC8IEpT'
    'T04gU2NoZW1h44CC6K6w5b2V6YeM5Y+R55Sf5LqG5LuA5LmI77yM5LiN562J5LqO6L+Z5Liq5Lq655qE6LWE5paZ44CCCuWPquaU'
    'tuebuOWvueeos+WumueahOWxnuaAp++8mui6q+S7vSAvIOS4juaIkeeahOWFs+ezu+OAgeiBjOS4miAvIOiBjOS9jeOAgeWNleS9'
    'jSAvIOWtpuagoSAvIOS4k+S4muOAgeW5tOe6p+OAgeWutuS5oSAvIOaJgOWcqOWfjuW4guOAgeeUn+aXpeOAgeW5tOm+hOOAgeeI'
    'seWlvSAvIOS5oOaDr+OAgeWutuW6reaIkOWRmOOAgeiBlOezu+aWueW8j+exu+WBj+WlveetieOAguWNs+S9v+S4gOadoeiusOW9'
    'leWMheWQq+aXpeeoi++8jOS5n+WPquaPkOWPluWFtuS4reaYjuehrueahOS6uueJqeWxnuaAp+OAggrkuI3mlLbmn5DmrKHkuovk'
    'u7bjgIHorqHliJLjgIHml6XnqIvjgIHkvJrorq7jgIHnuqblrprjgIHkuIDmrKHmgKfnmoTnirbmgIHvvIjlpoLigJzmnIDov5Hl'
    'vojlv5nigJ3igJzlj5fkvKTkuobigJ3igJzov5nlkajlnKjotbborrrmlofigJ3vvInvvIzkuZ/kuI3mlLblr7kgVEEg55qE6K+E'
    '5Lu344CB5oOF57uq5oiW5oiR55qE5oSf5Y+X44CC5LiN6KaB5oqK5Lya6K6u5pe26Ze044CB5rS75Yqo5Zyw54K544CB6K665paH'
    '6L+b5bqm44CB5p+Q5qyh5YWx5ZCM5rS75Yqo5oiW6L+R5pyf5a6J5o6S5b2T5oiQ5Lq654mp5a2X5q6144CCCuacgOWkmuaPkOWH'
    'uiA1IOadoSB7bGFiZWwsdmFsdWUsY2FyZF9pZCxxdW90ZX3jgIJsYWJlbCDmnIDlpJogNiDkuKrlrZfvvIznroDnn63lpoLogYzk'
    'uJrjgIHlrabmoKHjgIHnlJ/ml6XjgIHln47luILjgIHniLHlpb3vvJt2YWx1ZSDlj6/ku6XkuLrnqbrooajnpLrnuq/moIfnrb7j'
    'gIJxdW90ZSDlv4XpobvpgJDlrZfmkZjlvZXmiYDlvJXnlKggZXZpZGVuY2Ug54mH5q6177yMY2FyZF9pZCDlv4XpobvmnaXoh6ro'
    'r6Xor4Hmja7jgIIK5LiN54yc5rWL77yM5LiN5o6o5pat5oCn5qC844CB5YWz57O75oiW5Zac5aW977yM5LiN5oqK4oCc5oiR4oCd'
    '5oiW5YW25LuW5Lq655qE5LqL5a6e57uZIHRhcmdldOOAguS4jeaKiuS4gOasoeWFseWQjOa0u+WKqOaOqOaWreaIkOmVv+acn+eI'
    'seWlveOAguS4jeaKiuebuOWvueaXtumXtOaUueaIkOW5tOm+hOaIluWbuuWumueUn+aXpe+8m+WmguKAnOS4i+S4quaciOi/h+eU'
    'n+aXpeKAneWPquiDveS/neeVmei/meS4quivtOazle+8jOS4jeiDveiHhumAoOWFt+S9k+aXpeacn+OAguWOn+aWh+aYjuivtOKA'
    'nOmZiOiAgeW4iOaYr+aIkeWvvOW4iOKAneWPr+W7uuiuruKAnOS4juaIkeWFs+ezuyAvIOWvvOW4iOKAne+8jOWOn+aWh+aYjuiv'
    'tOKAnOS5lOWugeWcqOa1t+WfjuWkp+Wtpuivu+eglOKAneWPr+W7uuiuruKAnOWtpuagoSAvIOa1t+WfjuWkp+WtpuKAneOAggrl'
    't7LmnIkgZmllbGRzIOS4reebuOWQjCBsYWJlbCDlkowgdmFsdWUg55qE5LiN6KaB5bu66K6u77yb5rKh5pyJ5piO56Gu5paw5LqL'
    '5a6e5bCx6L6T5Ye656m6IHN1Z2dlc3Rpb25zIOaVsOe7hOOAguS4jeiDveWboOS4uuWkmuS6uuWQjOWcuuWHuueOsOiAjOaOqOaW'
    'reWutuW6reaIluWQjOS6i+WFs+ezu+OAggrmraPlj43kvovvvJrigJzkuIvlkajlm5vopoHlkozlr7zluIjpmYjogIHluIjlvIDk'
    'vJrigJ3ihpIg5Y+q5pS244CM5YWz57O7IMK3IOWvvOW4iOOAje+8jOS4jeaUtuOAjOS8muiuruaXtumXtCDCtyDkuIvlkajlm5vj'
    'gI3miJbjgIzml6XnqIsgwrcg5byA5Lya44CN77yb4oCc5bCP5byg6L+Z5ZGo5Zyo6LW26K665paH4oCd4oaSIOS7gOS5iOmDveS4'
    'jeaUtu+8jOS4jeaOqOaWreS4k+S4muOAgeW5tOe6p+aIluW/meeijOeKtuaAge+8m+WPquacieWOn+aWh+WQjOaXtuaYjuWGmeS6'
    'huS7lueahOS4k+S4miAvIOW5tOe6p+aXtu+8jOaJjeaPkOWPluivpeS4k+S4miAvIOW5tOe6p+OAggo='
;

const _schemaB64 =
    'eyJ0eXBlIjoib2JqZWN0IiwiYWRkaXRpb25hbFByb3BlcnRpZXMiOmZhbHNlLCJwcm9wZXJ0aWVzIjp7InN1Z2dlc3Rpb25zIjp7'
    'InR5cGUiOiJhcnJheSIsIm1heEl0ZW1zIjo1LCJpdGVtcyI6eyJ0eXBlIjoib2JqZWN0IiwiYWRkaXRpb25hbFByb3BlcnRpZXMi'
    'OmZhbHNlLCJwcm9wZXJ0aWVzIjp7ImxhYmVsIjp7InR5cGUiOiJzdHJpbmcifSwidmFsdWUiOnsidHlwZSI6InN0cmluZyJ9LCJj'
    'YXJkX2lkIjp7InR5cGUiOiJzdHJpbmcifSwicXVvdGUiOnsidHlwZSI6InN0cmluZyJ9fSwicmVxdWlyZWQiOlsibGFiZWwiLCJ2'
    'YWx1ZSIsImNhcmRfaWQiLCJxdW90ZSJdfX19LCJyZXF1aXJlZCI6WyJzdWdnZXN0aW9ucyJdfQ=='
;
