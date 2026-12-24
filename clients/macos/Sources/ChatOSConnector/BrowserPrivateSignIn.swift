import Foundation
import Security

/// Fixed, host-authored operation. Only a short-lived public key and sealed
/// fields cross the plugin transport. No page text or exception is forwarded.
enum BrowserPrivateSignIn {
    typealias Evaluate = @Sendable (NativeJSONValue) async throws -> NativeJSONValue
    typealias Resolve = @Sendable (String) async -> BrowserLoginGrant?
    enum Failure: Error { case unavailable, unmatched, uncertain }

    static func submit(
        resolve: Resolve, evaluate: Evaluate
    ) async throws {
        // Query only the current browser origin. Never give the page the list of
        // sites, let the caller choose an account, or try other grants on failure.
        let readOrigin = "window.top === window && isSecureContext ? location.origin : null"
        guard let actual = try await evaluate(request(readOrigin)).jsonString,
              let grant = await resolve(actual), grant.origin == actual else { throw Failure.unmatched }
        let origin = NativeJSONValue.string(grant.origin).canonicalJSONString
        let slot = NativeJSONValue.string("chatos-" + UUID().uuidString).canonicalJSONString
        // A key belongs to one document, so even a same-origin navigation between
        // validation and submission cannot redirect a prepared sign-in.
        let check = """
        if (window.top !== window || !isSecureContext || location.origin !== \(origin)) return null;
        const visible = e => !e.disabled && !e.readOnly && e.checkVisibility({visibilityProperty:true,opacityProperty:true}) && e.getClientRects().length;
        const passwords = [...document.querySelectorAll('input[type=password]')].filter(visible);
        if (passwords.length !== 1 || passwords[0].autocomplete === 'new-password') return null;
        const p = passwords[0], form = p.form;
        if (!form || form.method !== 'post' || new URL(form.action).origin !== location.origin ||
            !['', '_self'].includes(form.target) || form.querySelector('[formaction],[formmethod],[formtarget]')) return null;
        const users = [...form.querySelectorAll('input')].filter(e => ['email','text','tel'].includes(e.type) && visible(e));
        const submits = [...form.querySelectorAll('button,input')].filter(e => e.type === 'submit' && visible(e));
        if (users.length !== 1 || submits.length !== 1 || users[0].form !== form || submits[0].form !== form) return null;
        const u = users[0], button = submits[0];
        """
        let prepare = """
        (async () => {
          \(check)
          const pair = await crypto.subtle.generateKey({name:'RSA-OAEP',modulusLength:3072,
              publicExponent:new Uint8Array([1,0,1]),hash:'SHA-256'}, false, ['encrypt','decrypt']);
          const pub = await crypto.subtle.exportKey('spki',pair.publicKey);
          const item = {key:pair.privateKey,form,p,u,button};
          window[\(slot)] = item;
          setTimeout(() => { if (window[\(slot)] === item) delete window[\(slot)]; },15000);
          return btoa(String.fromCharCode(...new Uint8Array(pub)));
        })()
        """
        guard let encoded = try await evaluate(request(prepare)).jsonString, encoded.count < 1024,
              let data = Data(base64Encoded: encoded),
              let key = SecKeyCreateWithData(data as CFData, [
                  kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
                  kSecAttrKeySizeInBits: 3072
              ] as CFDictionary, nil), SecKeyGetBlockSize(key) == 384 else { throw Failure.unavailable }
        func seal(_ text: String) throws -> String {
            guard let bytes = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA256, Data(text.utf8) as CFData, nil)
            else { throw Failure.unavailable }
            return (bytes as Data).base64EncodedString()
        }
        let submit = """
        (async () => {
          if (location.origin !== \(origin)) return null;
          const item = window[\(slot)];
          delete window[\(slot)];
          if (!item) return null;
          const decode = async x => new TextDecoder().decode(await crypto.subtle.decrypt({name:'RSA-OAEP'},
              item.key,Uint8Array.from(atob(x),c => c.charCodeAt(0))));
          const account = await decode('\(try seal(grant.username))');
          const secret = await decode('\(try seal(grant.password))');
          \(check)
          if (item.p !== p || item.u !== u || item.form !== form || item.button !== button) return null;
          try {
            u.value = account; p.value = secret;
            if (!form.checkValidity()) return null;
            HTMLFormElement.prototype.requestSubmit.call(form,button);
            return true;
          } finally { p.value = ''; u.value = ''; }
        })()
        """
        try Task.checkCancellation()
        guard await resolve(actual)?.id == grant.id else { throw Failure.unmatched }
        try Task.checkCancellation()
        do {
            let result = try await evaluate(request(submit))
            guard result == .bool(true) else { throw Failure.uncertain }
        } catch { throw Failure.uncertain }
    }

    private static func request(_ expression: String) -> NativeJSONValue {
        .object(["method": .string("Runtime.evaluate"), "params": .object([
            "expression": .string(expression), "awaitPromise": .bool(true), "returnByValue": .bool(true)
        ])])
    }
}

/// Only a verified, isolated profile is eligible. Instrumentation, request
/// interception or arbitrary scripts invalidate it until the next clean open.
struct BrowserLoginSession: Sendable {
    var eligible = false
    var transitioning = false
    var submitting = false
    var protected = false
    static let interactions: Set<String> = [
        "browser_session_status", "browser_snapshot", "browser_find", "browser_navigate",
        "browser_click", "browser_press", "browser_scroll", "browser_wait", "browser_screenshot",
        "browser_tabs", "browser_tab_new", "browser_tab_switch", "browser_tab_close",
        "browser_handle_dialog", "browser_type", "browser_fill_form", "browser_session_close", "browser_session_open"
    ]

    mutating func begin(_ tool: String, busy: Bool) throws {
        guard !transitioning else { throw NativePluginRuntimeError.invalidRequest("正在切换浏览器会话。") }
        guard !submitting else { throw NativePluginRuntimeError.invalidRequest("私密登录正在提交。") }
        if tool == "browser_session_open" || tool == "browser_session_close" {
            guard !busy else { throw NativePluginRuntimeError.invalidRequest("请先等待当前浏览器操作完成。") }
            transitioning = true
            eligible = false
        } else if !Self.interactions.contains(tool) {
            if protected { throw NativePluginRuntimeError.permissionDenied("私密登录会话只支持页面操作。请关闭后新建隔离会话再调试。") }
            eligible = false
        }
    }
}
