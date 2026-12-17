use super::*;

#[test]
fn managed_story_policy_matches_gateway_limits() {
    let settings = GatewayNativeAgentRuntimeSettings {
        maximum_model_calls: 725,
        maximum_request_retries: 3,
        request_timeout_seconds: 240,
        run_timeout_seconds: 8_000,
        maximum_no_progress_rounds: 9,
        context_window_tokens: 1_500_000,
        output_reserve_tokens: 40_000,
    };
    let policy = story_policy_from_managed_settings(&settings).expect("valid policy");
    assert_eq!(policy.maximum_model_calls, 725);
    assert_eq!(policy.maximum_request_retries, 3);
    assert_eq!(policy.context.window_tokens, 1_500_000);
}

#[test]
fn managed_story_policy_rejects_out_of_range_values() {
    let settings = GatewayNativeAgentRuntimeSettings {
        maximum_model_calls: 0,
        maximum_request_retries: 3,
        request_timeout_seconds: 240,
        run_timeout_seconds: 8_000,
        maximum_no_progress_rounds: 9,
        context_window_tokens: 1_500_000,
        output_reserve_tokens: 40_000,
    };
    assert!(story_policy_from_managed_settings(&settings).is_none());
}
