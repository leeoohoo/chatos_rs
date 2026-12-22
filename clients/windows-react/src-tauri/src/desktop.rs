//! Own the database lease across startup, worker shutdown and clipboard cleanup.
use super::*;

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let database = match chatos_desktop_postgres::DatabaseLease::acquire() {
        Ok(lease) => lease,
        Err(error) => {
            eprintln!("ChatOS cannot start local PostgreSQL: {error}");
            std::process::exit(1);
        }
    };
    let app = match build_app() {
        Ok(app) => app,
        Err(error) => {
            drop(database);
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
    app_handle.state::<ClipboardHistoryManager>().shutdown();
    drop(app_handle);
    drop(database);
    if exit_code != 0 {
        std::process::exit(exit_code);
    }
}
