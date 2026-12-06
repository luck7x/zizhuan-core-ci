// 当前有效的人物结果（docs/extraction-retire-plan.md §4"有效规则"）：只在这里定义一次，读取方一律用它，不各写各的条件。

/// 接在 FROM 后面，别名固定：m = card_people，st = card_people_state，c = cards。
/// 三处都要对上：人物结果的版本 = 观察的版本 = 卡片当前版本（改过正文立即失效），标识 = 当前观察（旧结果失效），卡片没在回收站。
/// 正在重新认人时，旧观察仍然有效、照常显示，直到新结果发布。
const currentPeopleSql = 'card_people m '
    'JOIN card_people_state st ON st.card_id = m.card_id AND st.card_revision = m.card_revision AND st.observation_id = m.observation_id '
    'JOIN cards c ON c.id = m.card_id AND c.revision = m.card_revision AND c.deleted_utc_ms IS NULL';
