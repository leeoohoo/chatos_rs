import Foundation

package enum ModelFailureSummary {
    /// Legacy Host errors may contain a truncated JSON-escaped HTML page.
    /// Match the provider envelope, never a status quoted in a build log.
    package static func detail(_ detail: String) -> String {
        let prefix = detail.prefix(512)
        let status: Substring
        var retries: Substring?
        if let denial = prefix.wholeMatch(of: /status ([45][0-9]{2})(?: \[retry_after_ms=[0-9]+\])?: (authentication_error|insufficient_quota)/) {
            return rejection(status: denial.1, quota: denial.2 == "insufficient_quota")
        }
        if let match = prefix.firstMatch(of: /^模型服务暂时不可用（HTTP (50[0234]|52[0-4]|529)）。(?:已自动重试 ([0-9]+) 次，仍未收到有效响应。)?请稍后重试。$/) {
            status = match.1
            retries = match.2
        } else if let match = prefix.firstMatch(of: /^(?:AI 请求失败：.*?已重试 ([0-9]+) 次，最后错误：)?status ([45][0-9]{2}) [^\n]*?\[provider_request_id=/) {
            status = match.2
            retries = match.1
            // A saved relay response can report a permanent rejection under 429 or 503.
            let code = prefix.firstMatch(of: /"(?:code|type)"\s*:\s*"(insufficient_quota|insufficient_balance|authentication_error|invalid_api_key)"/)?.1
            if ["401", "402", "403"].contains(status) || code != nil {
                let quota = status == "402" || (status != "401" && status != "403" && code?.hasPrefix("insufficient_") == true)
                return rejection(status: status, quota: quota)
            }
            if status == "429" {
                return NSLocalizedString("模型服务当前限流（HTTP 429），请稍后重试。", comment: "Model rate limited")
            }
            if !["500", "502", "503", "504", "520", "521", "522", "523", "524", "529"].contains(String(status)) {
                return String(format: NSLocalizedString("模型请求失败（HTTP %@）。", comment: "Model request failed"), String(status))
            }
        } else {
            return detail
        }
        if let retries, retries != "0" {
            return String(format: NSLocalizedString(
                "模型服务暂时不可用（HTTP %@）。已自动重试 %@ 次，仍未收到有效响应。请稍后重试。",
                comment: "Model gateway failed after retrying the request"
            ), String(status), String(retries))
        }
        return String(format: NSLocalizedString(
            "模型服务暂时不可用（HTTP %@）。请稍后重试。", comment: "Model gateway failed"
        ), String(status))
    }

    private static func rejection(status: Substring, quota: Bool) -> String {
        let format = quota
            ? NSLocalizedString("当前模型额度或余额不足（HTTP %@）。", comment: "Provider quota exhausted")
            : NSLocalizedString("模型服务拒绝了请求（HTTP %@），请检查凭证和访问权限。", comment: "Provider access denied")
        return String(format: format, String(status))
    }
}
