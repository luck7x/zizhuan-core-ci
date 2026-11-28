/// 全部人物与经历均为虚构合成数据；日期按加载时区锚定，抽取复用合法 v3 格式。
typedef DemoCard = ({
  int dayOffset,
  String time,
  String text,
  Map<String, Object?> extraction,
});

final List<DemoCard> demoCards = List.unmodifiable([
  _card(-13, '12:25', [
    _event('和同学小张去食堂吃了番茄鸡蛋面，窗口阿姨多给了一勺，下午上课都没困。', '和小张吃午饭', mentions: [_mention('p1')]),
  ], people: [_person('p1', '小张', '同学')]),
  _card(-12, '21:40', [
    _event('跟妈妈视频了半小时，她非要看我晚饭吃了什么，最后对着空饭盒聊了半天。', '和妈妈视频聊天', mentions: [_mention('p1')]),
  ], people: [_person('p1', '妈妈')]),
  _card(-11, '18:50', [
    _event('和老李去操场打羽毛球，风一吹球全跑偏了，捡球比打球还累。', '和老李打羽毛球', mentions: [_mention('p1')]),
  ], people: [_person('p1', '老李')]),
  _card(-10, '16:20', [
    _event('和导师陈老师聊了实验进度，卡了好久的对照组终于有思路了，出来赶紧记了两页。', '和陈老师讨论实验', mentions: [_mention('p1')]),
  ], people: [_person('p1', '陈老师', '导师')]),
  _card(-9, '22:15', [
    _event('跟朋友阿杰打电话吐槽选课系统，聊着聊着又开始互相推荐歌，挂了才发现快没电了。', '和阿杰打电话', mentions: [_mention('p1')]),
  ], people: [_person('p1', '阿杰', '朋友')]),
  _card(-8, '20:30', [
    _event('昨天晚上和小张去吃了校门口的螺蛳粉，点的时候很勇，吃到最后一直灌水。', '和小张吃螺蛳粉', mentions: [_mention('p1')], when: '昨天晚上'),
  ], people: [_person('p1', '小张')]),
  _card(-7, '19:10', [
    _event('照着老李发的笔记把统计作业补完了，那个公式原来没我想的那么绕。', '参考老李的笔记写作业', mentions: [_mention('p1', 'mentioned')]),
  ], people: [_person('p1', '老李')]),
  _card(-6, '22:40', [
    _event('跑了一整天实验，最后一组数据终于不飘了，存了三份才敢关电脑。', '跑实验并备份数据'),
  ]),
  _card(-5, '15:30', [
    _event('读到陈老师新发的那篇论文，方法部分来回看了三遍，先把不懂的地方圈起来。', '阅读陈老师的论文', mentions: [_mention('p1', 'mentioned')]),
  ], people: [_person('p1', '陈老师')]),
  _card(-4, '21:20', [
    _event('周六和阿杰去河边骑车，回程顶风累得不行，路边买的烤红薯倒是特别甜。', '和阿杰骑车', mentions: [_mention('p1')], when: '周六'),
  ], people: [_person('p1', '阿杰')]),
  // 保留一次角色误判，加载时用 overrideMention 模拟用户纠正。
  _card(-9, '12:35', [
    _event('食堂又换菜单了，忽然想起小张上次吐槽的糖醋茄子，自己点了一份，居然还行。', '吃饭时想起小张的吐槽', mentions: [_mention('p1')]),
  ], people: [_person('p1', '小张')]),
  _card(-3, '22:10', [
    _event('翻出妈妈寄来的厚袜子，才发现已经降温这么多了，洗完澡穿上舒服得不想动。', '翻出妈妈寄来的厚袜子', mentions: [_mention('p1', 'mentioned')]),
  ], people: [_person('p1', '妈妈')]),
  _card(-2, '18:20', [
    _event('和老李吃完牛肉面，顺路买了点水果。', '和老李吃面买水果', mentions: [_mention('p1')]),
    _event('回宿舍把积压的衣服洗了，阳台终于腾出地方了。', '回宿舍洗衣服'),
  ], people: [_person('p1', '老李')]),
  _card(-2, '23:00', [
    _event('整理相册看到阿杰以前拍的那张糊照片，笑了好久，还是没舍得删。', '整理相册想起阿杰', mentions: [_mention('p1', 'mentioned')]),
  ], people: [_person('p1', '阿杰')]),
  // “同事”是泛称，不凭空指定一个人物，也不生成新人物待确认。
  _card(-1, '17:45', [
    _event('实习时听同事聊转正，才意识到这学期快结束了，回学校的地铁上有点发愁。', '实习后想到学期将尽'),
  ]),
  _card(-1, '20:15', [
    _event('和小王在图书馆对了一遍作业答案，最后一道题谁也没算明白，约好各自再想想。', '和小王核对作业', mentions: [_mention('p1')]),
  ], people: [_person('p1', '小王')]),
  _card(0, '09:20', [
    _event('下周四要和导师陈老师开会，得先把这轮实验的图整理出来，别又临时赶。', '计划和陈老师开会', tense: 'planned', mentions: [_mention('p1')], when: '下周四'),
  ], people: [_person('p1', '陈老师', '导师')]),
  _card(0, '11:30', [
    _event('明天帮王姐搬家，先把折叠小推车找出来，希望别下雨。', '计划帮王姐搬家', tense: 'planned', mentions: [_mention('p1')], when: '明天'),
  ], people: [_person('p1', '王姐')]),
  _card(-7, '20:40', [
    _event('听阿杰说，小张下周二答辩，这阵子两个人天天一起准备材料，看着已经成了好朋友。', '听阿杰聊小张的答辩和近况',
        mentions: [_mention('p1', 'mentioned'), _mention('p2', 'mentioned')],
        timeMentions: [{'surface': '下周二', 'occurrence': 1, 'role': 'when', 'target': 'm1'}]),
  ], people: [_person('p1', '阿杰'), _person('p2', '小张')],
      milestones: [{'ref': 'm1', 'persons': ['p2'], 'title': '答辩', 'segment': 0}],
      relations: [{'a': 'p1', 'b': 'p2', 'kind': 'friend', 'basis': 'inferred', 'period': 'current', 'segment': 0}]),
  _card(-5, '19:30', [
    _event('老李说他昨天拿到了驾照，还翻出以前和阿杰当同事时一起练车的照片，笑得特别开心。', '听老李说拿到驾照',
        mentions: [_mention('p1', 'mentioned'), _mention('p2', 'mentioned')],
        timeMentions: [{'surface': '昨天', 'occurrence': 1, 'role': 'when', 'target': 'm1'}]),
  ], people: [_person('p1', '老李'), _person('p2', '阿杰')],
      milestones: [{'ref': 'm1', 'persons': ['p1'], 'title': '拿到驾照', 'segment': 0}],
      relations: [{'a': 'p1', 'b': 'p2', 'kind': 'colleague', 'basis': 'explicit', 'period': 'past', 'segment': 0}]),
  _card(-2, '16:45', [
    _event('陈老师带的学生小张终于收到毕业论文通过的通知，同样跟陈老师做研究的同门小周也来祝贺，我路过办公室时正好听见他们在商量庆祝。', '听说小张毕业论文通过',
        mentions: [_mention('p1', 'mentioned'), _mention('p2', 'mentioned'), _mention('p3', 'mentioned')]),
  ], people: [_person('p1', '陈老师'), _person('p2', '小张'), _person('p3', '小周', '同门')],
      milestones: [{'ref': 'm1', 'persons': ['p2'], 'title': '毕业论文通过', 'segment': 0}],
      relations: [{'a': 'p1', 'b': 'p2', 'kind': 'teacher_student', 'basis': 'explicit', 'period': 'current', 'segment': 0},
        {'a': 'p1', 'b': 'p3', 'kind': 'teacher_student', 'basis': 'explicit', 'period': 'current', 'segment': 0}]),
  _card(-23, '18:10', [
    _event('跟中介看了地铁站旁的一套房，采光不错，就是卧室太靠马路，回家还在纠结。', '看了地铁站旁的一套房'),
  ]),
  _card(-20, '18:10', [
    _event('和中介约好周末再看两套房，把通勤路线和预算也重新确认了一遍，先不急着交定金。', '约看房并确认预算'),
  ]),
  _card(-16, '09:00', [
    _event('把看过的两套房放在一起比较，便宜的通勤太远，近一点的又超预算，决定先缓一缓。', '比较两套房后暂缓决定'),
  ]),
  _card(-1, '10:45', [
    _event('把课题实验的对照组补齐了，和陈老师确认这版结果可以放进汇报，终于能松口气。', '完成课题实验对照组', mentions: [_mention('p1')]),
  ], people: [_person('p1', '陈老师', '导师')]),
  _card(-20, '16:40', [
    _event('练了一下午倒车入库，方向盘总是回晚，最后两把终于能稳稳停进线里。', '练习倒车入库'),
  ]),
  _card(-18, '00:40', [
    _event('明天凌晨要和小吴出发去练车，先把闹钟设好，免得又在楼下等到天亮。', '计划凌晨和小吴练车',tense:'planned',mentions:[_mention('p1')],when:'明天凌晨'),
  ],people:[_person('p1','小吴')]),
  _card(-16, '19:30', [
    _event('科目四终于过了，拿到驾照后第一件事是给妈妈打电话，整个考驾照的事总算告一段落。', '通过科目四拿到驾照', mentions: [_mention('p1')]),
  ], people: [_person('p1', '妈妈')]),
  _card(-4, '08:40', [
    _event('健身第一天，练了腿，下楼梯的时候腿都在抖。', '健身：练腿', hint: 'possible'),
  ]),
  _card(-3, '08:30', [
    _event('健身第二次，跟着教练学了硬拉，动作还没找准，先用空杆慢慢练。', '健身：学硬拉', hint: 'possible'),
  ]),
  _card(-3, '21:00', [
    _event('健身房办了三个月的卡，晚上先跑了二十分钟，又跟着教练练了背。', '健身：办卡练背', hint: 'possible'),
  ]),
  _card(-60, '12:00', [
    _event('爸爸和妈妈这对老夫妻一起翻旧相册，爸爸说他的爱好就是修收音机，妈妈笑他连旅行都惦记着找旧零件。', '和爸爸妈妈翻旧相册', mentions: [_mention('p1'),_mention('p2')]),
  ], people: [_person('p1','爸爸'),_person('p2','妈妈')],
    relations: [{'a':'p1','b':'p2','kind':'partner','basis':'explicit','period':'current','segment':0}]),
  _card(-56, '19:15', [
    _event('妈妈和姐姐这对母女又在电话里聊起旅行，姐姐提醒我她的生日是3月8日，让我今年别再记错。', '和妈妈姐姐聊生日和旅行', mentions: [_mention('p1'),_mention('p2')]),
  ], people: [_person('p1','妈妈'),_person('p2','姐姐')],
    relations: [{'a':'p1','b':'p2','kind':'family','basis':'explicit','period':'current','segment':0}]),
  _card(-55, '20:10', [
    _event('上一轮雅思备考刚开始，和阿杰互相抽查了两页单词，错得最多的几个词贴在了书桌边。', '上一轮雅思：背单词', mentions: [_mention('p1')]),
  ], people:[_person('p1','阿杰')]),
  _card(-52, '21:00', [
    _event('阿杰和大刘是室友兼好友，小吴也和我们住同一间，今晚一起商量了值日表，最后用猜拳决定谁先倒垃圾。', '室友商量值日表', mentions:[_mention('p1'),_mention('p2'),_mention('p3')]),
  ], people:[_person('p1','阿杰'),_person('p2','大刘'),_person('p3','小吴')],
    relations:[{'a':'p1','b':'p2','kind':'friend','basis':'explicit','period':'current','segment':0}]),
  _card(-48, '18:40', [
    _event('上一轮雅思备考做完第一次完整模考，听力比预想的稳，写作还是卡在最后一段，打算多留几天练结构。', '上一轮雅思：完整模考'),
  ]),
  _card(-42, '18:30', [
    _event('上一轮雅思考试终于结束，走出考场先给妈妈发了消息，这一阶段的备考可以收起来歇一歇了。', '上一轮雅思：考试结束', mentions:[_mention('p1')]),
  ], people:[_person('p1','妈妈')]),
  _card(-39, '16:10', [
    _event('摄影社的小王带我和林晓练习拍逆光，三个人蹲在湖边等云散开，最后一张终于没有把脸拍黑。', '和摄影社小王林晓拍照', mentions:[_mention('p1'),_mention('p2')]),
  ], people:[_person('p1','小王','摄影社同学'),_person('p2','林晓')]),
  _card(-36, '13:20', [
    _event('同门小周说自己的专业是计算机，最近在整理课程笔记，我们把上学期没听明白的一章重新对了一遍。', '和小周整理课程笔记', mentions:[_mention('p1')]),
  ], people:[_person('p1','小周','同门')]),
  _card(-32, '15:40', [
    _event('林晓说自己的职业是设计师，和老朋友老李一起帮我看了海报配色，他们俩是认识多年的朋友，意见却总不一样。', '林晓和老李帮我看海报', mentions:[_mention('p1'),_mention('p2')]),
  ], people:[_person('p1','林晓'),_person('p2','老李')],
    relations:[{'a':'p1','b':'p2','kind':'friend','basis':'explicit','period':'current','segment':0}]),
  _card(-28, '18:20', [
    _event('爸爸和妈妈喊姐姐一起做晚饭，我们隔着视频比赛包饺子，姐姐说她上个月订婚了，家里又多了一件值得庆祝的事。', '和家人包饺子听姐姐订婚', mentions:[_mention('p1'),_mention('p2'),_mention('p3')],
      timeMentions:[{'surface':'上个月','occurrence':1,'role':'when','target':'m1'}]),
  ], people:[_person('p1','爸爸'),_person('p2','妈妈'),_person('p3','姐姐')],
    milestones:[{'ref':'m1','persons':['p3'],'title':'订婚','segment':0}]),
  _card(-24, '17:30', [
    _event('师兄小张和同门小周是同学，今天一起帮我重新标了实验室抽屉，找转接头终于不用把整层柜子翻一遍。', '和小张小周整理实验室', mentions:[_mention('p1'),_mention('p2')]),
  ], people:[_person('p1','小张','师兄'),_person('p2','小周','同门')],
    relations:[{'a':'p1','b':'p2','kind':'classmate','basis':'explicit','period':'current','segment':0}]),
  _card(-21, '09:15', [
    _event('开始找实习了，先把做过的课题写成简历上的三段经历，删掉了不少只自己看得懂的缩写。', '找实习：整理简历', hint:'possible'),
  ]),
  _card(-10, '13:20', [
    _event('找实习的简历让林晓帮忙看了一遍，她指出最重要的结果埋得太深，改完以后终于像在说人话。', '找实习：修改简历', mentions:[_mention('p1')], hint:'possible'),
  ], people:[_person('p1','林晓')]),
  _card(-8, '17:30', [
    _event('找实习，今天认真读了三家单位的岗位要求，投完第一轮申请，把每一份的版本号也记下来了。', '找实习：投递第一轮',hint:'possible'),
  ]),
  _card(-5, '12:10', [
    _event('找实习收到一封面试邀请，先把项目里最容易被追问的地方列出来，晚上准备自己对着镜头练一遍。', '找实习：准备面试',hint:'possible'),
  ]),
  _card(-6, '13:00', [
    _event('最近开始学吉他，每天练十分钟换和弦，手指按得发麻，终于能慢慢接上第一小节了。', '开始学吉他',tense:'ongoing',hint:'possible'),
  ]),
  _card(-6, '20:30', [
    _event('阿杰、大刘、小吴和我一起做晚饭，三个人轮流看锅还是把汤煮干了一点，最后边吃边给新菜起名字。', '室友一起做晚饭',mentions:[_mention('p1'),_mention('p2'),_mention('p3')]),
  ], people:[_person('p1','阿杰'),_person('p2','大刘'),_person('p3','小吴')]),
  _card(-4, '22:05', [
    _event('阿杰、大刘、小吴一起帮我搬回快递，回宿舍才发现箱子里全是纸，四个人笑着把纸箱改成了收纳盒。', '室友一起搬快递',mentions:[_mention('p1'),_mention('p2'),_mention('p3')]),
  ], people:[_person('p1','阿杰'),_person('p2','大刘'),_person('p3','小吴')]),
  _card(0, '17:30', [
    _event('现在大三上学期了，月底要准备开题报告，','准备开题报告',tense:'ongoing',hint:'possible',
      timeMentions:[{'surface':'月底','occurrence':1,'role':'deadline','target':'event'}]),
    _event('还要找实习，争取年前投完第一轮，','找实习',tense:'ongoing',hint:'possible',
      timeMentions:[{'surface':'年前','occurrence':1,'role':'deadline','target':'event'}]),
    _event('昨天打球扭了脚，大刘陪我去校医院检查。','扭脚后由大刘陪同就医',mentions:[_mention('p1')],when:'昨天'),
  ], people:[_person('p1','大刘')]),
]);

const demoConfirmedNames = ['小张','老李','妈妈','阿杰','陈老师','小周','大刘','小吴','爸爸','姐姐','林晓','小王'];

typedef DemoThread = ({String name, int createdDayOffset, bool ended,
  List<({String cardPrefix, int ordinal, String kind, bool isKey})> links});

final List<DemoThread> demoThreads = [
  (name: '课题实验', createdDayOffset: -13, ended: false, links: [
    (cardPrefix: '和导师陈老师聊了实验进度', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '跑了一整天实验', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '读到陈老师新发的那篇论文', ordinal: 0, kind: 'mention', isKey: false),
    (cardPrefix: '把课题实验的对照组补齐了', ordinal: 0, kind: 'progress', isKey: true),
    (cardPrefix: '现在大三上学期了', ordinal: 0, kind: 'progress', isKey: false),
  ]),
  (name: '找房子', createdDayOffset: -23, ended: false, links: [
    (cardPrefix: '跟中介看了地铁站旁的一套房', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '和中介约好周末再看两套房', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '把看过的两套房放在一起比较', ordinal: 0, kind: 'progress', isKey: false),
  ]),
  (name: '找实习', createdDayOffset: -22, ended: false, links: [
    (cardPrefix: '开始找实习了', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '找实习的简历', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '找实习，今天认真', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '找实习收到', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '现在大三上学期了', ordinal: 1, kind: 'progress', isKey: false),
  ]),
  (name: '雅思', createdDayOffset: -55, ended: true, links: [
    (cardPrefix: '上一轮雅思备考刚开始', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '上一轮雅思备考做完', ordinal: 0, kind: 'progress', isKey: false),
    (cardPrefix: '上一轮雅思考试', ordinal: 0, kind: 'progress', isKey: false),
  ]),
];

typedef _DemoEvent = ({String text, Map<String, Object?> result});

Map<String, Object?> _person(String ref, String surface, [String descriptor = '']) => {
  'ref': ref, 'surface': surface, 'descriptor': descriptor,
};

Map<String, Object?> _mention(String person, [String role = 'participant']) => {
  'person': person, 'role': role,
};

_DemoEvent _event(String text, String summary, {
  String tense = 'past',
  String hint = 'none',
  List<Map<String, Object?>> mentions = const [],
  String? when,
  List<Map<String, Object?>> timeMentions = const [],
}) => (
  text: text,
  result: {
    'summary': summary,
    'tense': tense,
    'mentions': mentions,
    'time_mentions': [
      if (when != null) {'surface': when, 'occurrence': 1, 'role': 'when', 'target': 'event'},
      ...timeMentions,
    ],
    'self_project_hint': hint,
  },
);

DemoCard _card(int dayOffset, String time, List<_DemoEvent> events, {
  List<Map<String, Object?>> people = const [],
  List<Map<String, Object?>> milestones = const [],
  List<Map<String, Object?>> relations = const [],
}) => (
  dayOffset: dayOffset,
  time: time,
  text: events.map((event) => event.text).join(),
  extraction: {
    'segments': [for (final event in events) {'text': event.text}],
    'people': people,
    'events': [for (var i = 0; i < events.length; i++) {'segment': i, ...events[i].result}],
    'milestones': milestones,
    'relations': relations,
  },
);
