use super::*;

pub(super) struct RankedCandidate {
    pub(super) usage_key: String,
    pub(super) kind: ResultKind,
    pub(super) title: String,
    pub(super) subtitle: Option<String>,
    pub(super) icon: ResultIcon,
    pub(super) provider_weight: f64,
    pub(super) action: SearchAction,
}

pub(super) fn push_ranked(
    results: &mut Vec<RankedResult>,
    usage: &BTreeMap<String, UsageRecord>,
    candidate: RankedCandidate,
    query: &str,
) {
    let boosts = usage_boost(usage.get(&candidate.usage_key));
    let Some(score) = ranking_score(
        query,
        &candidate.title,
        candidate.subtitle.as_deref(),
        candidate.provider_weight,
        boosts.0,
        boosts.1,
    ) else {
        return;
    };
    results.push(RankedResult {
        kind: candidate.kind,
        title: candidate.title,
        subtitle: candidate.subtitle,
        icon: candidate.icon,
        score,
        action: candidate.action,
    });
}

pub(super) fn sort_results(results: &mut [RankedResult]) {
    results.sort_by(|left, right| {
        right
            .score
            .partial_cmp(&left.score)
            .unwrap_or(Ordering::Equal)
            .then_with(|| normalize(&left.title).cmp(&normalize(&right.title)))
    });
}

pub(super) fn built_in_actions(english: bool) -> Vec<RankedCandidate> {
    vec![
        action_candidate(
            BuiltInAction::Screenshot,
            english,
            "截屏",
            "Take Screenshot",
            "选择区域、标注或长截图",
            "Capture or annotate the screen",
            ResultIcon::Screenshot,
        ),
        action_candidate(
            BuiltInAction::ScreenRecording,
            english,
            "开始或停止录屏",
            "Start or Stop Recording",
            "录制显示器或窗口",
            "Record a display or window",
            ResultIcon::ScreenRecording,
        ),
        action_candidate(
            BuiltInAction::ClipboardHistory,
            english,
            "打开剪贴板历史",
            "Open Clipboard History",
            "查找并恢复之前复制的内容",
            "Find and restore copied content",
            ResultIcon::Clipboard,
        ),
        action_candidate(
            BuiltInAction::OpenSettings,
            english,
            "打开 ChatOS 设置",
            "Open ChatOS Settings",
            "管理账号、全局工具和连接器",
            "Manage account, global tools, and connector",
            ResultIcon::Settings,
        ),
        action_candidate(
            BuiltInAction::OpenRuntimePermissions,
            english,
            "打开系统权限",
            "Open Runtime & Permissions",
            "检查运行时能力和系统权限",
            "Inspect runtime capabilities and system permissions",
            ResultIcon::Permissions,
        ),
    ]
}

pub(super) fn action_candidate(
    action: BuiltInAction,
    english: bool,
    chinese_title: &str,
    english_title: &str,
    chinese_subtitle: &str,
    english_subtitle: &str,
    icon: ResultIcon,
) -> RankedCandidate {
    RankedCandidate {
        usage_key: usage_key_for_action(&SearchAction::BuiltIn(action)),
        kind: ResultKind::Action,
        title: localized(english, chinese_title, english_title),
        subtitle: Some(localized(english, chinese_subtitle, english_subtitle)),
        icon,
        provider_weight: 62.0,
        action: SearchAction::BuiltIn(action),
    }
}

pub(super) fn ranking_score(
    query: &str,
    title: &str,
    subtitle: Option<&str>,
    provider_weight: f64,
    recency_boost: f64,
    frequency_boost: f64,
) -> Option<f64> {
    let query = normalize(query);
    if query.is_empty() {
        return Some(provider_weight + recency_boost + frequency_boost);
    }
    let title_score = textual_score(&query, &normalize(title));
    let subtitle_score =
        textual_score(&query, &normalize(subtitle.unwrap_or_default())).map(|score| score * 0.45);
    let text_score = match (title_score, subtitle_score) {
        (Some(left), Some(right)) => left.max(right),
        (Some(score), None) | (None, Some(score)) => score,
        (None, None) => return None,
    };
    Some(provider_weight + text_score + recency_boost.min(80.0) + frequency_boost.min(45.0))
}

pub(super) fn textual_score(query: &str, candidate: &str) -> Option<f64> {
    if candidate.is_empty() {
        return None;
    }
    if candidate == query {
        return Some(520.0);
    }
    if candidate.starts_with(query) {
        return Some(390.0 - (candidate.chars().count() - query.chars().count()) as f64 * 0.15);
    }
    if candidate.contains(&format!(" {query}"))
        || candidate.contains(&format!("-{query}"))
        || candidate.contains(&format!("_{query}"))
    {
        return Some(310.0);
    }
    if let Some(index) = candidate.find(query) {
        return Some(235.0 - candidate[..index].chars().count() as f64 * 0.5);
    }
    let candidate_characters = candidate.chars().collect::<Vec<_>>();
    let mut offset = 0usize;
    let mut previous = None;
    let mut gap_penalty = 0.0;
    for character in query.chars() {
        let relative = candidate_characters[offset..]
            .iter()
            .position(|candidate| *candidate == character)?;
        let index = offset + relative;
        gap_penalty += if let Some(previous) = previous {
            (index - previous - 1) as f64 * 3.0
        } else {
            index as f64 * 2.0
        };
        previous = Some(index);
        offset = index + 1;
    }
    Some((170.0 - gap_penalty).max(40.0))
}

pub(super) fn usage_boost(record: Option<&UsageRecord>) -> (f64, f64) {
    let Some(record) = record else {
        return (0.0, 0.0);
    };
    let age = (now_unix_seconds() - record.last_used_at_unix_seconds).max(0.0);
    let recency = (70.0 - age / 86_400.0 * 8.0).max(0.0);
    let frequency = ((record.count as f64 + 1.0).log2() * 12.0).min(45.0);
    (recency, frequency)
}

pub(super) fn usage_key_for_action(action: &SearchAction) -> String {
    match action {
        SearchAction::OpenProject(id) => format!("project:{id}"),
        SearchAction::OpenContact(id) => format!("contact:{id}"),
        SearchAction::OpenApplication(path) => {
            format!("app:{}", normalize(&path.to_string_lossy()))
        }
        SearchAction::OpenFile(path) => format!("file:{}", normalize(&path.to_string_lossy())),
        SearchAction::BuiltIn(action) => format!(
            "action:{}",
            match action {
                BuiltInAction::Screenshot => "screenshot",
                BuiltInAction::ScreenRecording => "screenRecording",
                BuiltInAction::ClipboardHistory => "clipboardHistory",
                BuiltInAction::OpenSettings => "openSettings",
                BuiltInAction::OpenRuntimePermissions => "openRuntimePermissions",
            }
        ),
    }
}

pub(super) fn scope_for(query: &str) -> SearchScope {
    match query.chars().next() {
        Some('>') => SearchScope::Actions,
        Some('@') => SearchScope::ChatOs,
        Some('/') => SearchScope::Files,
        _ => SearchScope::All,
    }
}

pub(super) fn stripped_prefix(query: &str) -> String {
    match query.chars().next() {
        Some('>' | '@' | '/') => query.chars().skip(1).collect::<String>().trim().to_owned(),
        _ => query.to_owned(),
    }
}

pub(super) fn normalize(value: &str) -> String {
    value
        .nfkc()
        .flat_map(char::to_lowercase)
        .collect::<String>()
        .trim()
        .to_owned()
}

pub(super) fn validate_query(query: &str) -> Result<(), String> {
    if query.chars().count() > MAXIMUM_QUERY_CHARACTERS
        || query.chars().any(|character| {
            character == '\0' || (character.is_control() && !character.is_whitespace())
        })
    {
        return Err("快捷搜索关键词无效。".into());
    }
    Ok(())
}

pub(super) fn load_projects(
    data_directory: &Path,
    owner_user_id: &str,
) -> Result<Vec<(String, String)>, String> {
    let database = data_directory
        .join("NativeConnector")
        .join("Projects.sqlite3");
    if !database.exists() {
        return Ok(Vec::new());
    }
    let connection = Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|_| search_error())?;
    let mut statement = connection
        .prepare(
            "SELECT id, name FROM local_project_records \
             WHERE owner_user_id = ?1 AND status = 'active' ORDER BY name, id",
        )
        .map_err(|_| search_error())?;
    let rows = statement
        .query_map(params![owner_user_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(|_| search_error())?;
    let projects = rows
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| search_error())?;
    if projects.iter().any(|(id, name)| {
        id.trim().is_empty()
            || id.len() > 512
            || name.trim().is_empty()
            || name.chars().count() > 512
    }) {
        return Err(search_error());
    }
    Ok(projects)
}
