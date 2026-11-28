import 'package:timezone/data/latest.dart' as tzdata;

/// 载入时区数据库（时间规则与归属日计算需要）。进程启动时调用一次。
void initTimeZones() => tzdata.initializeTimeZones();
