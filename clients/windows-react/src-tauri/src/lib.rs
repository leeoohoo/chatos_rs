mod access_control;
mod agent_artifacts;
mod agent_conversation;
mod agent_management;
mod agent_plugin_runtime;
mod agent_professions;
mod agent_skill_management;
mod ai_model_settings;
mod app_data_maintenance;
mod app_data_transaction;
mod app_owned_export;
mod ask_user;
mod atomic_file;
mod attachment_tool_worker;
mod authentication;
mod clipboard_history;
mod computer_use_worker;
mod connector_state;
mod connector_storage;
mod control_plane;
mod conversation_attachments;
mod conversation_composer;
mod conversation_history;
mod conversation_realtime;
mod conversation_runtime_settings;
mod device_gateway;
mod general_settings;
mod global_utilities;
mod host_command_client;
mod host_lifecycle;
mod interactive_pty;
mod local_terminal;
mod machine_concurrency_allocator;
mod machine_resource_governor;
mod media_studio;
mod model_selection;
mod notepad;
mod pet;
mod pet_translation;
mod platform;
mod platform_execution_context;
mod plugin_application;
mod plugin_credentials;
mod plugin_installation_metadata;
mod plugin_installer;
mod plugin_installer_tool_worker;
mod plugin_integrity;
mod plugin_repository;
mod plugin_settings;
mod product_skill_runtime;
mod project_conversation;
mod project_creation;
mod project_favorite;
mod project_filesystem;
mod project_git;
mod project_removal;
mod project_run;
mod quick_search;
mod remote_connection;
mod requirement_survey;
mod resource_pressure;
mod run_inspector;
mod secure_file;
mod single_instance;
mod story_studio;
mod system_permissions;
mod terminal_runtime;
mod terminal_tool_worker;
mod tool_approval;
mod wechat_companion;
#[cfg(target_os = "windows")]
mod windows_appcontainer;
mod workspace_index;

use access_control::load_access_control;
use agent_artifacts::{list_agent_artifacts, preview_agent_artifact, save_agent_artifact};
use agent_conversation::proposals::{
    list_agent_staffing_proposals, resolve_agent_staffing_proposal,
};
use agent_conversation::team_todo::{
    cancel_agent_team_todo, create_agent_team_todo, list_agent_team_todo_progress,
    list_agent_team_todos, reorder_agent_team_todos, retry_agent_team_run, update_agent_team_todo,
};
use agent_conversation::{
    archive_agent_team_asset, cancel_agent_team_run, create_agent_team,
    dispatch_next_agent_team_delivery, invite_agent_to_team, list_agent_team_asset_reviews,
    list_agent_team_asset_revisions, list_agent_team_assets, list_agent_teams,
    load_agent_conversation_activity, load_agent_profile_activity, load_agent_team,
    load_agent_team_conversation, load_agent_team_dashboard, load_agent_team_member_activity,
    load_agent_team_runs, prepare_agent_conversation, queue_agent_team_message,
    remove_agent_from_team, review_agent_memory, save_agent_team_asset,
    send_agent_conversation_draft, set_agent_team_default_agent, set_agent_team_project_manager,
    update_agent_team_member, AgentConversationStore,
};
use agent_management::{
    agent_avatar_protocol, list_agent_profiles, load_agent_profile_editor,
    load_agent_profile_editor_catalog, save_agent_profile, AgentProfileStore,
};
use agent_skill_management::{
    load_agent_skill_catalog, reset_agent_skill_override, save_agent_skill_override,
    AgentSkillStore,
};
use ai_model_settings::{
    create_ai_model_provider, delete_ai_model_provider, load_ai_model_settings,
    refresh_ai_model_provider, save_ai_model_configuration, update_ai_model_provider,
};
use ask_user::{cancel_ask_user_prompt, load_ask_user_prompts, submit_ask_user_prompt};
use attachment_tool_worker::AttachmentToolWorker;
use authentication::{
    login, logout, register, restore_authentication_session, send_registration_code,
    AuthenticationManager,
};
use clipboard_history::{
    clear_clipboard_history, clipboard_history_protocol, close_clipboard_history,
    delete_clipboard_history_entry, list_clipboard_history, restore_clipboard_history_entry,
    set_clipboard_history_entry_pinned, ClipboardHistoryManager,
};
use conversation_attachments::{
    activate_conversation_attachment_scope, attachment_protocol,
    deactivate_conversation_attachment_scope, discard_conversation_attachments,
    import_conversation_clipboard, load_persisted_conversation_attachments,
    pick_conversation_attachments, preview_conversation_attachment_text,
    preview_persisted_conversation_attachment_text, AttachmentDragState, AttachmentManager,
};
use conversation_composer::send_conversation_draft;
use conversation_history::load_conversation_history;
use conversation_realtime::poll_conversation_realtime;
use conversation_runtime_settings::{
    load_conversation_runtime_settings, select_conversation_model,
    select_conversation_reasoning_level, select_conversation_remote_connection,
    ConversationRuntimeSettingsManager,
};
use device_gateway::load_device_gateway;
use general_settings::{load_general_settings, update_general_settings, GeneralSettingsStore};
use global_utilities::{
    deactivate_global_utilities, load_global_utility_preferences,
    update_global_utility_preferences, GlobalUtilityPreferencesStore,
};
use host_lifecycle::{
    host_diagnostics, host_lifecycle_snapshot, start_local_agent_host, stop_local_agent_host,
    HostManager,
};
use local_terminal::{
    close_local_terminal, discard_local_terminal_presentation, interrupt_local_terminal,
    poll_local_terminal, resize_local_terminal, send_local_terminal_input, start_local_terminal,
    LocalTerminalRegistry,
};
use machine_resource_governor::{machine_resource_snapshot, MachineResourceGovernor};
use media_studio::{
    cancel_media_studio_video_generation, delete_media_studio_workflow,
    discard_media_studio_presentation, discard_media_studio_reference_images,
    discard_media_studio_video_reference_audio, generate_media_studio_image,
    list_media_studio_models, list_media_studio_workflows, load_media_studio_image_history,
    load_media_studio_video_history, media_studio_protocol, pick_agent_avatar,
    pick_media_studio_reference_images, pick_media_studio_video_reference_audio,
    poll_media_studio_video_generation, recover_media_studio_video_generation,
    run_media_studio_workflow, save_media_studio_workflow, stage_media_studio_history_references,
    start_media_studio_video_generation, MediaStudioManager,
};
use notepad::{
    copy_notepad_text, create_notepad_folder, create_notepad_note, delete_notepad_folder,
    delete_notepad_note, export_notepad_markdown, get_notepad_note, import_notepad_image,
    load_notepad, rename_notepad_folder, update_notepad_note,
};
use pet::surface_commands::{open_pet_notepad, open_pet_quick_chat};
use pet::{
    load_pet_preferences, pet_asset_protocol, refresh_pet_presentation, reset_pet_position,
    update_pet_preferences, PetAssetStore, PetPreferencesStore,
};
use pet_translation::{
    clear_pet_translation_history, list_pet_translation_history, open_pet_translation,
    translate_pet_text, PetTranslationHistoryStore,
};
use plugin_application::{
    discard_plugin_application_presentation, handle_plugin_application_bridge_request,
    launch_plugin_application, list_plugin_applications, plugin_application_icon_protocol,
    PluginApplicationIconStore, PluginApplicationManager,
};
use plugin_settings::{
    discard_manual_plugin_directory, inspect_manual_plugin_directory,
    install_manual_plugin_directory, install_marketplace_plugin, load_plugin_settings,
    pick_manual_plugin_directory, uninstall_plugin, update_plugin_credentials,
    update_plugin_enabled, PluginSettingsManager,
};
use project_conversation::prepare_project_conversation;
use project_creation::{
    create_local_project, discard_project_directory_selection, list_project_types,
    pick_project_directory, ProjectCreationManager,
};
use project_favorite::{load_project_favorites, set_project_favorite, ProjectFavoriteStore};
use project_filesystem::{
    create_project_entry, delete_project_entry, load_project_directory, read_project_file,
    search_project_content, search_project_entries, write_project_file,
};
use project_git::{
    commit_project_git, create_project_git_branch, initialize_project_git_repository,
    load_project_git_diff, load_project_git_snapshot, merge_project_git_branch, pull_project_git,
    push_project_git, remove_project_git_remote, save_project_git_remote, stage_project_git_paths,
    switch_project_git_branch, unstage_project_git_paths,
};
use project_removal::remove_local_project;
use project_run::{
    analyze_project_run, delete_project_run_instance, load_project_run_state,
    poll_project_run_changes, set_project_run_default_target, start_project_run, stop_project_run,
    update_project_run_environment, ProjectRunManager, ProjectRunPreferencesStore,
};
use quick_search::{
    close_quick_search, execute_quick_search, load_quick_search, query_quick_search,
    QuickSearchManager,
};
pub use remote_connection::run_ssh_askpass_helper_if_requested;
use remote_connection::{
    close_remote_terminal, create_remote_connection, create_remote_directory,
    delete_remote_connection, delete_remote_entry, discard_remote_credential_file_selections,
    discard_remote_file_selections, discard_remote_terminal_presentation, download_remote_file,
    get_remote_connection, interrupt_remote_terminal, list_remote_connections,
    list_remote_directory, pick_remote_credential_file, pick_remote_download_destination,
    pick_remote_upload_file, poll_remote_terminal, rename_remote_entry, resize_remote_terminal,
    send_remote_terminal_input, start_remote_terminal, test_remote_connection_draft,
    test_saved_remote_connection, update_remote_connection, upload_remote_file,
    RemoteConnectionManager,
};
use requirement_survey::{
    adopt_requirement_survey_plan, confirm_requirement_survey_plan,
    list_project_requirement_surveys, load_requirement_survey_follow_up,
    resolve_project_requirement_survey,
};
use run_inspector::{
    cancel_task_inspector, load_message_task_graph, load_run_inspector, load_task_inspector,
    restart_task_inspector, retry_task_inspector, start_task_without_terminal,
};
use story_studio::{
    abandon_story_media_batch, abandon_story_planning, allow_story_image_retry,
    allow_story_video_retry, archive_story_completed_video, clear_story_last_frame,
    confirm_latest_story_frames, confirm_latest_story_resource_images, confirm_story_image,
    create_story_project, discard_story_studio_presentation, generate_story_asset_image,
    generate_story_frame_image, import_local_story_image, import_story_history_image,
    load_story_media_batch_history, load_story_planning_history, load_story_project,
    load_story_projects, poll_story_video_generation, preview_story_media_batch,
    resume_story_media_batch, resume_story_planning, start_story_direct_video_queue,
    start_story_media_batch, start_story_planning, start_story_video_generation,
    story_studio_protocol, update_story_project_settings, update_story_project_source,
    update_story_resource_prompt, update_story_segment, update_story_segment_duration,
    update_story_segment_structure, update_story_video_guidance, StoryStudioManager,
};
use system_permissions::{load_system_permissions, request_system_permission};
use tauri::{DragDropEvent, Emitter, Manager, WebviewEvent};
use terminal_tool_worker::TerminalToolWorker;
use tool_approval::journal::ApprovalDecisionJournal;
use tool_approval::reviewer::ApprovalReviewer;
use tool_approval::settings::ApprovalSettingsStore;
use tool_approval::{
    decide_tool_approval, list_tool_approvals, load_tool_approval_settings,
    update_tool_approval_mode, update_tool_approval_model,
};
use wechat_companion::{
    confirm_wechat_bind_ticket, discard_wechat_bind_ticket, issue_wechat_bind_ticket,
    load_wechat_companion, poll_wechat_bind_ticket, revoke_wechat_client_session,
    unbind_wechat_companion, wechat_qr_protocol, WeChatCompanionManager,
};
use workspace_index::{list_local_projects, refresh_workspace_relations};

fn build_app() -> Result<tauri::App, String> {
    let authentication = AuthenticationManager::from_runtime()?;
    let attachment_manager = AttachmentManager::from_runtime()?;
    let media_studio_manager = MediaStudioManager::from_runtime()?;
    let story_studio_manager = StoryStudioManager::from_runtime()?;
    let agent_profile_store = AgentProfileStore::from_runtime()?;
    let agent_conversation_store = AgentConversationStore::from_runtime()?;
    let agent_skill_store = AgentSkillStore::from_runtime()?;
    let agent_skill_cleanup_root = agent_skill_store.temporary_cleanup_root();
    let protocol_attachment_manager = attachment_manager.clone();
    let protocol_media_studio_manager = media_studio_manager.clone();
    let protocol_story_studio_manager = story_studio_manager.clone();
    let protocol_agent_profile_store = agent_profile_store.clone();
    let wechat_companion_manager = WeChatCompanionManager::default();
    let protocol_wechat_companion_manager = wechat_companion_manager.clone();
    let pet_asset_store = PetAssetStore::default();
    let protocol_pet_asset_store = pet_asset_store.clone();
    let clipboard_history_manager = ClipboardHistoryManager::default();
    let protocol_clipboard_history_manager = clipboard_history_manager.clone();
    let plugin_application_icons = PluginApplicationIconStore::default();
    let setup_plugin_application_icons = plugin_application_icons.clone();
    let protocol_plugin_application_icons = plugin_application_icons.clone();
    let drop_attachment_manager = attachment_manager.clone();
    let machine_resource_governor = MachineResourceGovernor::default();
    let drop_resource_governor = machine_resource_governor.clone();
    let builder = tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(
            |app, _arguments, _cwd| {
                single_instance::present_main_window(app);
            },
        ))
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .manage(authentication)
        .manage(attachment_manager)
        .manage(media_studio_manager)
        .manage(story_studio_manager)
        .manage(agent_profile_store)
        .manage(agent_conversation_store)
        .manage(agent_skill_store)
        .manage(wechat_companion_manager)
        .manage(pet_asset_store)
        .manage(clipboard_history_manager)
        .manage(LocalTerminalRegistry::new(
            machine_resource_governor.clone(),
        ))
        .manage(ProjectRunManager::new_with_resources(
            machine_resource_governor.clone(),
        ))
        .manage(machine_resource_governor)
        .manage(AttachmentToolWorker::default())
        .manage(TerminalToolWorker::default())
        .manage(HostManager::default())
        .manage(ApprovalReviewer::default())
        .manage(ConversationRuntimeSettingsManager::default())
        .manage(ProjectCreationManager::default())
        .setup(move |app| {
            let data_dir = app
                .path()
                .app_data_dir()
                .map_err(|error| std::io::Error::other(error.to_string()))?;
            authentication::device::initialize(&data_dir);
            authentication::replication::start(app.handle().clone());
            let journal = ApprovalDecisionJournal::open(
                data_dir.join("local-agent").join("approval-decisions"),
            )
            .map_err(std::io::Error::other)?;
            app.manage(journal);
            app.manage(ApprovalSettingsStore::new(data_dir.clone()));
            app.manage(ProjectRunPreferencesStore::new(data_dir.clone()));
            app.manage(RemoteConnectionManager::new(
                data_dir.clone(),
                app.state::<MachineResourceGovernor>().inner().clone(),
            ));
            app.manage(ProjectFavoriteStore::new(data_dir.clone()));
            app.manage(GeneralSettingsStore::new(data_dir.clone())?);
            app.manage(GlobalUtilityPreferencesStore::new(data_dir.clone()));
            app.manage(QuickSearchManager::new(data_dir.clone()));
            app.state::<ClipboardHistoryManager>()
                .open(data_dir.join("clipboard-history"))
                .map_err(std::io::Error::other)?;
            app.manage(PetPreferencesStore::new(data_dir.clone()));
            app.manage(PetTranslationHistoryStore::new(data_dir.clone()));
            app.manage(PluginSettingsManager::new_with_resources(
                data_dir.clone(),
                app.state::<MachineResourceGovernor>().inner().clone(),
            ));
            let app_data_maintenance_root = data_dir.clone();
            app.manage(
                PluginApplicationManager::try_new_with_resources_and_icons(
                    data_dir,
                    app.state::<MachineResourceGovernor>().inner().clone(),
                    setup_plugin_application_icons.clone(),
                )
                .map_err(std::io::Error::other)?,
            );
            let resource_directory = app
                .path()
                .resource_dir()
                .map_err(|error| std::io::Error::other(error.to_string()))?;
            app.state::<PetAssetStore>()
                .load(&resource_directory)
                .map_err(std::io::Error::other)?;
            let attachment_manager = app.state::<AttachmentManager>().inner().clone();
            let media_studio_manager = app.state::<MediaStudioManager>().inner().clone();
            let story_studio_manager = app.state::<StoryStudioManager>().inner().clone();
            let agent_conversation_store = app.state::<AgentConversationStore>().inner().clone();
            let machine_resources = app.state::<MachineResourceGovernor>().inner().clone();
            tauri::async_runtime::spawn(async move {
                let Ok(_permit) = machine_resources
                    .acquire(
                        machine_resource_governor::MachineResourceKind::CodeReadWorker,
                        machine_resource_governor::MachineResourcePriority::Background,
                    )
                    .await
                else {
                    return;
                };
                let _ = attachment_manager.cleanup_stale_temporaries().await;
                let _ = media_studio_manager.cleanup_stale_temporaries().await;
                let _ = story_studio_manager.cleanup_stale_temporaries().await;
                let _ = agent_conversation_store
                    .cleanup_stale_attachment_files()
                    .await;
                let _ = app_data_maintenance::cleanup_stale_temporaries(app_data_maintenance_root)
                    .await;
                let _ =
                    app_data_maintenance::cleanup_agent_skill_temporaries(agent_skill_cleanup_root)
                        .await;
            });
            resource_pressure::start_monitor(app.handle().clone());
            machine_concurrency_allocator::start_allocator(app.handle().clone());
            #[cfg(target_os = "windows")]
            if std::env::var_os("CHATOS_INSTALL_SMOKE_EXIT_AFTER_STARTUP").as_deref()
                == Some(std::ffi::OsStr::new("1"))
            {
                let app_handle = app.handle().clone();
                tauri::async_runtime::spawn(async move {
                    tokio::time::sleep(std::time::Duration::from_secs(2)).await;
                    app_handle.exit(0);
                });
            }
            Ok(())
        })
        .register_uri_scheme_protocol("chatos-attachment", move |_context, request| {
            attachment_protocol(protocol_attachment_manager.clone(), request)
        })
        .register_uri_scheme_protocol("chatos-media", move |_context, request| {
            media_studio_protocol(protocol_media_studio_manager.clone(), request)
        })
        .register_uri_scheme_protocol("chatos-story", move |_context, request| {
            story_studio_protocol(protocol_story_studio_manager.clone(), request)
        })
        .register_uri_scheme_protocol("chatos-agent", move |_context, request| {
            agent_avatar_protocol(protocol_agent_profile_store.clone(), request)
        })
        .register_uri_scheme_protocol("chatos-plugin-icon", move |_context, request| {
            plugin_application_icon_protocol(protocol_plugin_application_icons.clone(), request)
        })
        .register_uri_scheme_protocol("chatos-wechat", move |_context, request| {
            wechat_qr_protocol(protocol_wechat_companion_manager.clone(), request)
        })
        .register_uri_scheme_protocol("chatos-pet", move |_context, request| {
            pet_asset_protocol(protocol_pet_asset_store.clone(), request)
        })
        .register_uri_scheme_protocol("chatos-clipboard", move |_context, request| {
            clipboard_history_protocol(protocol_clipboard_history_manager.clone(), request)
        })
        .on_window_event(single_instance::handle_main_window_event)
        .on_webview_event(move |webview, event| {
            let emit_drag_state = |targeted| {
                let _ = webview.emit(
                    "conversation-attachment-drag-state",
                    AttachmentDragState {
                        scope: drop_attachment_manager.active_scope(),
                        targeted,
                    },
                );
            };
            match event {
                WebviewEvent::DragDrop(DragDropEvent::Enter { .. }) => emit_drag_state(true),
                WebviewEvent::DragDrop(DragDropEvent::Over { .. }) => emit_drag_state(true),
                WebviewEvent::DragDrop(DragDropEvent::Leave) => emit_drag_state(false),
                WebviewEvent::DragDrop(DragDropEvent::Drop { paths, .. }) => {
                    emit_drag_state(false);
                    let Some(scope) = drop_attachment_manager.active_scope() else {
                        return;
                    };
                    let manager = drop_attachment_manager.clone();
                    let resources = drop_resource_governor.clone();
                    let webview = webview.clone();
                    let paths = paths.clone();
                    tauri::async_runtime::spawn(async move {
                        let _permit = match resources
                            .acquire(
                                machine_resource_governor::MachineResourceKind::CodeReadWorker,
                                machine_resource_governor::MachineResourcePriority::Interactive,
                            )
                            .await
                        {
                            Ok(permit) => permit,
                            Err(error) => {
                                let _ = webview.emit(
                                    "conversation-attachments-staged",
                                    serde_json::json!({
                                        "scope": &scope,
                                        "attachments": [],
                                        "errors": [error],
                                    }),
                                );
                                return;
                            }
                        };
                        let result = manager.stage_paths(scope.clone(), paths).await;
                        if manager.active_scope().as_ref() != Some(&scope) {
                            manager.discard_import_result(&result);
                            return;
                        }
                        let _ = webview.emit("conversation-attachments-staged", result);
                    });
                }
                _ => {}
            }
        })
        .invoke_handler(tauri::generate_handler![
            restore_authentication_session,
            login,
            send_registration_code,
            register,
            logout,
            list_local_projects,
            list_agent_profiles,
            list_agent_artifacts,
            preview_agent_artifact,
            save_agent_artifact,
            list_agent_teams,
            create_agent_team,
            load_agent_team,
            load_agent_team_conversation,
            load_agent_team_runs,
            cancel_agent_team_run,
            load_agent_team_dashboard,
            list_agent_team_assets,
            list_agent_team_asset_reviews,
            save_agent_team_asset,
            archive_agent_team_asset,
            list_agent_team_asset_revisions,
            list_agent_team_todos,
            list_agent_team_todo_progress,
            create_agent_team_todo,
            update_agent_team_todo,
            reorder_agent_team_todos,
            cancel_agent_team_todo,
            retry_agent_team_run,
            invite_agent_to_team,
            update_agent_team_member,
            set_agent_team_default_agent,
            set_agent_team_project_manager,
            remove_agent_from_team,
            list_agent_staffing_proposals,
            resolve_agent_staffing_proposal,
            queue_agent_team_message,
            dispatch_next_agent_team_delivery,
            prepare_agent_conversation,
            review_agent_memory,
            load_agent_conversation_activity,
            load_agent_profile_activity,
            load_agent_team_member_activity,
            send_agent_conversation_draft,
            load_agent_profile_editor_catalog,
            load_agent_profile_editor,
            save_agent_profile,
            load_agent_skill_catalog,
            save_agent_skill_override,
            reset_agent_skill_override,
            list_project_types,
            pick_project_directory,
            discard_project_directory_selection,
            create_local_project,
            refresh_workspace_relations,
            prepare_project_conversation,
            load_project_directory,
            read_project_file,
            search_project_entries,
            search_project_content,
            write_project_file,
            create_project_entry,
            delete_project_entry,
            load_project_git_snapshot,
            load_project_git_diff,
            initialize_project_git_repository,
            stage_project_git_paths,
            unstage_project_git_paths,
            commit_project_git,
            switch_project_git_branch,
            create_project_git_branch,
            merge_project_git_branch,
            save_project_git_remote,
            remove_project_git_remote,
            pull_project_git,
            push_project_git,
            remove_local_project,
            load_project_favorites,
            set_project_favorite,
            analyze_project_run,
            load_project_run_state,
            poll_project_run_changes,
            start_project_run,
            stop_project_run,
            delete_project_run_instance,
            set_project_run_default_target,
            update_project_run_environment,
            load_message_task_graph,
            load_task_inspector,
            load_run_inspector,
            retry_task_inspector,
            cancel_task_inspector,
            restart_task_inspector,
            start_task_without_terminal,
            load_conversation_history,
            load_ask_user_prompts,
            submit_ask_user_prompt,
            cancel_ask_user_prompt,
            list_project_requirement_surveys,
            resolve_project_requirement_survey,
            load_requirement_survey_follow_up,
            confirm_requirement_survey_plan,
            adopt_requirement_survey_plan,
            load_general_settings,
            update_general_settings,
            host_lifecycle::reload_device_model_host,
            authentication::device::set_device_memory_next_launch,
            authentication::replication::device_history,
            authentication::replication::device_memory_sync,
            load_ai_model_settings,
            create_ai_model_provider,
            update_ai_model_provider,
            refresh_ai_model_provider,
            delete_ai_model_provider,
            save_ai_model_configuration,
            load_device_gateway,
            load_global_utility_preferences,
            update_global_utility_preferences,
            deactivate_global_utilities,
            load_quick_search,
            query_quick_search,
            execute_quick_search,
            close_quick_search,
            list_clipboard_history,
            set_clipboard_history_entry_pinned,
            delete_clipboard_history_entry,
            clear_clipboard_history,
            restore_clipboard_history_entry,
            close_clipboard_history,
            load_pet_preferences,
            update_pet_preferences,
            reset_pet_position,
            refresh_pet_presentation,
            open_pet_notepad,
            open_pet_quick_chat,
            open_pet_translation,
            list_pet_translation_history,
            clear_pet_translation_history,
            translate_pet_text,
            load_wechat_companion,
            issue_wechat_bind_ticket,
            poll_wechat_bind_ticket,
            confirm_wechat_bind_ticket,
            discard_wechat_bind_ticket,
            revoke_wechat_client_session,
            unbind_wechat_companion,
            load_notepad,
            create_notepad_folder,
            rename_notepad_folder,
            delete_notepad_folder,
            create_notepad_note,
            get_notepad_note,
            update_notepad_note,
            delete_notepad_note,
            import_notepad_image,
            copy_notepad_text,
            export_notepad_markdown,
            list_tool_approvals,
            decide_tool_approval,
            load_tool_approval_settings,
            update_tool_approval_mode,
            update_tool_approval_model,
            load_system_permissions,
            request_system_permission,
            load_access_control,
            poll_conversation_realtime,
            send_conversation_draft,
            activate_conversation_attachment_scope,
            deactivate_conversation_attachment_scope,
            pick_conversation_attachments,
            import_conversation_clipboard,
            discard_conversation_attachments,
            preview_conversation_attachment_text,
            load_persisted_conversation_attachments,
            preview_persisted_conversation_attachment_text,
            load_conversation_runtime_settings,
            select_conversation_model,
            select_conversation_reasoning_level,
            select_conversation_remote_connection,
            list_remote_connections,
            get_remote_connection,
            create_remote_connection,
            update_remote_connection,
            delete_remote_connection,
            test_remote_connection_draft,
            test_saved_remote_connection,
            pick_remote_credential_file,
            discard_remote_credential_file_selections,
            list_remote_directory,
            create_remote_directory,
            rename_remote_entry,
            delete_remote_entry,
            pick_remote_upload_file,
            pick_remote_download_destination,
            discard_remote_file_selections,
            upload_remote_file,
            download_remote_file,
            start_remote_terminal,
            send_remote_terminal_input,
            resize_remote_terminal,
            interrupt_remote_terminal,
            poll_remote_terminal,
            close_remote_terminal,
            discard_remote_terminal_presentation,
            start_local_terminal,
            send_local_terminal_input,
            resize_local_terminal,
            interrupt_local_terminal,
            poll_local_terminal,
            close_local_terminal,
            discard_local_terminal_presentation,
            list_plugin_applications,
            pick_manual_plugin_directory,
            inspect_manual_plugin_directory,
            install_manual_plugin_directory,
            discard_manual_plugin_directory,
            install_marketplace_plugin,
            load_plugin_settings,
            update_plugin_enabled,
            update_plugin_credentials,
            uninstall_plugin,
            list_media_studio_models,
            load_media_studio_image_history,
            load_media_studio_video_history,
            pick_agent_avatar,
            pick_media_studio_reference_images,
            pick_media_studio_video_reference_audio,
            stage_media_studio_history_references,
            discard_media_studio_reference_images,
            discard_media_studio_video_reference_audio,
            discard_media_studio_presentation,
            generate_media_studio_image,
            recover_media_studio_video_generation,
            start_media_studio_video_generation,
            poll_media_studio_video_generation,
            cancel_media_studio_video_generation,
            list_media_studio_workflows,
            save_media_studio_workflow,
            delete_media_studio_workflow,
            run_media_studio_workflow,
            load_story_projects,
            load_story_project,
            preview_story_media_batch,
            load_story_media_batch_history,
            start_story_media_batch,
            start_story_direct_video_queue,
            resume_story_media_batch,
            abandon_story_media_batch,
            load_story_planning_history,
            create_story_project,
            update_story_project_settings,
            update_story_project_source,
            update_story_resource_prompt,
            update_story_segment,
            update_story_segment_duration,
            update_story_segment_structure,
            confirm_story_image,
            clear_story_last_frame,
            allow_story_image_retry,
            confirm_latest_story_resource_images,
            confirm_latest_story_frames,
            import_local_story_image,
            import_story_history_image,
            generate_story_asset_image,
            generate_story_frame_image,
            start_story_video_generation,
            poll_story_video_generation,
            update_story_video_guidance,
            archive_story_completed_video,
            allow_story_video_retry,
            discard_story_studio_presentation,
            start_story_planning,
            resume_story_planning,
            abandon_story_planning,
            launch_plugin_application,
            discard_plugin_application_presentation,
            handle_plugin_application_bridge_request,
            host_diagnostics,
            host_lifecycle_snapshot,
            start_local_agent_host,
            stop_local_agent_host,
            machine_resource_snapshot,
        ]);
    builder
        .build(tauri::generate_context!())
        .map_err(|error| error.to_string())
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let app = match build_app() {
        Ok(app) => app,
        Err(error) => {
            eprintln!("ChatOS startup failed: {error}");
            std::process::exit(1);
        }
    };
    let app_handle = app.handle().clone();
    let exit_code = app.run_return(|_, _| {});
    tauri::async_runtime::block_on(async {
        app_handle.state::<AttachmentToolWorker>().reset().await;
        app_handle.state::<TerminalToolWorker>().reset().await;
        app_handle.state::<ProjectRunManager>().reset().await;
        app_handle.state::<RemoteConnectionManager>().reset().await;
        app_handle.state::<LocalTerminalRegistry>().reset().await;
        app_handle.state::<MediaStudioManager>().reset();
        app_handle.state::<StoryStudioManager>().reset();
        app_handle.state::<AgentProfileStore>().reset();
        app_handle.state::<PluginApplicationManager>().reset().await;
        app_handle.state::<HostManager>().shutdown().await;
    });
    if exit_code != 0 {
        std::process::exit(exit_code);
    }
}
