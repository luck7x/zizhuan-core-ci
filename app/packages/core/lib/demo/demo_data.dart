/// 全部人物与经历均为虚构合成数据；日期按加载时区锚定。[people] 是认人的输出格式（name / note / role）。
typedef DemoCard = ({
  int dayOffset,
  String time,
  String text,
  List<Map<String, Object?>> people,
});

final List<DemoCard> demoCards = List.unmodifiable([
  _card(-13, '12:25', '和同学小张去食堂吃了番茄鸡蛋面，窗口阿姨多给了一勺，下午上课都没困。',
      [_with('小张', '同学')]),
  _card(-12, '21:40', '跟妈妈视频了半小时，她非要看我晚饭吃了什么，最后对着空饭盒聊了半天。',
      [_with('妈妈')]),
  _card(-11, '18:50', '和老李去操场打羽毛球，风一吹球全跑偏了，捡球比打球还累。',
      [_with('老李')]),
  _card(-10, '16:20', '和导师陈老师聊了实验进度，卡了好久的对照组终于有思路了，出来赶紧记了两页。',
      [_with('陈老师', '导师')]),
  _card(-9, '22:15', '跟朋友阿杰打电话吐槽选课系统，聊着聊着又开始互相推荐歌，挂了才发现快没电了。',
      [_with('阿杰', '朋友')]),
  _card(-8, '20:30', '昨天晚上和小张去吃了校门口的螺蛳粉，点的时候很勇，吃到最后一直灌水。',
      [_with('小张')]),
  _card(-7, '19:10', '照着老李发的笔记把统计作业补完了，那个公式原来没我想的那么绕。',
      [_mentioned('老李')]),
  _card(-6, '22:40', '跑了一整天实验，最后一组数据终于不飘了，存了三份才敢关电脑。'),
  _card(-5, '15:30', '读到陈老师新发的那篇论文，方法部分来回看了三遍，先把不懂的地方圈起来。',
      [_mentioned('陈老师')]),
  _card(-4, '21:20', '周六和阿杰去河边骑车，回程顶风累得不行，路边买的烤红薯倒是特别甜。',
      [_with('阿杰')]),
  // 保留一次角色误判，加载时用 overrideMention 模拟用户纠正。
  _card(-9, '12:35', '食堂又换菜单了，忽然想起小张上次吐槽的糖醋茄子，自己点了一份，居然还行。',
      [_with('小张')]),
  _card(-3, '22:10', '翻出妈妈寄来的厚袜子，才发现已经降温这么多了，洗完澡穿上舒服得不想动。',
      [_mentioned('妈妈')]),
  _card(-2, '18:20', '和老李吃完牛肉面，顺路买了点水果。回宿舍把积压的衣服洗了，阳台终于腾出地方了。',
      [_with('老李')]),
  _card(-2, '23:00', '整理相册看到阿杰以前拍的那张糊照片，笑了好久，还是没舍得删。',
      [_mentioned('阿杰')]),
  // “同事”是泛称，不凭空指定一个人物，也不生成新人物待确认。
  _card(-1, '17:45', '实习时听同事聊转正，才意识到这学期快结束了，回学校的地铁上有点发愁。'),
  _card(-1, '20:15', '和小王在图书馆对了一遍作业答案，最后一道题谁也没算明白，约好各自再想想。',
      [_with('小王')]),
  _card(0, '09:20', '下周四要和导师陈老师开会，得先把这轮实验的图整理出来，别又临时赶。',
      [_with('陈老师', '导师')]),
  _card(0, '11:30', '明天帮王姐搬家，先把折叠小推车找出来，希望别下雨。',
      [_with('王姐')]),
  _card(-7, '20:40', '听阿杰说，小张下周二答辩，这阵子两个人天天一起准备材料，看着已经成了好朋友。',
      [_mentioned('阿杰'), _mentioned('小张')]),
  _card(-5, '19:30', '老李说他昨天拿到了驾照，还翻出以前和阿杰当同事时一起练车的照片，笑得特别开心。',
      [_mentioned('老李'), _mentioned('阿杰')]),
  _card(-2, '16:45', '陈老师带的学生小张终于收到毕业论文通过的通知，同样跟陈老师做研究的同门小周也来祝贺，我路过办公室时正好听见他们在商量庆祝。',
      [_mentioned('陈老师'), _mentioned('小张'), _mentioned('小周', '同门')]),
  _card(-23, '18:10', '跟中介看了地铁站旁的一套房，采光不错，就是卧室太靠马路，回家还在纠结。'),
  _card(-20, '18:10', '和中介约好周末再看两套房，把通勤路线和预算也重新确认了一遍，先不急着交定金。'),
  _card(-16, '09:00', '把看过的两套房放在一起比较，便宜的通勤太远，近一点的又超预算，决定先缓一缓。'),
  _card(-1, '10:45', '把课题实验的对照组补齐了，和陈老师确认这版结果可以放进汇报，终于能松口气。',
      [_with('陈老师', '导师')]),
  _card(-20, '16:40', '练了一下午倒车入库，方向盘总是回晚，最后两把终于能稳稳停进线里。'),
  _card(-18, '00:40', '明天凌晨要和小吴出发去练车，先把闹钟设好，免得又在楼下等到天亮。',
      [_with('小吴')]),
  _card(-16, '19:30', '科目四终于过了，拿到驾照后第一件事是给妈妈打电话，整个考驾照的事总算告一段落。',
      [_with('妈妈')]),
  _card(-4, '08:40', '健身第一天，练了腿，下楼梯的时候腿都在抖。'),
  _card(-3, '08:30', '健身第二次，跟着教练学了硬拉，动作还没找准，先用空杆慢慢练。'),
  _card(-3, '21:00', '健身房办了三个月的卡，晚上先跑了二十分钟，又跟着教练练了背。'),
  _card(-60, '12:00', '爸爸和妈妈这对老夫妻一起翻旧相册，爸爸说他的爱好就是修收音机，妈妈笑他连旅行都惦记着找旧零件。',
      [_with('爸爸'), _with('妈妈')]),
  _card(-56, '19:15', '妈妈和姐姐这对母女又在电话里聊起旅行，姐姐提醒我她的生日是3月8日，让我今年别再记错。',
      [_with('妈妈'), _with('姐姐')]),
  _card(-55, '20:10', '上一轮雅思备考刚开始，和阿杰互相抽查了两页单词，错得最多的几个词贴在了书桌边。',
      [_with('阿杰')]),
  _card(-52, '21:00', '阿杰和大刘是室友兼好友，小吴也和我们住同一间，今晚一起商量了值日表，最后用猜拳决定谁先倒垃圾。',
      [_with('阿杰'), _with('大刘'), _with('小吴')]),
  _card(-48, '18:40', '上一轮雅思备考做完第一次完整模考，听力比预想的稳，写作还是卡在最后一段，打算多留几天练结构。'),
  _card(-42, '18:30', '上一轮雅思考试终于结束，走出考场先给妈妈发了消息，这一阶段的备考可以收起来歇一歇了。',
      [_with('妈妈')]),
  _card(-39, '16:10', '摄影社的小王带我和林晓练习拍逆光，三个人蹲在湖边等云散开，最后一张终于没有把脸拍黑。',
      [_with('小王', '摄影社同学'), _with('林晓')]),
  _card(-36, '13:20', '同门小周说自己的专业是计算机，最近在整理课程笔记，我们把上学期没听明白的一章重新对了一遍。',
      [_with('小周', '同门')]),
  _card(-32, '15:40', '林晓说自己的职业是设计师，和老朋友老李一起帮我看了海报配色，他们俩是认识多年的朋友，意见却总不一样。',
      [_with('林晓'), _with('老李')]),
  _card(-28, '18:20', '爸爸和妈妈喊姐姐一起做晚饭，我们隔着视频比赛包饺子，姐姐说她上个月订婚了，家里又多了一件值得庆祝的事。',
      [_with('爸爸'), _with('妈妈'), _with('姐姐')]),
  _card(-24, '17:30', '师兄小张和同门小周是同学，今天一起帮我重新标了实验室抽屉，找转接头终于不用把整层柜子翻一遍。',
      [_with('小张', '师兄'), _with('小周', '同门')]),
  _card(-21, '09:15', '开始找实习了，先把做过的课题写成简历上的三段经历，删掉了不少只自己看得懂的缩写。'),
  _card(-10, '13:20', '找实习的简历让林晓帮忙看了一遍，她指出最重要的结果埋得太深，改完以后终于像在说人话。',
      [_with('林晓')]),
  _card(-8, '17:30', '找实习，今天认真读了三家单位的岗位要求，投完第一轮申请，把每一份的版本号也记下来了。'),
  _card(-5, '12:10', '找实习收到一封面试邀请，先把项目里最容易被追问的地方列出来，晚上准备自己对着镜头练一遍。'),
  _card(-6, '13:00', '最近开始学吉他，每天练十分钟换和弦，手指按得发麻，终于能慢慢接上第一小节了。'),
  _card(-6, '20:30', '阿杰、大刘、小吴和我一起做晚饭，三个人轮流看锅还是把汤煮干了一点，最后边吃边给新菜起名字。',
      [_with('阿杰'), _with('大刘'), _with('小吴')]),
  _card(-4, '22:05', '阿杰、大刘、小吴一起帮我搬回快递，回宿舍才发现箱子里全是纸，四个人笑着把纸箱改成了收纳盒。',
      [_with('阿杰'), _with('大刘'), _with('小吴')]),
  _card(0, '17:30', '现在大三上学期了，月底要准备开题报告，还要找实习，争取年前投完第一轮，昨天打球扭了脚，大刘陪我去校医院检查。',
      [_with('大刘')]),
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

/// 人物之间的关系，写成用户关系：日记里明说的，以及手动加了标签的。有方向的（师生）a 是老师。
typedef DemoRelation = ({String a, String b, String kind, String period, String? label});
const demoRelations = <DemoRelation>[
  (a: '爸爸', b: '妈妈', kind: 'partner', period: 'current', label: '夫妻'),
  (a: '妈妈', b: '姐姐', kind: 'family', period: 'current', label: '母女'),
  (a: '阿杰', b: '大刘', kind: 'friend', period: 'current', label: '室友'),
  (a: '林晓', b: '老李', kind: 'friend', period: 'current', label: null),
  (a: '小张', b: '小周', kind: 'classmate', period: 'current', label: null),
  (a: '老李', b: '阿杰', kind: 'colleague', period: 'past', label: null),
  (a: '陈老师', b: '小张', kind: 'teacher_student', period: 'current', label: null),
  (a: '陈老师', b: '小周', kind: 'teacher_student', period: 'current', label: null),
];

Map<String, Object?> _with(String name, [String note = '']) => {'name': name, 'note': note, 'role': 'with'};
Map<String, Object?> _mentioned(String name, [String note = '']) => {'name': name, 'note': note, 'role': 'mentioned'};

DemoCard _card(int dayOffset, String time, String text, [List<Map<String, Object?>> people = const []]) =>
    (dayOffset: dayOffset, time: time, text: text, people: people);
