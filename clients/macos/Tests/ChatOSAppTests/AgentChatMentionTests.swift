import Testing
@testable import ChatOSApp

struct AgentChatMentionTests {
    @Test
    func trailingAtSignProducesSearchQuery() throws {
        let query = try #require(AgentChatMentionSyntax.trailingQuery(in: "请处理一下 @玄德"))
        #expect(query.value == "玄德")
        #expect(AgentChatMentionSyntax.removingTrailingQuery(query, from: "请处理一下 @玄德") == "请处理一下 ")
    }

    @Test
    func emailAndClosedMentionDoNotOpenSuggestions() {
        #expect(AgentChatMentionSyntax.trailingQuery(in: "mail@example") == nil)
        #expect(AgentChatMentionSyntax.trailingQuery(in: "@玄德 请处理") == nil)
    }

    @Test
    func typedMentionsUseTheSameLeftBoundaryAsSuggestions() {
        #expect(!AgentChatMentionSyntax.containsMention(named: "example", in: "发到 mail@example.com"))
        #expect(AgentChatMentionSyntax.containsMention(named: "example", in: "mail@example.com，@Example，请查收"))
        #expect(!AgentChatMentionSyntax.containsMention(named: "玄德", in: "请问@玄德"))
        #expect(AgentChatMentionSyntax.containsMention(named: "玄德", in: "请问：@玄德。"))
    }

    @Test
    func missingLongNameIsNotAShortMentionOrAnEmail() {
        for suffix in ["-经理", "_经理", ".经理", "·经理"] {
            let parsed = AgentChatMentionSyntax.parse("@产品\(suffix) 请核对", candidates: ["产品"])
            #expect(parsed.unresolved)
            #expect(parsed.names.isEmpty)
        }
        #expect(!AgentChatMentionSyntax.parse("a+@example.org mail@example.org", candidates: []).unresolved)
        #expect(AgentChatMentionSyntax.parse("@产品 @陌生人", candidates: ["产品"]).unresolved)
    }

    @Test
    func exactTypedMentionHonorsFollowingBoundary() {
        #expect(AgentChatMentionSyntax.containsMention(named: "玄德", in: "@玄德，请处理一下"))
        #expect(AgentChatMentionSyntax.containsMention(named: "玄德", in: "请 @玄德") == true)
        #expect(AgentChatMentionSyntax.containsMention(named: "玄德", in: "@玄德二号") == false)
    }

    @Test
    func longestNameWinsAtEachMentionAndEmailSuffixesAreIgnored() {
        let names = ["产品", "产品-经理", "Alex", "Alex Chen", "example"]
        func hits(_ text: String) -> Set<String> {
            AgentChatMentionSyntax.matchedNames(in: text, candidates: names)
        }
        #expect(hits("请：@产品-经理，@alex chen 请看") == ["产品-经理", "Alex Chen"])
        #expect(hits("@产品 和 @产品-经理") == ["产品", "产品-经理"])
        #expect(hits("a+@example.org user_@example.com a-b-@example.com") == [])
        #expect(AgentChatMentionSyntax.trailingQuery(in: "user_@exam") == nil)
        #expect(hits("（@产品） @Alex") == ["产品", "Alex"])
    }
}
