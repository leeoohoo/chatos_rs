use super::*;

#[tauri::command]
pub(crate) async fn execute_quick_search(
    input: ExecuteQuickSearchInput,
    app: AppHandle,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, QuickSearchManager>,
) -> Result<(), String> {
    let presentation_id = parse_id(&input.presentation_id)?;
    let result_id = parse_id(&input.result_id)?;
    let (owner_user_id, action) = manager.resolve_action(presentation_id, result_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let _ = manager.record_usage(usage_key_for_action(&action));
    hide_quick_search(&app)?;
    manager.discard()?;
    execute_action(&app, &owner_user_id, action)?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await
}

#[tauri::command]
pub(crate) fn close_quick_search(
    app: AppHandle,
    manager: State<'_, QuickSearchManager>,
) -> Result<(), String> {
    hide_quick_search(&app)?;
    manager.discard()
}

pub(crate) fn show_quick_search(app: &AppHandle) -> Result<(), String> {
    let utilities = app.state::<GlobalUtilityPreferencesStore>();
    let owner_user_id = utilities.active_owner()?;
    let manager = app.state::<QuickSearchManager>();
    manager.begin(&owner_user_id)?;
    let window = if let Some(window) = app.get_webview_window(WINDOW_LABEL) {
        window.show().map_err(|_| search_error())?;
        window
    } else {
        WebviewWindowBuilder::new(
            app,
            WINDOW_LABEL,
            WebviewUrl::App("index.html?surface=quick-search".into()),
        )
        .title("ChatOS Quick Search")
        .inner_size(760.0, 520.0)
        .decorations(false)
        .transparent(true)
        .always_on_top(true)
        .skip_taskbar(true)
        .resizable(false)
        .center()
        .build()
        .map_err(|_| search_error())?
    };
    window.set_focus().map_err(|_| search_error())?;
    let _ = window.emit("quick-search-presented", ());
    Ok(())
}

pub(crate) fn dismiss_quick_search(app: &AppHandle) {
    if let Some(manager) = app.try_state::<QuickSearchManager>() {
        let _ = manager.discard();
    }
    if let Some(window) = app.get_webview_window(WINDOW_LABEL) {
        let _ = window.hide();
    }
}

pub(super) fn hide_quick_search(app: &AppHandle) -> Result<(), String> {
    if let Some(window) = app.get_webview_window(WINDOW_LABEL) {
        window.hide().map_err(|_| search_error())?;
    }
    Ok(())
}

pub(super) fn execute_action(
    app: &AppHandle,
    owner_user_id: &str,
    action: SearchAction,
) -> Result<(), String> {
    match action {
        SearchAction::OpenProject(resource_id) => request_navigation(
            app,
            owner_user_id,
            NavigationDestination::Project,
            Some(resource_id),
        ),
        SearchAction::OpenContact(resource_id) => request_navigation(
            app,
            owner_user_id,
            NavigationDestination::Contact,
            Some(resource_id),
        ),
        SearchAction::OpenApplication(path) | SearchAction::OpenFile(path) => open_path(&path),
        SearchAction::BuiltIn(BuiltInAction::Screenshot) => {
            dispatch_action(app, GlobalUtilityAction::Screenshot);
            Ok(())
        }
        SearchAction::BuiltIn(BuiltInAction::ScreenRecording) => {
            dispatch_action(app, GlobalUtilityAction::ScreenRecording);
            Ok(())
        }
        SearchAction::BuiltIn(BuiltInAction::ClipboardHistory) => {
            dispatch_action(app, GlobalUtilityAction::ClipboardHistory);
            Ok(())
        }
        SearchAction::BuiltIn(BuiltInAction::OpenSettings) => {
            request_navigation(app, owner_user_id, NavigationDestination::Settings, None)
        }
        SearchAction::BuiltIn(BuiltInAction::OpenRuntimePermissions) => request_navigation(
            app,
            owner_user_id,
            NavigationDestination::RuntimePermissions,
            None,
        ),
    }
}

pub(super) fn request_navigation(
    app: &AppHandle,
    owner_user_id: &str,
    destination: NavigationDestination,
    resource_id: Option<String>,
) -> Result<(), String> {
    let window = app
        .get_webview_window("main")
        .ok_or_else(|| "主窗口暂时不可用。".to_owned())?;
    window.unminimize().map_err(|_| search_error())?;
    window.show().map_err(|_| search_error())?;
    window.set_focus().map_err(|_| search_error())?;
    window
        .emit(
            "quick-search-navigation-requested",
            QuickSearchNavigationRequested {
                owner_user_id: owner_user_id.to_owned(),
                destination,
                resource_id,
            },
        )
        .map_err(|_| search_error())
}

pub(super) fn open_path(path: &Path) -> Result<(), String> {
    validate_open_target(path)?;
    #[cfg(target_os = "windows")]
    let mut command = std::process::Command::new("explorer.exe");
    #[cfg(target_os = "macos")]
    let mut command = std::process::Command::new("open");
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    let mut command = std::process::Command::new("xdg-open");
    command
        .arg(path)
        .spawn()
        .map(|_| ())
        .map_err(|_| "无法打开所选项目。".to_owned())
}

pub(super) fn validate_open_target(path: &Path) -> Result<(), String> {
    if !path.is_absolute() {
        return Err("快捷搜索结果已经失效。".into());
    }
    let metadata = fs::symlink_metadata(path).map_err(|_| "快捷搜索结果已经失效。".to_owned())?;
    if metadata.file_type().is_symlink() || is_reparse_point(&metadata) {
        return Err("快捷搜索结果已经失效。".into());
    }
    if !metadata.is_file() && !metadata.is_dir() {
        return Err("快捷搜索结果已经失效。".into());
    }
    Ok(())
}

pub(super) fn build_results(
    data_directory: &Path,
    owner_user_id: &str,
    raw_query: &str,
    include_files: bool,
    cached_applications: Option<Vec<ApplicationRecord>>,
    usage: &BTreeMap<String, UsageRecord>,
    english: bool,
    cancellation: &SearchCancellation,
) -> (SearchBuild, Option<Vec<ApplicationRecord>>) {
    let trimmed = raw_query.trim();
    let scope = scope_for(trimmed);
    let query = stripped_prefix(trimmed);
    let mut source_issue = false;
    let mut results = Vec::new();

    if matches!(scope, SearchScope::All | SearchScope::ChatOs) {
        match load_projects(data_directory, owner_user_id) {
            Ok(projects) => {
                for (id, title) in projects {
                    push_ranked(
                        &mut results,
                        usage,
                        RankedCandidate {
                            usage_key: format!("project:{id}"),
                            kind: ResultKind::ChatOs,
                            title,
                            subtitle: Some(localized(english, "ChatOS 项目", "ChatOS Project")),
                            icon: ResultIcon::Project,
                            provider_weight: 95.0,
                            action: SearchAction::OpenProject(id),
                        },
                        &query,
                    );
                }
            }
            Err(_) => source_issue = true,
        }
        for (id, title) in [("jiguli", "叽咕狸"), ("plugin-installer", "插件安装助手")] {
            push_ranked(
                &mut results,
                usage,
                RankedCandidate {
                    usage_key: format!("contact:{id}"),
                    kind: ResultKind::ChatOs,
                    title: title.to_owned(),
                    subtitle: Some(localized(english, "ChatOS 联系人", "ChatOS Contact")),
                    icon: ResultIcon::Contact,
                    provider_weight: 88.0,
                    action: SearchAction::OpenContact(id.to_owned()),
                },
                &query,
            );
        }
    }

    let scanned_applications = if matches!(scope, SearchScope::All) {
        let applications = cached_applications.unwrap_or_else(scan_applications);
        for application in &applications {
            let stable_path = application.path.to_string_lossy();
            push_ranked(
                &mut results,
                usage,
                RankedCandidate {
                    usage_key: format!("app:{}", normalize(&stable_path)),
                    kind: ResultKind::Application,
                    title: application.title.clone(),
                    subtitle: application.subtitle.clone(),
                    icon: ResultIcon::Application,
                    provider_weight: 74.0,
                    action: SearchAction::OpenApplication(application.path.clone()),
                },
                &query,
            );
        }
        Some(applications)
    } else {
        None
    };

    if matches!(scope, SearchScope::All | SearchScope::Actions) {
        for candidate in built_in_actions(english) {
            push_ranked(&mut results, usage, candidate, &query);
        }
    }

    sort_results(&mut results);
    results.truncate(MAXIMUM_MEMORY_RESULTS);

    let mut file_search_timed_out = false;
    if include_files
        && query.chars().count() >= 2
        && matches!(scope, SearchScope::All | SearchScope::Files)
    {
        let file_result = search_files(&query, FILE_SEARCH_TIMEOUT, cancellation);
        file_search_timed_out = file_result.timed_out;
        source_issue |= file_result.source_issue;
        for file in file_result.records {
            let stable_path = file.path.to_string_lossy();
            push_ranked(
                &mut results,
                usage,
                RankedCandidate {
                    usage_key: format!("file:{}", normalize(&stable_path)),
                    kind: ResultKind::File,
                    title: file.title,
                    subtitle: Some(file.subtitle),
                    icon: if file.is_directory {
                        ResultIcon::Folder
                    } else {
                        ResultIcon::File
                    },
                    provider_weight: 38.0,
                    action: SearchAction::OpenFile(file.path),
                },
                &query,
            );
        }
        sort_results(&mut results);
        results.truncate(MAXIMUM_TOTAL_RESULTS);
    }

    (
        SearchBuild {
            results,
            file_search_timed_out,
            source_issue,
        },
        scanned_applications,
    )
}
