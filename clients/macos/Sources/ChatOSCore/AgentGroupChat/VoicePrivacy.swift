import Foundation

/// Use the same conservative screen for recalled text and speech playback.
public enum VoicePrivacy {
    public static func sensitive(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["sk-", "密码", "密钥", "token", "password", "secret", "bearer ", "api_key", "api key",
                "api-key", "private key", "authorization:", "验证码", "私钥", "-----begin", "/users/",
                "/home/", "ssh-", "口令", "凭据"].contains(where: lower.contains)
    }
}
