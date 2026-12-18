// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::process::Command;

#[test]
fn invalid_api_configuration_reports_a_startup_error_before_opening_windows() {
    let output = Command::new(env!("CARGO_BIN_EXE_chatos-windows-react"))
        .env_remove("CHATOS_SSH_ASKPASS_MODE")
        .env("CHATOS_API_BASE_URL", "invalid-api-url")
        .output()
        .expect("launch test client");
    let message = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(1), "{message}");
    assert!(message.contains("ChatOS startup failed:"), "{message}");
    assert!(message.contains("ChatOS API 地址无效"), "{message}");
    assert!(!message.contains("panicked"), "{message}");
}
