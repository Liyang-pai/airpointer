import ApplicationServices

// 将相对鼠标计数送入系统事件流，保持捕获时的绝对坐标。
enum GamePointerEvent {
    static let sourceTag: Int64 = 0x41495250

    static func captureAnchor() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    @discardableResult
    static func post(_ counts: SIMD2<Int64>, at anchor: CGPoint) -> Bool {
        guard let event=makeEvent(counts, at:anchor) else{return false}
        event.post(tap: .cghidEventTap)
        return true
    }

    static func makeEvent(_ counts: SIMD2<Int64>, at anchor: CGPoint) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                  mouseCursorPosition: anchor, mouseButton: .left) else { return nil }
        event.setIntegerValueField(.mouseEventDeltaX, value: counts.x)
        event.setIntegerValueField(.mouseEventDeltaY, value: counts.y)
        event.setIntegerValueField(.eventSourceUserData, value: sourceTag)
        return event
    }

    @discardableResult
    static func postClick(right: Bool, at anchor: CGPoint) -> Bool {
        guard let (down,up)=makeClick(right:right,at:anchor) else{return false}
        down.post(tap:.cghidEventTap)
        up.post(tap:.cghidEventTap)
        return true
    }

    static func makeClick(right: Bool, at anchor: CGPoint) -> (CGEvent,CGEvent)? {
        let button:CGMouseButton=right ? .right:.left
        guard let down=CGEvent(mouseEventSource:nil,mouseType:right ? .rightMouseDown:.leftMouseDown,
                               mouseCursorPosition:anchor,mouseButton:button),
              let up=CGEvent(mouseEventSource:nil,mouseType:right ? .rightMouseUp:.leftMouseUp,
                             mouseCursorPosition:anchor,mouseButton:button) else{return nil}
        for event in [down,up]{
            event.setIntegerValueField(.mouseEventClickState,value:1)
            event.setIntegerValueField(.eventSourceUserData,value:sourceTag)
        }
        return (down,up)
    }
}
