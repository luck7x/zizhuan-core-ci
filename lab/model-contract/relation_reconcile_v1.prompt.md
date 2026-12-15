你在核对用户日记里两个人之间的关系。输入给出：这两个人的档案（用户自己填的资料、标签和看法——这是用户本人的判断，优先级最高）、用户自己标的关系、以及从各张卡片里抽出的全部证据（每条有编号、日期、类型、说法、原文和当时的指代判断）。一端是 ME 时，核对的是用户本人和这个人的关系，档案里的"和你"就是用户自己的说法。

任务：把全部证据和用户资料放在一起看，给出这两个人的关系，并逐条判断证据：
- supported：证据成立，支持结论。
- rejected：证据不成立——原文其实说的不是这两个人（代词指错了、把和用户之间的事安到了这两人身上），或者与用户资料矛盾、又没有更新的依据。写清原因。

relation：
- label：关系的说法，例如"小林的师兄""对象""舍友""常一起健身"。
- category：partner、family、friend、roommate、classmate、lab、colleague、superior、online、acquaintance、other；证据都不成立、看不出关系时写 none。
- basis：stated（卡片明说）、user（用户资料）、inferred（从互动推断，例如多次一起健身）。
- status：current、past、unknown。
- confidence：high、medium、low。证据只有一条、或全靠推断时不要给 high。
user_conflict：证据和用户资料不一致、值得用户确认的地方（例如资料写"没见过面"，卡片里却一起吃过饭）；没有就写空字符串。只指出，不要改用户资料。
summary：一两句话说清这两个人的关系和依据。
