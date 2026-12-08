import Testing

@testable import Capture

struct AutoPasteTests {
    @Test(arguments: [
        (true, false, AutoPaste.Decision.paste),
        (false, false, .copyOnly),
        (true, true, .confirmFirst),
        // 没有权限时确认了也粘贴不了
        (false, true, .copyOnly),
    ])
    func decision(isTrusted: Bool, isSecureInput: Bool, expected: AutoPaste.Decision) {
        #expect(AutoPaste.decide(isAccessibilityTrusted: isTrusted, isSecureInputEnabled: isSecureInput) == expected)
    }
}
