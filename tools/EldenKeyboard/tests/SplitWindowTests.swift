// SPDX-License-Identifier: BSD-2-Clause-Patent
// Compiled in the canvas file by tests/run.sh to exercise private AppKit views.
// Use only the local preview buffer. No event posting or external editor needed.
@main @MainActor
struct SplitWindowTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        EldenKeyboardAppDelegate().verifyPresentation()
        let canvas = FullKeyboardCanvasView(frame: CGRect(x: 0, y: 0, width: 800, height: 300), preview: true)
        canvas.model = KeyboardState()
        canvas.verifySingleSymbols()
        canvas.verifyLayout()
    }
}

private extension EldenKeyboardAppDelegate {
    // Synthetic focus metadata exercises the real display code without AX permission.
    func verifyFocus() {
        resetFocus()
        let field = AXUIElementCreateApplication(getpid())
        let sample = InputFocus<AXUIElement>.editor(field, false)
        func check(_ visible: Bool) {
            precondition(panel.isVisible == visible)
            if let rightPanel {
                precondition(rightPanel.isVisible == visible)
                precondition(handles.allSatisfy { $0.bar.isVisible == visible })
            } else {
                precondition(gripPanel.isVisible == visible)
            }
        }
        externalConnected = true
        applyFocus(sample, pid: getpid())
        check(false)
        externalConnected = false
        resetFocus()
        applyFocus(sample, pid: getpid())
        check(true)
        precondition(!model.manuallyShown)
        let hit = retap.recordClick(at: .zero, now: ProcessInfo.processInfo.systemUptime)
        applyFocus(sample, pid: getpid(), retapCandidate: hit, hitRetap: true)
        // The editor moved after the first hit. A stale sample must not hide it.
        applyFocus(sample, pid: getpid(), retapCandidate: hit, outside: true)
        precondition(panel.isVisible && retap.pending == nil)
        let outside = retap.recordClick(at: .zero, now: ProcessInfo.processInfo.systemUptime)
        applyFocus(sample, pid: getpid(), retapCandidate: outside, outside: true)
        check(false)
        applyFocus(sample, pid: getpid())
        check(false)
        let inside = retap.recordClick(at: .zero, now: ProcessInfo.processInfo.systemUptime)
        applyFocus(sample, pid: getpid(), retapCandidate: inside, hitRetap: true)
        check(true)
        applyFocus(.outside, pid: getpid())
        applyFocus(.outside, pid: getpid())
        check(false)
        resetFocus()
        showPanel()
        check(true)
        precondition(model.manuallyShown)
        applyFocus(sample, pid: getpid())
        let pinnedTap = retap.recordClick(at: .zero, now: ProcessInfo.processInfo.systemUptime)
        applyFocus(sample, pid: getpid(), retapCandidate: pinnedTap, outside: true)
        applyFocus(.outside, pid: getpid())
        applyFocus(.outside, pid: getpid())
        check(true)
        model.action?("收起")
        check(false)
        print("PASS external keyboard pause, focus, retained editor, re-entry and blur, split =", model.prefs.split)
    }

    func verifyPresentation() {
        model.previewText = ""
        model.prefs = Preferences()
        model.prefs.sounds = false
        model.prefs.haptics = false
        model.prefs.auto = true
        let display = NSScreen.screens.first { $0 != NSScreen.main } ?? NSScreen.main!
        buildPanel(on: display)
        showPanel()
        precondition(panel.screen == display)
        precondition(rightPanel == nil && panel.isVisible && gripPanel.isVisible)
        let initialSize = panel.frame.size
        let limit = display.visibleFrame.insetBy(dx: 8, dy: 8)
        let savedFrame = panel.frame
        let up = limit.maxY - savedFrame.maxY
        let down = savedFrame.minY - limit.minY
        let shifted = savedFrame.offsetBy(dx: 0, dy: up >= down ? min(18, up) : -min(18, down))
        precondition(shifted != savedFrame && limit.contains(shifted))
        grip.onCommit?(shifted, limit, false, nil)
        model.prefs.board = .touch
        let touchFrame = panel.frame
        model.prefs.board = .full
        precondition(panel.frame == shifted)
        hidePanel()
        showPanel()
        precondition(panel.frame == shifted)
        grip.onCommit?(savedFrame, limit, false, nil)
        model.prefs.board = .touch
        precondition(panel.frame == touchFrame)
        model.prefs.board = .full
        precondition(panel.frame == savedFrame)
        print("PASS move-only placement across same-size layout changes and hide/show")
        let saved = UserDefaults.standard.object(forKey: KeyboardTransparency.key) as? Double
        // The default glass theme clamps panel opacity at 18% even at 85% transparency.
        func checkAlpha(_ expected: CGFloat) {
            precondition(abs(panel.alphaValue - expected) < 0.001)
            if let rightPanel {
                precondition(abs(rightPanel.alphaValue - expected) < 0.001)
                precondition(handles.count == 2 && handles.allSatisfy { $0.bar.alphaValue == 1 })
            } else {
                precondition(gripPanel.alphaValue == 1)
            }
        }
        model.transparency = 65
        for layout in Board.allCases {
            model.prefs.board = layout
            checkAlpha(0.35)
            model.transparency = 85
            checkAlpha(0.18)
            hidePanel()
            showPanel()
            checkAlpha(0.18)
            model.transparency = 5
            checkAlpha(0.95)
            model.transparency = 65
        }
        precondition((UserDefaults.standard.object(forKey: KeyboardTransparency.key) as? Double) == saved)
        model.prefs.board = .full
        print("PASS shared transparency for all six layouts, hide/show, solid handles and preview isolation")
        for input in [Board.touch, .nine] {
            model.prefs.selectLayout(.split, splitInput: input)
            precondition(model.board == input)
            precondition(model.prefs.board == .split && model.strip == .normal)
            precondition(panel.isVisible && rightPanel?.isVisible == true)
            precondition(panel.screen == display && rightPanel?.screen == display)
            precondition(panel.frame.maxX < rightPanel!.frame.minX)
            precondition(abs(panel.alphaValue - 0.35) < 0.001 && abs(rightPanel!.alphaValue - 0.35) < 0.001)
            precondition(handles.count == 2 && handles.allSatisfy { $0.bar.isVisible && $0.bar.parent === $0.wing })
            let gap = CGPoint(x: (panel.frame.maxX + rightPanel!.frame.minX)/2, y: panel.frame.midY)
            precondition(!isPointInsideOwnPanels(gap))
            model.transparency = 85
            precondition(abs(panel.alphaValue - 0.18) < 0.001 && abs(rightPanel!.alphaValue - 0.18) < 0.001)
            precondition(handles.allSatisfy { $0.bar.alphaValue == 1 })
            hidePanel()
            precondition(!panel.isVisible && !rightPanel!.isVisible && handles.allSatisfy { !$0.bar.isVisible })
            model.prefs.board = .full
            precondition(!panel.isVisible && rightPanel == nil && handles.isEmpty)
            showPanel()
            precondition(panel.screen == display)
            precondition(panel.frame.size == initialSize && gripPanel.isVisible)
            checkAlpha(0.18)
            model.transparency = 65
        }
        hidePanel()
        verifyFocus()
        model.prefs.board = .split
        verifyFocus()
        print("PASS live presentation switching, toolbar, nonblocking gap and transparency")
    }
}

@MainActor
private extension FullKeyboardCanvasView {
    func verifySingleSymbols() {
        model.previewText = ""
        model.prefs = Preferences()
        hapticEnabled = false
        sound.enabled = false
        model.sourceMode = .pinyin
        model.changed = { [weak self] _ in self?.switchPage() }
        defer { model.changed = nil }
        func press(_ id: String, dx: CGFloat = 0) {
            let rect = keyRects.first { $0.0.id == id }!.1
            let start = CGPoint(x: rect.midX, y: rect.midY)
            let end = CGPoint(x: start.x + dx, y: start.y)
            pointerDown(token: 1, point: start)
            if dx != 0 { pointerMoved(token: 1, point: end) }
            pointerUp(token: 1, point: end, cancelled: false)
        }
        for origin in [Board.full, .touch, .nine] {
            frame.size = origin == .nine ? CGSize(width: 340, height: 330) : CGSize(width: 720, height: 230)
            for digits in [false, true] {
                model.prefs.board = origin
                if digits { performTool("123") }
                model.previewText = ""
                press("符号")
                precondition(showingSymbols && symbolPage == 0)
                press("，")
                press("。", dx: 80)
                precondition(symbolPage == 0 && model.previewText == "，")
                press("，", dx: -80)
                press("#")
                precondition(symbolPage == 1 && model.previewText == "，#")
                press("标点滑动", dx: 60)
                precondition(symbolPage == 0)
                for page in 0..<SymbolPager.pageCount {
                    precondition(symbolPage == page)
                    for mark in SymbolPager.page(page) {
                        precondition(keyRects.contains { $0.0.id == mark && bounds.contains($0.1) })
                    }
                    press("标点滑动", dx: -60)
                }
                precondition(symbolPage == 5 && model.previewText == "，#")
                press("返回")
                precondition(model.board == (digits ? .digits : origin))
                model.prefs.selectLayout(.symbols)
                precondition(showingSymbols && model.symbolsFromDigits == digits)
                press("返回")
                precondition(model.board == (digits ? .digits : origin))
            }
        }
        model.prefs.board = .symbols
        for step in [26, 5] {
            symbolPage = 1
            switchPage()
            model.previewText = "ABC"
            let last = keyRects.first { $0.0.id == SymbolPager.page(1).last! }!.1
            let start = CGPoint(x: last.maxX - 4, y: last.midY)
            let end = CGPoint(x: start.x + 38, y: start.y)
            pointerDown(token: 1, point: start)
            for dx in stride(from: step, to: 38, by: step) {
                pointerMoved(token: 1, point: CGPoint(x: start.x + CGFloat(dx), y: start.y))
                precondition(activeSlots[1]?.key?.id != "bs")
            }
            pointerMoved(token: 1, point: end)
            pointerUp(token: 1, point: end, cancelled: false)
            precondition(symbolPage == 0 && model.previewText == "ABC")
        }
        press("bs")
        precondition(model.previewText == "AB")
        press("，", dx: -60)
        precondition(symbolPage == 1)
        model.secure = true
        switchPage()
        precondition(!keyRects.contains { $0.0.id == "符号" })
        model.secure = false
        print("PASS full, touch, nine, both number pads, direct symbols, six pages and return")
    }

    func verifyLayout() {
        model.previewText = ""
        model.prefs = Preferences()
        model.prefs.builtinPinyin = true
        model.prefs.board = .split
        model.sourceMode = .pinyin
        model.prefs.sounds = false
        model.prefs.haptics = false
        hapticEnabled = false
        sound.enabled = false
        lexicon = try! Lexicon(url: URL(fileURLWithPath:"Pinyin.txt"))
        model.loading = false
        precondition(SymbolPager.marks.count == 180 && SymbolPager.pageCount == 6)
        precondition(Set(SymbolPager.marks).count == SymbolPager.marks.count)
        precondition(SymbolPager.page(-1).isEmpty && SymbolPager.page(SymbolPager.pageCount).isEmpty)
        precondition(Array(SymbolPager.page(0).prefix(4)) == ["，", "。", ",", "."])
        for mark in ["!", "\"", "#", "$", "%", "&", "'", "(", ")", "*", "+", ",", "-", ".", "/",
                     ":", ";", "<", "=", ">", "?", "@", "[", "\\", "]", "^", "_", "`", "{", "|", "}", "~"] {
            precondition(SymbolPager.marks.contains(mark))
        }
        precondition(SymbolPager.direction(from:.zero,to:CGPoint(x:-40,y:4)) == 1)
        precondition(SymbolPager.direction(from:.zero,to:CGPoint(x:40,y:4)) == -1)
        precondition(SymbolPager.direction(from:.zero,to:CGPoint(x:8,y:4)) == 0)
        precondition(SymbolPager.direction(from:.zero,to:CGPoint(x:20,y:40)) == 0)
        precondition(SymbolPager.destination(current:0,from:.zero,to:CGPoint(x:40,y:0)) == 0)
        precondition(SymbolPager.destination(current:0,from:.zero,to:CGPoint(x:-40,y:0)) == 1)
        precondition(SymbolPager.destination(current:5,from:.zero,to:CGPoint(x:-40,y:0)) == 5)
        precondition(SymbolPager.destination(current:5,from:.zero,to:CGPoint(x:40,y:0)) == 4)
        print("PASS 180 unique marks, ASCII coverage, frequency pages and swipe direction")
        for f in [CGSize(width:1216,height:712),CGSize(width:760,height:1160)] {
            let size = WingGeometry(screen: CGRect(origin:.zero, size:f), right:false).restored().size
            model.prefs.selectPage(.touch)
            let w = size.width
            frame = CGRect(x:0,y:0,width:w,height:size.height-44)
            let rv = RightKeyboardView(frame:frame.insetBy(dx:17,dy:19))
            let left = NSPanel(contentRect:frame,styleMask:.borderless,backing:.buffered,defer:false)
            let right = NSPanel(contentRect:rv.frame,styleMask:.borderless,backing:.buffered,defer:false)
            left.contentView = self
            right.contentView = rv
            attachRight(rv)
            let dy: CGFloat = f.width > f.height ? 96 : -84
            right.setFrameOrigin(CGPoint(x: left.frame.minX + f.width - 8 - w,
                                         y: left.frame.maxY - right.frame.height - dy))
            updateWings(left: left.frame, right: right.frame)
            precondition(rightOffset.y == dy)
            switchPage()
            precondition(keyRects.count==36)
            for (k,r) in keyRects {
                precondition(bounds.contains(r) || rv.bounds.offsetBy(dx:rightOffset.x,dy:dy).contains(r))
                precondition(hitKeyAndRect(at:CGPoint(x:r.midX,y:r.midY))?.0.id==k.id)
            }
            // A drag is delivered in the starting view even after crossing to the other wing.
            for (from, to, expected) in [("w", "o", "我"), ("m", "a", "吗")] {
                let source: NSView = from == "w" ? self : rv
                func center(_ id: String) -> CGPoint {
                    let rect = keyRects.first { $0.0.id == id }!.1
                    return CGPoint(x: rect.midX, y: rect.midY)
                }
                let start = center(from), end = center(to)
                if to == "o" && dy < 0 { precondition(end.y < 0) }
                func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
                    let screen = left.convertPoint(toScreen: convert(point, to: nil))
                    let location = source.window!.convertPoint(fromScreen: screen)
                    return NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                        timestamp: 0, windowNumber: source.window!.windowNumber, context: nil,
                        eventNumber: 1, clickCount: 1, pressure: 1)!
                }
                source.mouseDown(with: event(.leftMouseDown, start))
                source.mouseDragged(with: event(.leftMouseDragged, end))
                precondition(trail.path?.currentPoint == end)
                precondition(rightTrail.path?.currentPoint == CGPoint(x: end.x - rightOffset.x, y: end.y - dy))
                source.mouseUp(with: event(.leftMouseUp, end))
                precondition(model.choices.contains { $0.text == expected })
                model.clear()
            }
            func tap(_ id:String,_ last:Bool=false) {
                let hits=keyRects.filter{$0.0.id==id}
                let r=(last ? hits.last! : hits.first!).1
                let point=CGPoint(x:r.midX,y:r.midY)
                let rightSide = point.x >= rightOffset.x
                let view: NSView = rightSide ? rv : self
                let local = CGPoint(x:point.x - (rightSide ? rightOffset.x : 0),y:point.y - (rightSide ? dy : 0))
                precondition(view.bounds.contains(local))
                for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
                    let e = NSEvent.mouseEvent(with:type,location:view.convert(local,to:nil),modifierFlags:[],timestamp:0,windowNumber:view.window!.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
                    if type == .leftMouseDown { view.mouseDown(with:e) } else {view.mouseUp(with:e)}
                }
            }
            func swipe(_ id:String,by dx:CGFloat) {
                let r=keyRects.first{$0.0.id==id}!.1
                let point=CGPoint(x:r.midX,y:r.midY)
                let rightSide = point.x >= rightOffset.x
                let view: NSView = rightSide ? rv : self
                let local = CGPoint(x:point.x - (rightSide ? rightOffset.x : 0),y:point.y - (rightSide ? dy : 0))
                for type in [NSEvent.EventType.leftMouseDown,.leftMouseDragged,.leftMouseUp] {
                    let at = type == .leftMouseDown ? local : CGPoint(x:local.x+dx,y:local.y+2)
                    let e = NSEvent.mouseEvent(with:type,location:view.convert(at,to:nil),modifierFlags:[],timestamp:0,windowNumber:view.window!.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
                    if type == .leftMouseDown {view.mouseDown(with:e)}
                    else if type == .leftMouseDragged {view.mouseDragged(with:e)}
                    else {view.mouseUp(with:e)}
                }
            }
            model.previewText = ""
            for ch in "nihao" {tap(String(ch))}
            precondition(model.choices.first?.text=="你好")
            tap("space")
            for ch in "shijie" {tap(String(ch))}
            tap("space",true)
            precondition(model.previewText=="你好世界")
            func checkDelete() {
                let d=keyRects.first{$0.0.id=="bs"}!.1
                let ret=keyRects.first{$0.0.id=="ret"}!.1
                if model.board == .symbols {
                    // The symbol footer places delete immediately left of return.
                    precondition(d.midY == ret.midY && d.maxX < ret.minX && ret.minX - d.maxX < 10)
                } else {
                    precondition(abs(d.maxX-ret.maxX)<2 && d.maxY<ret.minY && ret.minY-d.maxY<10)
                }
            }
            checkDelete()
            tap("bs")
            precondition(model.previewText=="你好世")
            performTool(Board.nine.rawValue)
            switchPage()
            precondition(model.board == .nine && keyRects.count==16)
            let delete = keyRects.first{$0.0.id=="bs"}!.1
            let three = keyRects.first{$0.0.id=="t9-3"}!.1
            let numbers = keyRects.first{$0.0.id=="123"}!.1
            let nine = keyRects.first{$0.0.id=="t9-9"}!.1
            precondition(delete.minX > three.maxX && delete.midY == three.midY)
            precondition(numbers.minX > nine.maxX && numbers.midY == nine.midY)
            model.previewText=""
            for digit in "64426" {tap("t9-"+String(digit))}
            precondition(model.choices.first?.text=="你好")
            tap("bs")
            precondition(model.raw=="6442")
            tap("t9-6")
            tap("space")
            precondition(model.previewText=="你好")
            tap("bs")
            precondition(model.previewText=="你")
            performTool("123")
            precondition(model.prefs.board == .split && model.showsNumberPad)
            switchPage()
            for (_,r) in keyRects {
                precondition(bounds.contains(r) || rv.bounds.offsetBy(dx:rightOffset.x,dy:dy).contains(r))
            }
            performTool(Board.nine.rawValue)
            precondition(model.prefs.board == .split && model.board == .nine)
            performTool(Board.touch.rawValue)
            switchPage()
            precondition(model.board == .touch && keyRects.count==36)
            for layout in [Board.touch,Board.nine] {
                performTool(layout.rawValue)
                switchPage()
                model.previewText = ""
                if layout == .touch {
                    for ch in "nihao" {tap(String(ch))}
                } else {
                    for digit in "64426" {tap("t9-"+String(digit))}
                }
                tap("符号")
                switchPage()
                precondition(model.board == .symbols && model.previewText == "你好")
                checkDelete()
                for symbol in ["，","。","？","！","、","……","“","”"] {tap(symbol)}
                precondition(model.previewText=="你好，。？！、……“”")
                swipe("，",by:-90)
                precondition(symbolPage==1 && model.previewText=="你好，。？！、……“”")
                tap("#")
                swipe("#",by:-90)
                precondition(symbolPage==2 && model.previewText=="你好，。？！、……“”#")
                tap("℃")
                swipe("￥",by:90)
                precondition(symbolPage==1 && model.previewText=="你好，。？！、……“”#℃")
                tap("——")
                precondition(model.previewText=="你好，。？！、……“”#℃——")
                for page in 0..<SymbolPager.pageCount {
                    symbolPage = page
                    switchPage()
                    precondition(model.board == .symbols && keyRects.count == 36)
                    precondition(keyRects.filter { SymbolPager.page(page).contains($0.0.id) }.count == 30)
                    for (key, rect) in keyRects {
                        precondition(bounds.contains(rect) || rv.bounds.offsetBy(dx: rightOffset.x, dy: dy).contains(rect))
                        precondition(rect.width > 8 && rect.height > 8)
                        precondition(hitKeyAndRect(at: CGPoint(x: rect.midX, y: rect.midY))?.0.id == key.id)
                    }
                    for i in keyRects.indices {
                        for j in keyRects.indices where j > i {
                            precondition(!keyRects[i].1.intersects(keyRects[j].1))
                        }
                    }
                    precondition(model.previewText == "你好，。？！、……“”#℃——")
                }
                tap("返回")
                switchPage()
                precondition(model.prefs.board == .split && model.board == layout)
                for digits in [false, true] {
                    if digits { model.prefs.selectLayout(.digits) }
                    model.prefs.selectLayout(.symbols)
                    switchPage()
                    tap("返回")
                    switchPage()
                    precondition(model.prefs.split && model.board == (digits ? .digits : layout))
                    if digits { performTool("ABC"); switchPage() }
                    precondition(model.prefs.split && model.board == layout)
                }
            }
            print("PASS", f, "split typing, nine-key deletion, punctuation paging and return")
        }
    }
}
